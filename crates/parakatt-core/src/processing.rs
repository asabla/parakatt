//! Ordered recognized chunks with a bounded, cancellable polishing worker.
use crate::{
    llm::{LlmProvider, LlmRequest},
    ChunkSource, CoreError,
};
use std::{
    collections::{BTreeMap, VecDeque},
    sync::{Arc, Condvar, Mutex},
};
use tokio_util::sync::CancellationToken;

#[derive(Debug, Clone, uniffi::Enum)]
pub enum ProcessingState {
    Recognized,
    Processing,
    Processed,
    Failed,
    Finished,
}
#[derive(Debug, Clone, uniffi::Record)]
pub struct TranscriptionEvent {
    pub session_id: String,
    pub chunk_id: u32,
    pub source: ChunkSource,
    pub revision: u32,
    pub state: ProcessingState,
    pub text: String,
    pub error: Option<String>,
}
#[derive(Debug, Clone, uniffi::Record)]
pub struct ProcessingSummary {
    pub recognized_text: String,
    pub status: String,
}
type Key = (u32, u8);
fn key(index: u32, source: ChunkSource) -> Key {
    (
        index,
        match source {
            ChunkSource::Mixed => 0,
            ChunkSource::Mic => 1,
            ChunkSource::System => 2,
        },
    )
}
struct Chunk {
    raw: String,
    text: String,
    source: ChunkSource,
    error: Option<String>,
}
struct Job {
    key: Key,
    provider: Arc<dyn LlmProvider>,
    request: LlmRequest,
    policy: crate::punctuation::OutputPolicy,
}
#[derive(Default)]
struct State {
    chunks: BTreeMap<Key, Chunk>,
    pending: VecDeque<Job>,
    events: VecDeque<TranscriptionEvent>,
    active: bool,
    closing: bool,
    finished: bool,
}
pub struct ProcessingSession {
    id: String,
    pub operation: Mutex<()>,
    state: Mutex<State>,
    committed: Mutex<bool>,
    wake: Condvar,
    cancellation: CancellationToken,
    pub dictation_punctuation_enabled: bool,
    pub hotwords: crate::hotwords::HotwordSettings,
    pub diarization: Mutex<crate::diarization::MeetingDiarization>,
    pub diarization_threads: u32,
}
impl ProcessingSession {
    pub fn new(id: String) -> Arc<Self> {
        Self::with_dictation_punctuation(id, false)
    }
    pub fn with_dictation_punctuation(id: String, enabled: bool) -> Arc<Self> {
        Self::with_recognition_settings(id, enabled, Default::default(), false, 0)
    }
    pub fn with_recognition_settings(
        id: String,
        enabled: bool,
        hotwords: crate::hotwords::HotwordSettings,
        diarization_enabled: bool,
        diarization_threads: u32,
    ) -> Arc<Self> {
        let session = Arc::new(Self {
            id,
            operation: Mutex::new(()),
            state: Mutex::new(State::default()),
            committed: Mutex::new(false),
            wake: Condvar::new(),
            cancellation: CancellationToken::new(),
            dictation_punctuation_enabled: enabled,
            hotwords,
            diarization: Mutex::new(crate::diarization::MeetingDiarization::new(
                diarization_enabled,
            )),
            diarization_threads,
        });
        let worker = session.clone();
        std::thread::spawn(move || worker.run());
        session
    }
    pub fn contains(&self, index: u32, source: ChunkSource) -> bool {
        (match crate::util::lock_named(&self.state, "processing state", CoreError::LlmError) {
            Ok(state) => state,
            Err(_) => {
                self.cancellation.cancel();
                self.wake.notify_all();
                return Default::default();
            }
        })
        .chunks
        .contains_key(&key(index, source))
    }
    fn emit(&self, state: &mut State, key: Key, kind: ProcessingState, revision: u32) {
        let Some(chunk) = state.chunks.get(&key) else {
            return;
        };
        let event = TranscriptionEvent {
            session_id: self.id.clone(),
            chunk_id: key.0,
            source: chunk.source,
            revision,
            state: kind,
            text: chunk.text.clone(),
            error: chunk.error.clone(),
        };
        if state.events.len() >= 1024 {
            state.events.pop_front();
        }
        state.events.push_back(event);
    }
    pub fn enqueue(
        &self,
        index: u32,
        source: ChunkSource,
        raw: String,
        work: Option<(Arc<dyn LlmProvider>, LlmRequest)>,
        skip: Option<String>,
    ) -> Result<(), CoreError> {
        self.enqueue_with_policy(
            index,
            source,
            raw,
            work,
            skip,
            crate::punctuation::OutputPolicy::Rewrite,
        )
    }
    pub(crate) fn enqueue_with_policy(
        &self,
        index: u32,
        source: ChunkSource,
        raw: String,
        mut work: Option<(Arc<dyn LlmProvider>, LlmRequest)>,
        skip: Option<String>,
        policy: crate::punctuation::OutputPolicy,
    ) -> Result<(), CoreError> {
        let mut state =
            crate::util::lock_named(&self.state, "processing state", CoreError::LlmError)?;
        if state.closing || self.cancellation.is_cancelled() {
            return Err(CoreError::TranscriptionFailed("Session is closed".into()));
        }
        let key = key(index, source);
        if state.chunks.contains_key(&key) {
            return Err(CoreError::TranscriptionFailed(
                "Duplicate chunk identity".into(),
            ));
        }
        if let Some((_, request)) = work
            .as_mut()
            .filter(|(_, request)| request.allow_preceding_context)
        {
            let preceding = state
                .chunks
                .range(..key)
                .rev()
                .filter(|(_, chunk)| chunk.source == source)
                .take(2)
                .map(|(_, chunk)| chunk.raw.as_str())
                .collect::<Vec<_>>();
            let text = preceding.into_iter().rev().collect::<Vec<_>>().join(" ");
            let words = text.split_whitespace().rev().take(120).collect::<Vec<_>>();
            if !words.is_empty() {
                request.preceding_text =
                    Some(words.into_iter().rev().collect::<Vec<_>>().join(" "));
            }
        }
        state.chunks.insert(
            key,
            Chunk {
                text: raw.clone(),
                raw,
                source,
                error: None,
            },
        );
        self.emit(&mut state, key, ProcessingState::Recognized, 0);
        if let Some(message) = skip {
            state
                .chunks
                .get_mut(&key)
                .ok_or_else(|| CoreError::LlmError("Processing chunk is missing".into()))?
                .error = Some(message);
            self.emit(&mut state, key, ProcessingState::Failed, 1);
        } else if let Some((provider, request)) = work {
            if state.pending.len() >= 8 {
                state
                    .chunks
                    .get_mut(&key)
                    .ok_or_else(|| CoreError::LlmError("Processing chunk is missing".into()))?
                    .error = Some("Polishing skipped: queue is full".into());
                self.emit(&mut state, key, ProcessingState::Failed, 1);
            } else {
                state.pending.push_back(Job {
                    key,
                    provider,
                    request,
                    policy,
                });
                self.wake.notify_all();
            }
        } else {
            self.emit(&mut state, key, ProcessingState::Processed, 1);
        }
        Ok(())
    }
    fn run(&self) {
        match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| self.run_worker())) {
            Ok(Ok(())) => {}
            Ok(Err(error)) => {
                log::error!("Processing worker stopped: {error}");
                self.cancel();
            }
            Err(_) => {
                log::error!("Processing worker stopped unexpectedly");
                self.cancel();
            }
        }
    }

    fn run_worker(&self) -> Result<(), CoreError> {
        loop {
            let job = {
                let mut state =
                    crate::util::lock_named(&self.state, "processing state", CoreError::LlmError)?;
                while state.pending.is_empty()
                    && !state.closing
                    && !self.cancellation.is_cancelled()
                {
                    state = self.wake.wait(state).map_err(|_| {
                        CoreError::LlmError("Processing state is unavailable".into())
                    })?;
                }
                if self.cancellation.is_cancelled() || (state.closing && state.pending.is_empty()) {
                    state.finished = true;
                    self.wake.notify_all();
                    return Ok(());
                }
                let job = state.pending.pop_front().ok_or_else(|| {
                    CoreError::LlmError("Processing queue changed unexpectedly".into())
                })?;
                state.active = true;
                self.emit(&mut state, job.key, ProcessingState::Processing, 1);
                job
            };
            let result = job
                .provider
                .process_cancellable(&job.request, &self.cancellation, &|_| {})
                .and_then(|text| {
                    job.policy.validate(&job.request.text, &text)?;
                    Ok(text)
                });
            let mut state =
                crate::util::lock_named(&self.state, "processing state", CoreError::LlmError)?;
            state.active = false;
            if !self.cancellation.is_cancelled() {
                let chunk = state
                    .chunks
                    .get_mut(&job.key)
                    .ok_or_else(|| CoreError::LlmError("Processing chunk is missing".into()))?;
                let kind = match result {
                    Ok(text) if !text.trim().is_empty() => {
                        chunk.text = text;
                        ProcessingState::Processed
                    }
                    Ok(_) => {
                        chunk.error = Some("Empty processing result".into());
                        ProcessingState::Failed
                    }
                    Err(error) => {
                        chunk.error = Some(error.to_string());
                        ProcessingState::Failed
                    }
                };
                self.emit(&mut state, job.key, kind, 2);
            }
            self.wake.notify_all();
        }
    }
    pub fn set_recognized_text(&self, index: u32, source: ChunkSource, raw: &str) {
        if let Ok(mut state) =
            crate::util::lock_named(&self.state, "processing state", CoreError::LlmError)
        {
            if let Some(chunk) = state.chunks.get_mut(&key(index, source)) {
                chunk.raw = raw.into();
            }
        } else {
            self.cancellation.cancel();
            self.wake.notify_all();
        }
    }
    pub fn wait_idle(&self) -> Result<(), CoreError> {
        let mut state =
            crate::util::lock_named(&self.state, "processing state", CoreError::LlmError)?;
        while (state.active || !state.pending.is_empty()) && !self.cancellation.is_cancelled() {
            state = self
                .wake
                .wait(state)
                .map_err(|_| CoreError::LlmError("Processing state is unavailable".into()))?;
        }
        if self.cancellation.is_cancelled() {
            return Err(CoreError::LlmError("Processing cancelled".into()));
        }
        Ok(())
    }
    pub fn sections(&self) -> Vec<crate::recovery::HistorySection> {
        (match crate::util::lock_named(&self.state, "processing state", CoreError::LlmError) {
            Ok(state) => state,
            Err(_) => {
                self.cancellation.cancel();
                self.wake.notify_all();
                return Default::default();
            }
        })
        .chunks
        .iter()
        .map(|(key, c)| crate::recovery::HistorySection {
            chunk_id: key.0,
            source: c.source,
            recognized_text: c.raw.clone(),
            text: c.text.clone(),
            status: if c.error.is_some() {
                "failed"
            } else {
                "completed"
            }
            .into(),
            error: c.error.clone(),
        })
        .collect()
    }
    pub fn events(&self) -> Vec<TranscriptionEvent> {
        (match crate::util::lock_named(&self.state, "processing state", CoreError::LlmError) {
            Ok(state) => state,
            Err(_) => {
                self.cancellation.cancel();
                self.wake.notify_all();
                return Default::default();
            }
        })
        .events
        .drain(..)
        .collect()
    }
    fn assemble(state: &State, raw: bool) -> String {
        crate::text_assembly::assemble_transcript_parts(
            state
                .chunks
                .values()
                .map(|c| if raw { c.raw.clone() } else { c.text.clone() })
                .collect(),
            state.chunks.values().map(|c| c.source).collect(),
        )
    }
    pub fn text(&self) -> String {
        Self::assemble(
            &*(match crate::util::lock_named(&self.state, "processing state", CoreError::LlmError) {
                Ok(state) => state,
                Err(_) => {
                    self.cancellation.cancel();
                    self.wake.notify_all();
                    return Default::default();
                }
            }),
            false,
        )
    }
    pub fn finish(&self) -> Result<(String, ProcessingSummary, Option<String>), CoreError> {
        let mut state =
            crate::util::lock_named(&self.state, "processing state", CoreError::LlmError)?;
        state.closing = true;
        self.wake.notify_all();
        while !state.finished && !self.cancellation.is_cancelled() {
            state = self
                .wake
                .wait(state)
                .map_err(|_| CoreError::LlmError("Processing state is unavailable".into()))?;
        }
        if self.cancellation.is_cancelled() {
            return Err(CoreError::TranscriptionFailed("Session cancelled".into()));
        }
        let text = Self::assemble(&state, false);
        let raw = Self::assemble(&state, true);
        let errors = state
            .chunks
            .values()
            .filter_map(|c| c.error.as_deref())
            .collect::<Vec<_>>()
            .join("; ");
        state.events.push_back(TranscriptionEvent {
            session_id: self.id.clone(),
            chunk_id: 0,
            source: ChunkSource::Mixed,
            revision: 0,
            state: ProcessingState::Finished,
            text: text.clone(),
            error: None,
        });
        Ok((
            text,
            ProcessingSummary {
                recognized_text: raw,
                status: if errors.is_empty() {
                    "completed"
                } else {
                    "degraded"
                }
                .into(),
            },
            (!errors.is_empty()).then_some(errors),
        ))
    }
    /// Acquire storage before this gate. Cancellation and the final write then
    /// have one order, without blocking cancellation while waiting for storage.
    pub(crate) fn commit<T>(
        &self,
        write: impl FnOnce() -> Result<T, CoreError>,
    ) -> Result<T, CoreError> {
        let mut committed = crate::util::lock_named(
            &self.committed,
            "processing commit",
            CoreError::TranscriptionFailed,
        )?;
        if self.cancellation.is_cancelled() || *committed {
            return Err(CoreError::TranscriptionFailed("Session is closed".into()));
        }
        let result = write()?;
        *committed = true;
        Ok(result)
    }

    pub fn cancel(&self) {
        let committed = match crate::util::lock_named(
            &self.committed,
            "processing commit",
            CoreError::TranscriptionFailed,
        ) {
            Ok(committed) => committed,
            Err(_) => {
                self.cancellation.cancel();
                self.wake.notify_all();
                return;
            }
        };
        if *committed {
            return;
        }
        self.cancellation.cancel();
        (match crate::util::lock_named(&self.state, "processing state", CoreError::LlmError) {
            Ok(state) => state,
            Err(_) => {
                self.cancellation.cancel();
                self.wake.notify_all();
                return Default::default();
            }
        })
        .pending
        .clear();
        self.wake.notify_all();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn commit_rejects_cancellation_and_duplicates_but_allows_retry_after_failure() {
        let session = ProcessingSession::new("commit".into());
        session.finish().unwrap();
        assert!(session
            .commit(|| Err::<(), _>(CoreError::IoError("write fixture".into())))
            .is_err());
        assert_eq!(session.commit(|| Ok(42)).unwrap(), 42);
        assert!(session.commit(|| Ok(99)).is_err());
        session.cancel();
        assert!(!session.cancellation.is_cancelled());
        let cancelled = ProcessingSession::new("cancelled".into());
        cancelled.cancel();
        assert!(cancelled
            .commit(|| -> Result<(), CoreError> { panic!("Cancelled work must not write") })
            .is_err());
    }
    #[test]
    fn poisoned_commit_or_state_cannot_hang_cancellation() {
        let session = ProcessingSession::new("poisoned commit".into());
        session.finish().unwrap();
        let copy = session.clone();
        assert!(std::thread::spawn(move || {
            let _guard = copy.committed.lock().unwrap();
            panic!("commit lock fixture");
        })
        .join()
        .is_err());
        assert!(session.commit(|| Ok(())).is_err());
        session.cancel();
        assert!(session.cancellation.is_cancelled());
        let session = ProcessingSession::new("poisoned state".into());
        session.finish().unwrap();
        let copy = session.clone();
        assert!(std::thread::spawn(move || {
            let _guard = copy.state.lock().unwrap();
            panic!("state lock fixture");
        })
        .join()
        .is_err());
        session.cancel();
        assert!(session.cancellation.is_cancelled());
    }

    #[test]
    fn provider_panic_wakes_waiters_and_preserves_recognized_words() {
        struct Crash;
        impl LlmProvider for Crash {
            fn name(&self) -> &str {
                "fault fixture"
            }
            fn is_available(&self) -> bool {
                true
            }
            fn process(&self, _: &LlmRequest) -> Result<String, CoreError> {
                panic!("provider fault fixture")
            }
        }
        let session = ProcessingSession::new("provider-fault".into());
        session
            .enqueue(
                0,
                ChunkSource::Mixed,
                "Recognized words".into(),
                Some((
                    Arc::new(Crash),
                    LlmRequest {
                        text: "Recognized words".into(),
                        system_prompt: String::new(),
                        context: None,
                        preceding_text: None,
                        allow_preceding_context: false,
                    },
                )),
                None,
            )
            .unwrap();
        let (done, result) = std::sync::mpsc::channel();
        let worker = session.clone();
        let thread = std::thread::spawn(move || {
            done.send(worker.wait_idle()).unwrap();
        });
        assert!(result
            .recv_timeout(std::time::Duration::from_secs(5))
            .unwrap()
            .is_err());
        thread.join().unwrap();
        assert!(session.finish().is_err());
        assert_eq!(session.text(), "Recognized words");
    }
    #[test]
    fn context_is_bounded_and_never_crosses_sources_or_sessions() {
        struct Inspect(Arc<Mutex<Vec<LlmRequest>>>);
        impl LlmProvider for Inspect {
            fn name(&self) -> &str {
                "inspect"
            }
            fn is_available(&self) -> bool {
                true
            }
            fn process(&self, r: &LlmRequest) -> Result<String, CoreError> {
                self.0.lock().unwrap().push(r.clone());
                Ok(r.text.clone())
            }
        }
        let observed = Arc::new(Mutex::new(Vec::new()));
        let provider: Arc<dyn LlmProvider> = Arc::new(Inspect(observed.clone()));
        let session = ProcessingSession::new("context".into());
        session
            .enqueue(
                0,
                ChunkSource::Mic,
                "Åsa godkände inte 42 poster.".into(),
                None,
                None,
            )
            .unwrap();
        session
            .enqueue(
                0,
                ChunkSource::System,
                "Other speaker must not leak".into(),
                None,
                None,
            )
            .unwrap();
        let r = LlmRequest {
            text: "Det gäller version 1.2.".into(),
            preceding_text: None,
            allow_preceding_context: true,
            system_prompt: "Polish".into(),
            context: None,
        };
        session
            .enqueue(
                1,
                ChunkSource::Mic,
                r.text.clone(),
                Some((provider.clone(), r.clone())),
                None,
            )
            .unwrap();
        session.wait_idle().unwrap();
        assert_eq!(
            observed.lock().unwrap()[0].preceding_text.as_deref(),
            Some("Åsa godkände inte 42 poster.")
        );
        session
            .enqueue(2, ChunkSource::Mic, "word ".repeat(200), None, None)
            .unwrap();
        session
            .enqueue(
                3,
                ChunkSource::Mic,
                r.text.clone(),
                Some((provider.clone(), r.clone())),
                None,
            )
            .unwrap();
        session.finish().unwrap();
        assert_eq!(
            observed.lock().unwrap()[1]
                .preceding_text
                .as_ref()
                .unwrap()
                .split_whitespace()
                .count(),
            120
        );
        let other = ProcessingSession::new("other".into());
        other
            .enqueue(
                0,
                ChunkSource::Mic,
                r.text.clone(),
                Some((provider, r)),
                None,
            )
            .unwrap();
        other.finish().unwrap();
        assert!(observed.lock().unwrap()[2].preceding_text.is_none());
    }

    #[test]
    fn orders_by_identity_and_rejects_duplicates() {
        let s = ProcessingSession::new("test".into());
        s.enqueue(1, ChunkSource::Mic, "second".into(), None, None)
            .unwrap();
        s.enqueue(0, ChunkSource::Mic, "first".into(), None, None)
            .unwrap();
        assert!(s
            .enqueue(0, ChunkSource::Mic, "duplicate".into(), None, None)
            .is_err());
        let (text, summary, _) = s.finish().unwrap();
        assert_eq!(text, "first second");
        assert_eq!(text, summary.recognized_text);
        assert!(s
            .enqueue(2, ChunkSource::Mic, "late".into(), None, None)
            .is_err());
    }
    #[test]
    fn cancelled_session_rejects_finish_and_callbacks() {
        let s = ProcessingSession::new("cancel".into());
        s.cancel();
        assert!(s.finish().is_err());
    }
}

#[cfg(test)]
mod worker_tests {
    use super::*;
    use std::{sync::mpsc, time::Duration};
    struct HeldProvider {
        entered: mpsc::Sender<()>,
        release: Arc<(Mutex<bool>, Condvar)>,
    }
    impl LlmProvider for HeldProvider {
        fn name(&self) -> &str {
            "held"
        }
        fn is_available(&self) -> bool {
            true
        }
        fn process(&self, request: &LlmRequest) -> Result<String, CoreError> {
            self.process_cancellable(request, &CancellationToken::new(), &|_| {})
        }
        fn process_cancellable(
            &self,
            request: &LlmRequest,
            cancel: &CancellationToken,
            _: &(dyn Fn(&str) + Send + Sync),
        ) -> Result<String, CoreError> {
            let _ = self.entered.send(());
            let (lock, wake) = &*self.release;
            let mut released = lock.lock().unwrap();
            while !*released {
                if cancel.is_cancelled() {
                    return Err(CoreError::LlmError("cancelled".into()));
                }
                released = wake
                    .wait_timeout(released, Duration::from_millis(10))
                    .unwrap()
                    .0;
            }
            Ok(request.text.to_uppercase())
        }
    }
    fn request(index: u32) -> LlmRequest {
        LlmRequest {
            preceding_text: None,
            allow_preceding_context: false,
            text: format!("chunk {index}"),
            system_prompt: "polish".into(),
            context: None,
        }
    }
    #[test]
    fn queue_has_one_active_and_eight_waiting_and_preserves_skipped_text() {
        let (tx, rx) = mpsc::channel();
        let release = Arc::new((Mutex::new(false), Condvar::new()));
        let provider: Arc<dyn LlmProvider> = Arc::new(HeldProvider {
            entered: tx,
            release: release.clone(),
        });
        let s = ProcessingSession::new("bounded".into());
        s.enqueue(
            0,
            ChunkSource::Mixed,
            "chunk 0".into(),
            Some((provider.clone(), request(0))),
            None,
        )
        .unwrap();
        rx.recv_timeout(Duration::from_secs(2)).unwrap();
        for index in 1..=9 {
            s.enqueue(
                index,
                ChunkSource::Mixed,
                format!("chunk {index}"),
                Some((provider.clone(), request(index))),
                None,
            )
            .unwrap();
        }
        assert!(s
            .events()
            .iter()
            .any(|e| e.chunk_id == 9 && matches!(e.state, ProcessingState::Failed)));
        assert!(rx.try_recv().is_err(), "only one request can be active");
        *release.0.lock().unwrap() = true;
        release.1.notify_all();
        let (text, summary, error) = s.finish().unwrap();
        assert!(text.starts_with("CHUNK 0"));
        assert!(text.ends_with("chunk 9"));
        assert!(summary.recognized_text.starts_with("chunk 0"));
        assert!(error.is_some());
    }
    #[test]
    fn cancellation_aborts_active_request_and_suppresses_completion() {
        let (tx, rx) = mpsc::channel();
        let release = Arc::new((Mutex::new(false), Condvar::new()));
        let s = ProcessingSession::new("cancel-active".into());
        s.enqueue(
            0,
            ChunkSource::Mic,
            "raw".into(),
            Some((
                Arc::new(HeldProvider {
                    entered: tx,
                    release,
                }),
                request(0),
            )),
            None,
        )
        .unwrap();
        rx.recv_timeout(Duration::from_secs(2)).unwrap();
        s.events();
        s.cancel();
        assert!(s.finish().is_err());
        assert!(!s
            .events()
            .iter()
            .any(|e| matches!(e.state, ProcessingState::Processed)));
    }
    #[test]
    fn over_limit_input_is_kept_in_full() {
        let s = ProcessingSession::new("limit".into());
        let raw = "recognized ".repeat(20000);
        s.enqueue(
            0,
            ChunkSource::Mixed,
            raw.clone(),
            None,
            Some("input limit".into()),
        )
        .unwrap();
        let (text, summary, _) = s.finish().unwrap();
        assert_eq!(text, raw);
        assert_eq!(summary.recognized_text, raw);
    }
}

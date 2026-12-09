//! Experimental local speaker separation. Speaker IDs are recording-local, not identities.
//! Never use a voice, an attendee list or a guessed name as proof of a person's identity.
use crate::{models, CoreError, TimestampedSegment};
use parakeet_rs::sortformer::{DiarizationConfig, Sortformer, SpeakerSegment, NUM_SPEAKERS};
use std::path::Path;

pub const MODEL_ID: &str = "nemotron-3-diarization";
pub const MODEL_FILE: &str = "nemotron3_diar_v3.onnx";
const RATE: f64 = 16_000.0;
const UNKNOWN: &str = "Unknown speaker";
const OVERLAP: &str = "Overlapping speech";
const UNAVAILABLE: &str = "System audio";

#[derive(Debug, Clone, Copy, serde::Serialize, serde::Deserialize)]
pub struct SpeakerActivity {
    pub start_secs: f64,
    pub end_secs: f64,
    pub speaker_id: usize,
}

impl From<SpeakerSegment> for SpeakerActivity {
    fn from(segment: SpeakerSegment) -> Self {
        Self {
            start_secs: segment.start as f64 / RATE,
            end_secs: segment.end as f64 / RATE,
            speaker_id: segment.speaker_id,
        }
    }
}

pub struct LocalDiarizer {
    model: Sortformer,
}

impl LocalDiarizer {
    /// Load only the pinned, checksum-verified model files. Each session owns independent state.
    pub fn load(root: &Path, threads: u32) -> Result<Self, CoreError> {
        let manifest = models::model_file_set(MODEL_ID)
            .ok_or_else(|| CoreError::ModelNotFound(MODEL_ID.into()))?;
        let directory = models::model_path(root, MODEL_ID);
        models::verify_model(&directory, manifest)?;
        Self::load_verified(&directory, threads)
    }

    fn load_verified(directory: &Path, threads: u32) -> Result<Self, CoreError> {
        let model = Sortformer::with_config(
            directory.join(MODEL_FILE),
            Some(crate::stt::execution_config(threads)?),
            DiarizationConfig::default(),
        )
        .map_err(|error| CoreError::ModelLoadFailed(error.to_string()))?;
        Ok(Self { model })
    }

    /// Reset all recording-local speaker state before evaluating another fixture.
    pub fn reset(&mut self) {
        self.model.reset_state();
    }

    /// Feed consecutive non-overlapping audio, retaining the model's speaker cache.
    /// Returned activity intervals are relative to this slice.
    pub fn activity(&mut self, samples: &[f32]) -> Result<Vec<SpeakerActivity>, CoreError> {
        if samples.is_empty() {
            return Ok(Vec::new());
        }
        if samples.iter().any(|sample| !sample.is_finite()) {
            return Err(CoreError::AudioError(
                "Diarization requires finite mono audio".into(),
            ));
        }
        self.model
            .diarize_chunk(samples)
            .map(|segments| segments.into_iter().map(Into::into).collect())
            .map_err(|error| CoreError::TranscriptionFailed(error.to_string()))
    }
}

pub enum MeetingDiarization {
    Disabled,
    Pending,
    Ready(Box<LocalDiarizer>),
    Unavailable,
}

impl MeetingDiarization {
    pub fn new(enabled: bool) -> Self {
        if enabled {
            Self::Pending
        } else {
            Self::Disabled
        }
    }

    pub fn enabled(&self) -> bool {
        !matches!(self, Self::Disabled)
    }

    /// If the optional model cannot initialize or a slice fails, preserve recognition and
    /// mark all subsequent system-audio text as unattributed. Never invent a speaker ID.
    pub fn attribute(
        &mut self,
        root: &Path,
        threads: u32,
        samples: &[f32],
        overlap_secs: f64,
        words: Vec<TimestampedSegment>,
    ) -> Vec<TimestampedSegment> {
        if matches!(self, Self::Pending) {
            *self = match LocalDiarizer::load(root, threads) {
                Ok(model) => Self::Ready(Box::new(model)),
                Err(_) => {
                    log::warn!("Optional local diarization unavailable; retaining system audio attribution");
                    Self::Unavailable
                }
            };
        }
        // Do not feed overlap twice; the ASR timestamps retain the original slice position.
        let bounded_samples = if overlap_secs.is_finite() {
            (overlap_secs.max(0.0) * RATE)
                .round()
                .min(samples.len() as f64)
        } else {
            0.0
        };
        #[expect(
            clippy::cast_possible_truncation,
            clippy::cast_sign_loss,
            reason = "Rounded, finite, nonnegative sample count is bounded by the actual buffer"
        )]
        let skip = (bounded_samples as usize).min(samples.len());
        if let Self::Ready(model) = self {
            match model.activity(samples.get(skip..).unwrap_or_default()) {
                Ok(activity) => return attribute_words(words, &activity, skip as f64 / RATE),
                Err(_) => {
                    log::warn!("Local diarization failed; retaining system audio attribution");
                    *self = Self::Unavailable;
                }
            }
        }
        words
            .into_iter()
            .filter(|word| word.end_secs > overlap_secs)
            .map(|mut word| {
                word.speaker = Some(UNAVAILABLE.into());
                word
            })
            .collect()
    }
}

fn intersection(start: f64, end: f64, other_start: f64, other_end: f64) -> f64 {
    (end.min(other_end) - start.max(other_start)).max(0.0)
}

/// Conservative word-level association. Multiple substantial speaker candidates are explicitly
/// ambiguous; simultaneous speech is not guessed or attributed to a named participant.
pub fn attribute_words(
    words: Vec<TimestampedSegment>,
    activity: &[SpeakerActivity],
    offset_secs: f64,
) -> Vec<TimestampedSegment> {
    words
        .into_iter()
        .filter(|word| word.end_secs > offset_secs)
        .map(|mut word| {
            let start = (word.start_secs - offset_secs).max(0.0);
            let end = word.end_secs - offset_secs;
            let duration = end - start;
            let mut coverage = [0.0_f64; NUM_SPEAKERS];
            let mut overlaps = false;
            if duration > 0.0 && duration.is_finite() {
                for (index, segment) in activity.iter().enumerate() {
                    if segment.speaker_id >= NUM_SPEAKERS
                        || !segment.start_secs.is_finite()
                        || !segment.end_secs.is_finite()
                        || segment.end_secs <= segment.start_secs
                    {
                        continue;
                    }
                    let covered = intersection(start, end, segment.start_secs, segment.end_secs);
                    if let Some(value) = coverage.get_mut(segment.speaker_id) {
                        *value += covered;
                    }
                    if covered > 0.0
                        && activity.iter().skip(index + 1).any(|other| {
                            other.speaker_id < NUM_SPEAKERS
                                && other.speaker_id != segment.speaker_id
                                && other.start_secs.is_finite()
                                && other.end_secs.is_finite()
                                && intersection(
                                    start.max(segment.start_secs),
                                    end.min(segment.end_secs),
                                    other.start_secs,
                                    other.end_secs,
                                ) >= 0.2 * duration
                        })
                    {
                        overlaps = true;
                    }
                }
            }
            let best = coverage
                .iter()
                .enumerate()
                .max_by(|a, b| a.1.total_cmp(b.1));
            let substantial = coverage
                .iter()
                .filter(|&&value| value >= 0.25 * duration)
                .count();
            word.speaker = Some(if overlaps {
                OVERLAP.into()
            } else if let Some((speaker, _)) = best.filter(|(_, covered)| {
                duration > 0.0 && **covered >= 0.5 * duration && substantial == 1
            }) {
                format!("Speaker {}", speaker + 1)
            } else {
                UNKNOWN.into()
            });
            word
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    fn word(start_secs: f64, end_secs: f64) -> TimestampedSegment {
        TimestampedSegment {
            text: "word".into(),
            start_secs,
            end_secs,
            speaker: None,
        }
    }
    fn activity(start_secs: f64, end_secs: f64, speaker_id: usize) -> SpeakerActivity {
        SpeakerActivity {
            start_secs,
            end_secs,
            speaker_id,
        }
    }
    #[test]
    fn overlap_and_ambiguity_are_not_invented_as_speaker_identity() {
        let turns = vec![
            activity(0., 1., 0),
            activity(1., 2., 1),
            activity(1.5, 2., 0),
        ];
        let result = attribute_words(
            vec![
                word(0.1, 0.8),
                word(0.9, 1.1),
                word(1.1, 1.4),
                word(1.6, 1.9),
                word(2.1, 2.5),
            ],
            &turns,
            0.,
        );
        assert_eq!(
            result
                .into_iter()
                .filter_map(|w| w.speaker)
                .collect::<Vec<_>>(),
            ["Speaker 1", UNKNOWN, "Speaker 2", OVERLAP, UNKNOWN]
        );
    }
    #[test]
    fn offset_alignment_removes_repeated_overlap_and_preserves_crossing_words() {
        let result = attribute_words(
            vec![word(0.1, 0.2), word(0.8, 1.2), word(1.4, 1.6)],
            &[activity(0., 2., 2)],
            1.,
        );
        assert_eq!(result.len(), 2);
        assert_eq!(result[0].start_secs, 0.8);
        assert_eq!(result[0].speaker.as_deref(), Some("Speaker 3"));
        assert_eq!(result[1].speaker.as_deref(), Some("Speaker 3"));
    }
    #[test]
    fn speaker_boundaries_survive_sentence_grouping() {
        let mut first = word(0.0, 0.5);
        first.speaker = Some("Speaker 1".into());
        let mut second = word(0.5, 1.0);
        second.speaker = Some("Speaker 2".into());
        let segments = crate::stt::group_timed_words(vec![first, second]);
        assert_eq!(segments.len(), 2);
    }

    #[test]
    fn missing_model_is_unavailable_not_a_false_speaker() {
        let directory = tempfile::tempdir().unwrap();
        let mut session = MeetingDiarization::new(true);
        let result = session.attribute(directory.path(), 4, &[0.; 100], 0., vec![word(0., 0.1)]);
        assert_eq!(result[0].speaker.as_deref(), Some(UNAVAILABLE));
        assert!(matches!(session, MeetingDiarization::Unavailable));
    }
}

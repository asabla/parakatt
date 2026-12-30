import AppKit
import Combine
import HotKey
import os.log
import ParakattCore
import UserNotifications

private let signpostLog = OSLog(subsystem: "com.parakatt.app", category: .pointsOfInterest)

/// Observable application state shared across the UI.
///
/// Coordinates recording, transcription, and text insertion.
///
/// `@MainActor` is required: this class owns `@Published` properties
/// that drive SwiftUI surfaces, and historically there were ad-hoc
/// `DispatchQueue.main.async` calls scattered throughout to keep
/// updates on the main thread. Pinning the whole class to `@MainActor`
/// lets the compiler enforce that — any background-thread call site
/// has to explicitly hop back via `Task { @MainActor in … }` or
/// `DispatchQueue.main.async`.
@MainActor
class AppState: ObservableObject, HotkeyRecording {
    // MARK: - Coordinators
    //
    // Long-term we want @Published state grouped by concern. PR 5 of
    // the code-review backlog lands the SettingsCoordinator and
    // ContextCoordinator (the smallest, most cohesive groups) plus
    // skeletons for Recording / Meeting / Model. Follow-up PRs fill
    // out the remaining three and migrate their state out of AppState.
    //
    // AppState forwards each coordinator's objectWillChange into its
    // own so SwiftUI surfaces that observe `appState` keep updating
    // when coordinator state changes. Views that want a Binding into
    // a coordinator-owned field should use `$appState.settings.foo`
    // rather than going through a computed shim on AppState.
    @Published var settings = SettingsCoordinator()
    @Published var context = ContextCoordinator()
    @Published var recording = RecordingCoordinator()
    @Published var meeting = MeetingCoordinator()
    @Published var model = ModelCoordinator()

    private var coordinatorCancellables = Set<AnyCancellable>()

    // MARK: - Recording state (lives on RecordingCoordinator)
    //
    // Computed shims keep every existing `appState.isRecording = …`
    // call site working without touching it. RecordingCoordinator
    // owns the @Published storage; AppState's init() already forwards
    // its objectWillChange so SwiftUI keeps re-rendering.

    var isRecording: Bool {
        get { recording.isRecording }
        set { recording.isRecording = newValue }
    }
    var isProcessing: Bool {
        get { recording.isProcessing }
        set { recording.isProcessing = newValue }
    }
    var lastTranscription: String? {
        get { recording.lastTranscription }
        set { recording.lastTranscription = newValue }
    }
    var liveTranscription: String? {
        get { recording.liveTranscription }
        set {
            if recording.liveTranscription == nil, let newValue, !newValue.isEmpty {
                os_signpost(.event, log: signpostLog, name: "FirstTranscriptText")
            }
            recording.liveTranscription = newValue
        }
    }
    var currentAudioLevel: Float {
        get { recording.currentAudioLevel }
        set { recording.currentAudioLevel = newValue }
    }
    var silenceDetected: Bool {
        get { recording.silenceDetected }
        set { recording.silenceDetected = newValue }
    }
    var audioClippingDetected: Bool {
        get { recording.audioClippingDetected }
        set { recording.audioClippingDetected = newValue }
    }
    var livePreviewCommitted: String {
        get { recording.livePreviewCommitted }
        set { recording.livePreviewCommitted = newValue }
    }
    var livePreviewTentative: String {
        get { recording.livePreviewTentative }
        set { recording.livePreviewTentative = newValue }
    }

    // MARK: - Published state (still on AppState)

    @Published var isModelLoaded = false
    @Published var activeModelId: String?
    @Published var errorMessage: String?
    @Published var needsModelDownload = false
    @Published var isDownloading = false
    @Published var downloadProgress: ParakattCore.DownloadProgress?

    // Meeting state belongs to the meeting coordinator.
    var isMeetingActive: Bool {
        get { meeting.isMeetingActive }
        set { meeting.isMeetingActive = newValue }
    }
    var isMeetingPaused: Bool {
        get { meeting.isMeetingPaused }
        set { meeting.isMeetingPaused = newValue }
    }
    var meetingElapsedTime: TimeInterval {
        get { meeting.meetingElapsedTime }
        set { meeting.meetingElapsedTime = newValue }
    }
    var meetingTranscription: String? {
        get { meeting.meetingTranscription }
        set { meeting.meetingTranscription = newValue }
    }
    var meetingLatestChunk: String? {
        get { meeting.meetingLatestChunk }
        set { meeting.meetingLatestChunk = newValue }
    }
    var meetingSegments: [TimestampedSegment] {
        get { meeting.meetingSegments }
        set { meeting.meetingSegments = newValue }
    }
    var meetingLatestChunkStartSecs: Double? {
        get { meeting.meetingLatestChunkStartSecs }
        set { meeting.meetingLatestChunkStartSecs = newValue }
    }
    var meetingAudioStatus: MeetingAudioStatus {
        get { meeting.meetingAudioStatus }
        set { meeting.meetingAudioStatus = newValue }
    }
    var meetingMicLevel: Float {
        get { meeting.meetingMicLevel }
        set { meeting.meetingMicLevel = newValue }
    }
    /// Seconds of audio required before the first chunk transcribes.
    /// Surfaced to the UI so it can draw a "until first batch" progress bar.
    var meetingFirstChunkSecs: Double { 30.0 }
    /// Seconds between subsequent chunk dispatches after the first.
    var meetingChunkIntervalSecs: Double { 28.0 }

    /// When the system-audio side first started reporting silent/empty.
    /// Used to decide when to escalate to a user-visible warning.
    private var systemSilentSince: Date?
    /// Rolling signal-quality threshold (dBFS) below which a source counts
    /// as "silent". -60 dBFS matches the tap health threshold.
    private let meetingSilenceDbfsThreshold: Double = -60.0
    /// Seconds of continuous system-silent before we surface a user warning.
    private let meetingSilenceWarnAfterSecs: TimeInterval = 15

    // Behavior settings live on SettingsCoordinator; these computed
    // shims keep existing call sites (`appState.autoPaste = ...` etc.)
    // working without touching every reference.
    var autoPaste: Bool {
        get { settings.autoPaste }
        set { settings.autoPaste = newValue }
    }
    var showRecordingOverlay: Bool {
        get { settings.showRecordingOverlay }
        set { settings.showRecordingOverlay = newValue }
    }
    var debugMode: Bool {
        get { settings.debugMode }
        set { settings.debugMode = newValue }
    }
    var speakerLabelsEnabled: Bool {
        get { settings.speakerLabelsEnabled }
        set { settings.speakerLabelsEnabled = newValue }
    }
    var activeMode: String {
        get { settings.activeMode }
        set {
            do {
                try bridge?.setActiveMode(newValue)
                settings.activeMode = newValue
            } catch { errorMessage = "Could not select transcription mode: \(error.localizedDescription)" }
        }
    }

    struct RecordingContext {
        let mode: String
        let application: AppContextInfo?
    }
    private(set) var recordingContext = RecordingContext(mode: "dictation", application: nil)

    /// Capture once so app switches or setting changes cannot change a running recording.
    func prepareRecordingContext(_ application: AppContextInfo?) throws {
        let mode = try bridge?.resolveModeForApp(bundleId: application?.appBundleId) ?? activeMode
        recordingContext = RecordingContext(mode: mode, application: application)
    }

    // Audio source selection lives on ContextCoordinator.
    var selectedAudioSourcePID: pid_t? {
        get { context.selectedAudioSourcePID }
        set { context.selectedAudioSourcePID = newValue }
    }
    var selectedAudioSourceName: String? {
        get { context.selectedAudioSourceName }
        set { context.selectedAudioSourceName = newValue }
    }

    // MARK: - Services

    /// Set by AppDelegate after init; used for hotkey reconfiguration.
    var hotkeyService: HotkeyService?
    private var audioCaptureService: AudioCaptureService?
    private var textInsertionService: TextInsertionService?
    private var contextService: ContextService?

    @available(macOS 14.2, *)
    private var meetingSession: MeetingSessionService? {
        get { _meetingSession as? MeetingSessionService }
        set { _meetingSession = newValue }
    }
    private var _meetingSession: AnyObject?
    private var meetingElapsedTimer: Timer?

    // MARK: - Audio buffer

    private let speechWork = WorkCapacity(limit: 2)
    private let audioInput = RecordingAudioState()

    // MARK: - Incremental push-to-talk session

    /// Session ID for incremental processing (nil = short recording, single-shot).
    private var pttSessionId: String?
    private var pttChunkIndex: UInt32 = 0
    private var pttChunkTimer: Timer?
    private let pttChunkLock = NSLock()  // serializes chunk processing
    /// Accumulated text from processed chunks (used to compose live display).
    private var pttAccumulatedText: String?
    /// True while the audio engine is still running for a brief grace period after hotkey release.
    private var isCaptureDraining = false

    /// Seconds before transitioning from single-shot preview to incremental chunking.
    private let firstChunkDelaySecs: TimeInterval = 1.0
    /// How often the dispatch timer wakes up. Each tick decides
    /// whether the audio buffer is in a state where it should be
    /// flushed as a chunk (see `dispatchPttChunk` for the policy).
    /// Short interval keeps the loop responsive; the actual chunk
    /// rate is gated by the policy, not the timer.
    private let pttDispatchTickSecs: TimeInterval = 1.5
    /// Minimum audio (in seconds) required before we'll dispatch
    /// even an early chunk. Below this Parakeet's accuracy drops
    /// noticeably and we waste a model call.
    private let pttMinChunkSecs: Double = 2.0
    /// Hard upper bound on chunk size — if the speaker hasn't paused
    /// for this long we force-dispatch anyway so the user isn't
    /// stuck waiting for a natural break.
    private let pttMaxChunkSecs: Double = 12.0
    /// Number of consecutive silent audio callbacks (~100 ms each)
    /// that must have elapsed before we treat the current moment as
    /// a "natural pause" and flush. ~5 callbacks ≈ 500 ms.
    private let pttPauseSilenceCallbacks: Int = 5

    // MARK: - Engine bridge

    private let transcriptionQueue = DispatchQueue(label: "Parakatt.transcription", qos: .userInitiated)
    @Published var showTranscriptImport = false
    @Published var historyRevision: UInt64 = 0
    @Published var mediaImports: MediaImportService?
    @Published var modelInventoryRevision: UInt64 = 0
    private var modelQueryGeneration = UUID()
    private var bridge: CoreBridge?
    private var engineReady = false

    /// Cache-aware streaming live preview (Nemotron). Owned by the
    /// app, started/stopped per recording. Receives committed +
    /// tentative slices via its onUpdate callback.
    private var shortProcessing: SessionCancellation?
    private var processingEvents: TranscriptEventStore?
    private var processingPollTimer: Timer?
    private var previewFailedForRecording = false
    private var speechGeneration = UUID()
    var hotkeyRecordingID: UUID? { isRecording ? speechGeneration : nil }
    // MARK: - Lifecycle

    init(bridge: CoreBridge? = nil) {
        self.bridge = bridge
        // Forward each coordinator's objectWillChange into AppState's
        // own so SwiftUI surfaces that observe `appState` (rather than
        // a specific coordinator) keep updating when coordinator state
        // changes. Without this, computed shims on AppState that read
        // through to a coordinator wouldn't trigger view invalidation.
        for inner in [
            settings.objectWillChange,
            context.objectWillChange,
            model.objectWillChange,
        ] {
            inner
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &coordinatorCancellables)
        }
    }

    /// Initialize the Rust engine, audio services, and load settings from config.
    func initializeEngine() {
        // Set up file logging
        FileLogService.shared.logStartup()

        // Set up services
        textInsertionService = TextInsertionService()
        contextService = ContextService()

        // Create audio capture once — reused across all recording sessions
        let capture = AudioCaptureService()
        capture.onAudioSamples = { [weak self] samples in
            self?.appendAudioSamples(samples)
        }
        capture.onDeviceChanged = { [weak self, weak capture] in
            DispatchQueue.main.async {
                self?.recording.inputDeviceName = capture?.activeDeviceName ?? "Microphone disconnected"
                self?.recording.captureWarning = "The audio input changed. Check the selected microphone."
            }
        }
        audioCaptureService = capture

        NSLog("[Parakatt] Initializing engine...")

        // Create the engine (lightweight — no model loaded yet)
        do {
            bridge = try CoreBridge(
                modelsDir: modelsDirectory().path,
                configDir: configDirectory().path
            )
            if let bridge { settings.activeMode = bridge.getActiveMode() }
            if let bridge {
                let imports = MediaImportService(bridge: bridge, root: configDirectory().deletingLastPathComponent().appendingPathComponent("media"))
                imports.canTranscribe = { [weak self] in guard let self else { return false }; return self.isModelLoaded && !self.isRecording && !self.isMeetingActive && !self.isProcessing }
                imports.modelReady = { [weak self] in self?.isModelLoaded == true }
                imports.onChange = { [weak self] in self?.historyRevision &+= 1 }
                mediaImports = imports
            }
            engineReady = true
            NSLog("[Parakatt] Engine created")

            // Build the live preview service. It's a no-op until
            // start() is called and noop-fails gracefully if no
            // streaming model is loaded.
            if let bridge = bridge {
                let preview = LivePreviewService(bridge: bridge)
                preview.onUpdate = { [weak self] committed, tentative, _ in
                    guard let self else { return }
                    self.livePreviewCommitted = committed
                    self.livePreviewTentative = tentative
                    let display = tentative.isEmpty
                        ? committed
                        : (committed.isEmpty ? tentative : "\(committed) \(tentative)")
                    self.liveTranscription = display.isEmpty ? nil : display
                }
                preview.onError = { [weak self] msg in
                    NSLog("[Parakatt] LivePreview disabled: %@", msg)
                    self?.audioInput.previewActive = false
                    self?.previewFailedForRecording = true
                    self?.errorMessage = msg
                }
                audioInput.preview = preview
            }

            settings.recoveryAudio = bridge?.getRecoveryAudio() ?? false

            // Load behavior settings from config
            if let ap = try? bridge?.getAutoPaste() { autoPaste = ap }
            if let so = try? bridge?.getShowOverlay() { showRecordingOverlay = so }
            if let dm = try? bridge?.getDebugMode() { debugMode = dm }
            if let sl = try? bridge?.getSpeakerLabelsEnabled() { speakerLabelsEnabled = sl }
            if let enabled = try? bridge?.getDiarizationEnabled() { settings.diarizationEnabled = enabled }

            // Load API key from Keychain (not config file)
            loadLlmApiKeyFromKeychain()

            // Load preferred audio source from config
            if let bundleId = try? bridge?.getPreferredAudioSource() {
                if let pid = AudioSourceService.pidForBundleId(bundleId) {
                    selectedAudioSourcePID = pid
                    let name = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
                        .first?.localizedName ?? bundleId
                    selectedAudioSourceName = name
                    NSLog("[Parakatt] Restored preferred audio source: %@ (pid %d)", name, pid)
                } else {
                    selectedAudioSourcePID = -1 // Keep an unavailable selection distinct from all system audio.
                    selectedAudioSourceName = bundleId
                    NSLog("[Parakatt] Preferred audio source %@ not running", bundleId)
                }
            }
        } catch {
            errorMessage = "Failed to initialize engine: \(error.localizedDescription)"
            NSLog("[Parakatt] Engine init failed: \(error)")
            return
        }

        reloadSpeechModels()
    }

    private let modelLoadQueue = DispatchQueue(label: "com.parakatt.model-loading", qos: .userInitiated)
    private var modelLoadGeneration = UUID()
    private let finalModelGate = ModelStartupGate()
    private var captureHealthTimer: Timer?
    private var lastCaptureCallback = CFAbsoluteTimeGetCurrent()


    func reloadSpeechModels() {
        guard let bridge else { return }
        let generation = UUID()
        modelLoadGeneration = generation
        isModelLoaded = false
        finalModelGate.update(.loading)
        recording.modelStatus = "Loading transcription model"
        modelLoadQueue.async { [weak self] in
            let models = bridge.listModels()
            let settings = bridge.getSpeechSettings()
            let offline = models.first { $0.downloaded && $0.providerType == "parakeet" }
            let preview: ModelInfo?
            if let id = settings.previewModel { preview = models.first { $0.id == id && $0.downloaded } }
            else { preview = models.first { $0.downloaded && $0.id == "nemotron-speech-streaming-en-0.6b" } }
            do {
                if let offline { try bridge.loadModel(offline.id) }
                DispatchQueue.main.async { [self] in
                    guard let self, self.modelLoadGeneration == generation else { return }
                    self.isModelLoaded = offline != nil
                    self.recording.modelStatus = offline == nil ? "Transcription model unavailable" : "Transcription model ready"
                    self.activeModelId = offline?.id
                    self.needsModelDownload = offline == nil
                    self.finalModelGate.update(offline == nil ? .failed("No verified final model is available. Repair or download Parakeet v3 in Settings.") : .ready)
                }
                // A settings change invalidates the earlier selection, even if
                // the final model finished loading before preview startup.
                let current = bridge.getSpeechSettings()
                if let preview, bridge.streamingPreviewEnabled(),
                   current.previewModel == settings.previewModel,
                   current.language == settings.language, current.cpuThreads == settings.cpuThreads {
                    try bridge.loadModel(preview.id)
                }
            } catch {
                DispatchQueue.main.async { [self] in
                    guard let self, self.modelLoadGeneration == generation else { return }
                    self.errorMessage = error.localizedDescription
                    if !self.isModelLoaded { self.finalModelGate.update(.failed(error.localizedDescription)) }
                }
            }
        }
    }

    /// Clean up all running sessions and audio capture on app termination.
    func shutdown() {
        mediaImports?.shutdown()
        shortProcessing?.cancel()
        audioInput.preview?.cancel()
        stopRecording()
        if let sessionId = pttSessionId {
            bridge?.cancelSession(sessionId: sessionId)
            pttSessionId = nil
        }
        if #available(macOS 14.2, *) {
            cancelMeeting()
        }
        bridge = nil
    }

    // MARK: - Recording

    /// Opt-in replay uses the normal stop/final pipeline without opening a device.
    func prepareRecordingLatencyFixture(samples: [Float], preview: Bool, incremental: Bool) throws {
        guard ProcessInfo.processInfo.environment["PARAKATT_STOP_LATENCY"] != nil,
              ProcessInfo.processInfo.environment["PARAKATT_DATA_ROOT"] != nil,
              let bridge, bridge.isModelLoaded(), !isRecording, !isProcessing,
              !isCaptureDraining, !isStreamTranscribing else {
            throw NSError(domain: "ParakattLatencyFixture", code: 1)
        }
        autoPaste = false
        activeMode = "dictation"
        isModelLoaded = true
        finalModelGate.update(.ready)
        speechGeneration = UUID()
        try prepareRecordingContext(nil)
        lastTranscription = nil
        liveTranscription = nil
        errorMessage = nil
        pttSessionId = nil
        pttChunkIndex = 0
        pttAccumulatedText = nil
        audioInput.silentCallbacks = 0
        lastStreamingSampleCount = 0
        audioInput.lock.lock()
        audioInput.buffer.removeAll()
        audioInput.buffer.append(contentsOf: samples)
        audioInput.lock.unlock()
        isRecording = true
        if incremental { startIncrementalSession() }
        if preview { updateLiveTranscription() }
    }

    var latencyFixtureDraining: Bool { isCaptureDraining }
    var latencyFixturePreviewInFlight: Bool { isStreamTranscribing }

    /// Start a push-to-talk recording session via AVAudioEngine.
    func startRecording() {
        let controlSignpost = OSSignpostID(log: signpostLog)
        os_signpost(.begin, log: signpostLog, name: "RecordingControlStart", signpostID: controlSignpost)
        defer { os_signpost(.end, log: signpostLog, name: "RecordingControlStart", signpostID: controlSignpost) }
        guard !isRecording, !isCaptureDraining else {
            NSLog("[Parakatt] startRecording called but already recording or draining — ignoring")
            return
        }
        guard engineReady else {
            errorMessage = "Cannot record — download and load a model in Settings first"
            NSLog("[Parakatt] Cannot record: engine not ready (modelLoaded=%d)", isModelLoaded ? 1 : 0)
            return
        }

        shortProcessing?.cancel()
        shortProcessing = nil
        if let sessionID = pttSessionId { bridge?.cancelSession(sessionId: sessionID) }
        closeProcessing()
        speechGeneration = UUID()
        previewFailedForRecording = false
        isProcessing = false
        // Set immediately after guard to prevent race with rapid start/stop.
        isRecording = true

        audioInput.sampleCount = 0
        audioInput.silentCallbacks = 0
        silenceDetected = false
        audioClippingDetected = false
        audioInput.longRecordingWarned = false
        pttSessionId = nil
        pttChunkIndex = 0
        pttChunkTimer?.invalidate()
        pttChunkTimer = nil
        pttAccumulatedText = nil

        audioInput.lock.lock()
        audioInput.buffer.removeAll()
        audioInput.lock.unlock()

        do {
            try prepareRecordingContext(contextService?.currentContext())
            if let bridge {
                let generation = speechGeneration
                audioInput.journal = try CaptureJournal(bridge: bridge, id: generation.uuidString, source: "push_to_talk", mode: recordingContext.mode) { [weak self] message in
                    guard let self, self.speechGeneration == generation else { return }
                    self.errorMessage = message
                    self.recording.captureWarning = message
                    if self.isRecording { self.stopRecording() }
                }
            }
            try audioCaptureService?.startCapture()
            recording.inputDeviceName = audioCaptureService?.activeDeviceName ?? "Unknown microphone"
            recording.captureWarning = nil
            lastCaptureCallback = CFAbsoluteTimeGetCurrent()
            captureHealthTimer?.invalidate()
            captureHealthTimer = MainActorTimer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] in
                Task { @MainActor in
                    guard let self, self.isRecording else { return }
                    let warning = CFAbsoluteTimeGetCurrent() - self.lastCaptureCallback > 2
                        ? "The microphone stopped sending audio. Check its connection."
                        : (self.silenceDetected ? "No microphone signal. Check the selected input and mute control." : nil)
                    if self.recording.captureWarning != warning { self.recording.captureWarning = warning }
                }
            }
            currentAudioLevel = 0
            liveTranscription = nil
            errorMessage = nil
            livePreviewCommitted = ""
            livePreviewTentative = ""

            // Try to start the cache-aware streaming preview. If
            // the streaming model isn't loaded (non-English user
            // who didn't download Nemotron, or first launch), this
            // gracefully falls back to the buffered v3 + LA-2 path
            // via the throwaway streaming preview below.
            if let preview = audioInput.preview, preview.isStreamingAvailable {
                do {
                    _ = try preview.start()
                    audioInput.previewActive = true
                    NSLog("[Parakatt] Live preview: streaming path active")
                } catch {
                    audioInput.previewActive = false
                    NSLog("[Parakatt] Live preview start failed: %@ — falling back to buffered preview", error.localizedDescription)
                }
            } else {
                audioInput.previewActive = false
            }

            // Start throwaway buffered preview for immediate feedback.
            // This is the fallback path for users without the streaming
            // model, AND it runs alongside the streaming preview as a
            // safety net while the streaming model warms up.
            startStreamingUpdates()

            // After 5s, transition to incremental session-based processing.
            pttChunkTimer = MainActorTimer.scheduledTimer(
                withTimeInterval: firstChunkDelaySecs,
                repeats: false
            ) { [weak self] in
                self?.startIncrementalSession()
            }

            NSLog("[Parakatt] Recording STARTED (modelLoaded=%d, incremental after %.0fs)",
                  isModelLoaded ? 1 : 0, firstChunkDelaySecs)
        } catch {
            isRecording = false
            let journal = audioInput.journal
            transcriptionQueue.async { journal?.finish() }
            errorMessage = "Failed to start recording: \(error.localizedDescription)"
            NSLog("[Parakatt] Recording FAILED: %@", error.localizedDescription)
        }
    }

    /// Grace period (seconds) after hotkey release before stopping audio capture.
    /// Allows the AVAudioEngine tap to deliver remaining buffered samples (~256ms).
    /// Grace period after the user releases the hotkey before we
    /// stop the audio engine. AVAudioEngine has a hardware buffer
    /// in flight; if we tear down too quickly the last few hundred
    /// milliseconds of audio (often the trailing word of the user's
    /// final sentence) never make it into our buffer. 600 ms covers
    /// the typical CoreAudio buffer + a margin for slow speakers.
    private let captureDrainDelaySecs: TimeInterval = 0.6

    /// Stop recording and process the captured audio through the STT pipeline.
    func stopRecording() {
        let controlSignpost = OSSignpostID(log: signpostLog)
        os_signpost(.begin, log: signpostLog, name: "RecordingControlStop", signpostID: controlSignpost)
        defer { os_signpost(.end, log: signpostLog, name: "RecordingControlStop", signpostID: controlSignpost) }
        guard isRecording else { return }

        pttChunkTimer?.invalidate()
        pttChunkTimer = nil
        stopStreamingUpdates()
        captureHealthTimer?.invalidate()
        captureHealthTimer = nil
        isProcessing = true
        isRecording = false
        currentAudioLevel = 0
        isCaptureDraining = true

        // End optional model work at Stop, before the capture drain and final queue.
        if let bpId = bufferedPreviewSessionId {
            let final = (try? bridge?.bufferedPreviewFinish(sessionId: bpId)) ?? ""
            bufferedPreviewSessionId = nil
            if !final.isEmpty {
                livePreviewCommitted = final
                livePreviewTentative = ""
                liveTranscription = final
            }
        }

        // Keep audio capture running briefly so the hardware buffer can drain,
        // then stop capture and process the tail.
        DispatchQueue.main.asyncAfter(deadline: .now() + captureDrainDelaySecs) { [weak self] in
            self?.finishStopRecording()
        }
    }

    /// Called after the capture drain grace period to stop capture and process remaining audio.
    private func finishStopRecording() {
        audioCaptureService?.stopCapture()
        let journal = audioInput.journal
        transcriptionQueue.async { journal?.finish() }
        // Re-prewarm so the next hotkey press doesn't pay the macOS
        // mic cold-start cost (which can be 2-5s after a few seconds
        // of inactivity). The pre-warm fills a 500ms ring that the
        // next startCapture() drains as pre-roll.
        //
        // Bounded to a 20s warm window: if no new recording starts
        // within that time the engine is torn down so the macOS
        // orange mic indicator actually turns off. Successive
        // dictations within the window stay warm (no cold-start).
        audioCaptureService?.prewarm(windowSecs: 20)
        isCaptureDraining = false

        // Tear down the live preview session and grab its final
        // committed text. This becomes the canonical preview while
        // the commit pipeline finishes processing the buffer tail.
        if audioInput.previewActive {
            audioInput.previewActive = false
            let generation = speechGeneration
            let previewText = liveTranscription
            audioInput.preview?.stop { [weak self] finalText in
                guard let self, self.speechGeneration == generation,
                      self.liveTranscription == previewText,
                      !self.isRecording, self.isProcessing, !finalText.isEmpty else { return }
                self.livePreviewCommitted = finalText
                self.livePreviewTentative = ""
                self.liveTranscription = finalText
            }
        }

        isProcessing = true
        let generation = speechGeneration
        finalModelGate.whenReady { [weak self] error in
            guard let self, self.speechGeneration == generation else { return }
            if let error {
                self.isProcessing = false
                self.errorMessage = "Transcription model is unavailable: \(error)"
                return
            }
            self.finishCapturedRecording()
        }
    }

    private func finishCapturedRecording() {
        if let sessionId = pttSessionId {
            // Path B: incremental session was active — only process the tail.
            isProcessing = true
            let generation = speechGeneration
            // Keep liveTranscription visible while processing the tail.
            NSLog("[Parakatt] Recording stopped (incremental session, processing tail)")

            audioInput.lock.lock()
            let remainingSamples = Array(audioInput.buffer)
            audioInput.buffer.removeAll()
            audioInput.lock.unlock()

            let context = recordingContext.application
            let mode = recordingContext.mode
            let currentIndex = pttChunkIndex
            let journal = audioInput.journal

            let bridge = self.bridge
            transcriptionQueue.async { [weak self] in
                guard let self, let bridge else {
                    DispatchQueue.main.async { [self] in self?.isProcessing = false }
                    return
                }

                journal?.finish()
                // Wait for any in-flight chunk to complete, then run the
                // tail under the same lock. Scoped so the lock is released
                // before the (potentially slow) finishSession call below,
                // even if a future edit adds an early return inside.
                do {
                    self.pttChunkLock.lock()
                    defer { self.pttChunkLock.unlock() }

                    let retainedOverlap = currentIndex >= 2 ? Int(self.overlapDurationSecs * Double(self.sttSampleRate)) : 0
                    if remainingSamples.count - retainedOverlap >= Int(self.sttSampleRate / 10) {
                        do {
                            let result = try bridge.processChunk(
                                sessionId: sessionId,
                                audioSamples: remainingSamples,
                                sampleRate: self.sttSampleRate,
                                chunkIndex: currentIndex,
                                chunkOverlapSecs: currentIndex >= 2 ? self.overlapDurationSecs : 0,
                                mode: mode,
                                context: context
                            )
                            NSLog("[Parakatt] PTT final chunk %d: %d characters", currentIndex, result.text.count)
                        } catch {
                            NSLog("[Parakatt] PTT final chunk failed: %@", error.localizedDescription)
                        }
                    } else {
                        NSLog("[Parakatt] PTT tail too short (%.1fs), skipping",
                              Double(remainingSamples.count) / Double(self.sttSampleRate))
                    }
                }

                // Finish the session.
                do {
                    let result = try bridge.finishSession(
                        sessionId: sessionId,
                        mode: mode,
                        context: context,
                        source: "push_to_talk"
                    )
                    DispatchQueue.main.async {
                        guard self.speechGeneration == generation else { return }
                        self.closeProcessing()
                        self.liveTranscription = result.text
                        self.isProcessing = false
                        self.pttAccumulatedText = nil
                        self.lastTranscription = result.text
                        self.historyRevision &+= 1
                        self.pttSessionId = nil
                        self.errorMessage = nil

                        if !result.text.isEmpty {
                            self.pasteTranscriptionIfEnabled(result.text)
                            NSLog("[Parakatt] PTT session result (%@, %.2fs): %d characters",
                                  mode, result.durationSecs, result.text.count)
                        }
                    }
                } catch {
                    bridge.cancelSession(sessionId: sessionId)
                    DispatchQueue.main.async {
                        guard self.speechGeneration == generation else { return }
                        self.closeProcessing()
                        self.isProcessing = false
                        self.pttAccumulatedText = nil
                        self.pttSessionId = nil
                        self.errorMessage = "Transcription failed: \(error.localizedDescription)"
                        NSLog("[Parakatt] PTT session finish FAILED: %@", error.localizedDescription)
                    }
                }
            }
        } else {
            // Path A: short recording, no session — single-shot processing.
            NSLog("[Parakatt] Recording stopped (short, single-shot)")

            audioInput.lock.lock()
            let samples = Array(audioInput.buffer)
            audioInput.buffer.removeAll()
            audioInput.lock.unlock()

            guard !samples.isEmpty else {
                NSLog("[Parakatt] stopRecording: NO AUDIO IN BUFFER")
                isProcessing = false
                errorMessage = "No audio captured — check microphone permission in System Settings > Privacy & Security"
                return
            }

            let durationSecs = Double(samples.count) / Double(sttSampleRate)
            guard durationSecs >= 0.5 else {
                NSLog("[Parakatt] Recording too short (%.2fs), discarding", durationSecs)
                isProcessing = false
                errorMessage = "Recording too short — hold longer to capture audio"
                return
            }

            processAudio(samples)
        }
    }

    // MARK: - Diagnostics

    /// Record 3 seconds and log audio stats + transcription result.
    func runDiagnostic() {
        NSLog("[Parakatt] === DIAGNOSTIC START ===")

        let devices = AudioCaptureService.listInputDevices()
        for dev in devices {
            NSLog("[Parakatt] Device: %@ (uid: %@, default: %d)", dev.name, dev.uid, dev.isDefault ? 1 : 0)
        }

        NSLog("[Parakatt] Starting test recording (3 seconds)...")
        startRecording()

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self else { return }

            self.audioInput.lock.lock()
            let samples = self.audioInput.buffer
            self.audioInput.lock.unlock()

            let maxAmp = samples.map { abs($0) }.max() ?? 0
            let rms = samples.isEmpty ? 0 : sqrt(samples.map { $0 * $0 }.reduce(0, +) / Float(samples.count))

            NSLog("[Parakatt] DIAGNOSTIC: %d samples (%.1fs), max=%.6f, rms=%.6f",
                  samples.count, Double(samples.count) / 16000.0, maxAmp, rms)

            if maxAmp > 0.001 {
                NSLog("[Parakatt] DIAGNOSTIC: ✅ Audio has signal — stopping and transcribing")
            } else {
                NSLog("[Parakatt] DIAGNOSTIC: ❌ SILENCE — mic not capturing audio")
                NSLog("[Parakatt] DIAGNOSTIC: Check System Settings > Privacy > Microphone")
            }

            self.stopRecording()
            NSLog("[Parakatt] === DIAGNOSTIC END ===")
        }
    }

    /// Test system audio capture for 3 seconds and log results.
    @available(macOS 14.2, *)
    func runSystemAudioDiagnostic() {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        NSLog("[Parakatt] === SYSTEM AUDIO DIAGNOSTIC START (macOS %d.%d.%d) ===",
              osVersion.majorVersion, osVersion.minorVersion, osVersion.patchVersion)

        let testCapture = SystemAudioCaptureService()
        let collectedSamples = Locked(wrappedValue: [Float]())
        let sampleLock = NSLock()

        testCapture.onAudioSamples = { samples in
            sampleLock.lock()
            collectedSamples.wrappedValue.append(contentsOf: samples)
            sampleLock.unlock()
        }

        do {
            try testCapture.startCapture()
            NSLog("[Parakatt] SYSDIAG: Capturing all system audio for 3 seconds...")
        } catch {
            NSLog("[Parakatt] SYSDIAG: ❌ Failed to start capture: %@", error.localizedDescription)
            NSLog("[Parakatt] === SYSTEM AUDIO DIAGNOSTIC END ===")
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            testCapture.stopCapture()

            sampleLock.lock()
            let samples = collectedSamples.wrappedValue
            sampleLock.unlock()

            let maxAmp = samples.map { abs($0) }.max() ?? 0
            let rms = samples.isEmpty ? 0 : sqrt(samples.map { $0 * $0 }.reduce(0, +) / Float(samples.count))

            NSLog("[Parakatt] SYSDIAG: %d samples (%.1fs), max=%.6f, rms=%.6f",
                  samples.count, Double(samples.count) / 16000.0, maxAmp, rms)

            if samples.isEmpty {
                NSLog("[Parakatt] SYSDIAG: ❌ NO SAMPLES — system audio callback never fired")
                NSLog("[Parakatt] SYSDIAG: Check System Settings > Privacy & Security > Screen & System Audio Recording")
            } else if maxAmp > 0.001 {
                NSLog("[Parakatt] SYSDIAG: ✅ System audio has signal")
            } else {
                NSLog("[Parakatt] SYSDIAG: ⚠️ Samples received but SILENT (max=%.6f) — is audio playing from another app?", maxAmp)
            }

            NSLog("[Parakatt] === SYSTEM AUDIO DIAGNOSTIC END ===")
        }
    }

    // MARK: - LLM (delegates to SettingsCoordinator)

    var llmProvider: String {
        get { settings.llmProvider }
        set { settings.llmProvider = newValue }
    }
    @Published private(set) var localOnly = false
    @Published private(set) var appliedLlmProvider = ""
    @Published private(set) var appliedLlmModel = ""
    var llmBaseUrl: String {
        get { settings.llmBaseUrl }
        set { settings.llmBaseUrl = newValue }
    }
    var llmModel: String {
        get { settings.llmModel }
        set { settings.llmModel = newValue }
    }
    var llmApiKey: String {
        get { settings.llmApiKey }
        set { settings.llmApiKey = newValue }
    }

    func loadLlmApiKeyFromKeychain() {
        guard let bridge else { return }
        appliedLlmProvider = ""
        appliedLlmModel = ""
        if let legacy = KeychainService.get("llm-api-key"), KeychainService.get("llm-api-key-openai") == nil {
            if KeychainService.set(legacy, forKey: "llm-api-key-openai") { KeychainService.delete("llm-api-key") }
        }
        settings.credentialAccountResolver = { [weak bridge] provider in bridge?.credentialAccount(provider) ?? "llm-api-key-\(provider)" }
        for credential in bridge.legacyCredentials() {
            let account = credential.account
            do {
                let migrated = try CredentialMigration.migrate(value: credential.apiKey, account: account) {
                    try bridge.acknowledgeCredentialMigration(credential)
                }
                if !migrated { errorMessage = "Could not migrate the API key to Keychain. Existing configuration was retained." }
            } catch { errorMessage = "Could not complete credential migration. Existing configuration was retained." }
        }
        do { localOnly = try bridge.localOnly() }
        catch { errorMessage = error.localizedDescription; return }
        let saved = bridge.getLlmSettings()
        settings.llmProvider = saved.provider
        settings.llmBaseUrl = saved.baseUrl
        settings.llmModel = saved.model
        settings.loadLlmApiKeyFromKeychain()
        if !saved.provider.isEmpty && !saved.model.isEmpty { configureLlm() }
    }

    func chatGptAccount() -> String? { bridge?.getChatGptAccount() }
    func setChatGptAccount(_ id: String?) throws {
        guard bridge?.getChatGptAccount() != id else { return }
        try bridge?.setChatGptAccount(id)
        if appliedLlmProvider == "chatgpt" { appliedLlmProvider = ""; appliedLlmModel = "" }
    }

    func setLocalOnly(_ enabled: Bool) {
        guard let bridge else { return }
        do {
            try bridge.setLocalOnly(enabled)
            localOnly = enabled
            appliedLlmProvider = ""
            appliedLlmModel = ""
            llmProvider = ""
            llmBaseUrl = ""
            llmModel = ""
        } catch { errorMessage = error.localizedDescription }
    }

    func selectLlmProvider(_ provider: String) {
        guard let saved = bridge?.getProviderSettings(provider) else { return }
        do { try bridge?.configureLlm(provider: "", baseUrl: "", model: "", apiKey: nil) }
        catch { errorMessage = error.localizedDescription; return }
        appliedLlmProvider = ""
        appliedLlmModel = ""
        llmProvider = provider
        llmBaseUrl = saved.baseUrl
        llmModel = saved.model
        if provider.isEmpty { configureLlm() }
    }
    func generationSettings() -> GenerationSettings? { bridge?.getGenerationSettings() }
    func saveGenerationSettings(_ settings: GenerationSettings) {
        do { try bridge?.setGenerationSettings(settings); configureLlm() }
        catch { errorMessage = error.localizedDescription }
    }
    func thinkingControls(completion: @escaping @MainActor @Sendable ([String]) -> Void) {
        guard let bridge, llmProvider == "ollama", !llmModel.isEmpty else { completion([]); return }
        let base = llmBaseUrl, model = llmModel
        DispatchQueue.global(qos: .userInitiated).async {
            let controls = (try? bridge.ollamaThinkingControls(baseUrl: base, model: model)) ?? []
            DispatchQueue.main.async { completion(controls) }
        }
    }

    @discardableResult
    func configureLlm() -> Bool {
        guard let bridge else { return false }
        if let message = settings.credentialError { errorMessage = message; return false }
        do {
            let key = llmApiKey.isEmpty ? nil : llmApiKey
            try bridge.configureLlm(
                provider: llmProvider,
                baseUrl: llmBaseUrl,
                model: llmModel,
                apiKey: key
            )
            NSLog("[Parakatt] LLM configured: provider=%@, model=%@", llmProvider, llmModel)
            appliedLlmProvider = llmProvider
            appliedLlmModel = llmModel
            return true
        } catch {
            errorMessage = error.localizedDescription
            NSLog("[Parakatt] LLM config failed: %@", error.localizedDescription)
            return false
        }
    }

    func testLlmPipeline(completion: @escaping @MainActor @Sendable (String) -> Void) {
        guard let bridge else { completion("Engine unavailable"); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let message: String
            do {
                let result = try bridge.testLlmPipeline()
                message = (result.completion.hasPrefix("Passed") ? "OK\n" : "") + "Connection: \(result.connection)\nAuthentication: \(result.authentication)\nModel: \(result.model)\nCompletion: \(result.completion)"
            } catch { message = error.localizedDescription }
            DispatchQueue.main.async { completion(message) }
        }
    }


    func listModes() -> [ModeConfig] {
        bridge?.listModes() ?? []
    }

    func saveMode(_ mode: ModeConfig) {
        do {
            try bridge?.saveMode(mode)
        } catch {
            errorMessage = "Failed to save mode: \(error.localizedDescription)"
        }
    }

    // MARK: - Profiles

    func listProfiles() -> [String] {
        bridge?.listProfiles() ?? []
    }

    func saveProfile(_ name: String) {
        do {
            try bridge?.saveProfile(name)
            NSLog("[Parakatt] Saved profile: %@", name)
        } catch {
            errorMessage = "Failed to save profile: \(error.localizedDescription)"
        }
    }

    func loadProfile(_ name: String) {
        guard !isRecording, !isProcessing, !isMeetingActive else {
            errorMessage = "Stop recording and processing before loading a profile."
            return
        }
        do {
            guard let bridge else { return }
            try bridge.loadProfile(name)
            settings.recoveryAudio = bridge.getRecoveryAudio()
            // Reload settings from the new config
            if let ap = try? bridge.getAutoPaste() { autoPaste = ap }
            if let so = try? bridge.getShowOverlay() { showRecordingOverlay = so }
            if let dm = try? bridge.getDebugMode() { debugMode = dm }
            if let sl = try? bridge.getSpeakerLabelsEnabled() { speakerLabelsEnabled = sl }
            if let enabled = try? bridge.getDiarizationEnabled() { settings.diarizationEnabled = enabled }
            settings.activeMode = bridge.getActiveMode()
            let hotkey = loadHotkeyConfig()
            hotkeyService?.reconfigure(key: hotkey.key, modifiers: hotkey.modifiers, mode: hotkey.mode)
            loadLlmApiKeyFromKeychain()
            reloadSpeechModels()
            NSLog("[Parakatt] Loaded profile: %@", name)
        } catch {
            errorMessage = "Failed to load profile: \(error.localizedDescription)"
        }
    }

    func deleteProfile(_ name: String) {
        do {
            try bridge?.deleteProfile(name)
        } catch {
            errorMessage = "Failed to delete profile: \(error.localizedDescription)"
        }
    }

    func getAppModeDefaults() -> [(String, String)] {
        do {
            return try bridge?.getAppModeDefaults() ?? []
        } catch {
            NSLog("[Parakatt] Failed to get app mode defaults: %@", error.localizedDescription)
            return []
        }
    }

    func setAppModeDefault(bundleId: String, mode: String) {
        do {
            try bridge?.setAppModeDefault(bundleId: bundleId, mode: mode)
        } catch {
            NSLog("[Parakatt] Failed to set app mode default: %@", error.localizedDescription)
        }
    }

    func deleteMode(_ name: String) {
        do {
            guard let bridge else { return }
            try bridge.deleteMode(name)
            settings.activeMode = bridge.getActiveMode()
        } catch {
            errorMessage = "Failed to delete mode: \(error.localizedDescription)"
        }
    }

    func queryStatistics(completion: @escaping @MainActor @Sendable ([(String, String)]) -> Void) {
        guard let bridge else { completion([]); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let result: [(String, String)]
            do { result = try bridge.getStatistics() }
            catch { NSLog("[Parakatt] Failed to get statistics: %@", error.localizedDescription); result = [] }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func fetchLlmModels(completion: @escaping @MainActor @Sendable ([String]) -> Void) {
        guard let bridge, !llmProvider.isEmpty else { completion([]); return }
        let provider = llmProvider
        let baseURL = llmBaseUrl
        let key = llmApiKey.isEmpty ? nil : llmApiKey
        DispatchQueue.global(qos: .userInitiated).async {
            let result: [String]
            do { result = try bridge.listLlmModels(provider: provider, baseUrl: baseURL, apiKey: key) }
            catch { NSLog("[Parakatt] Failed to list models: %@", error.localizedDescription); result = [] }
            DispatchQueue.main.async { completion(result) }
        }
    }

    // MARK: - Dictionary

    func getDictionaryRules() -> [ParakattCore.ReplacementRule] {
        bridge?.getDictionaryRules() ?? []
    }

    func setDictionaryRules(_ rules: [ParakattCore.ReplacementRule]) {
        do {
            try bridge?.setDictionaryRules(rules)
            NSLog("[Parakatt] Dictionary updated: %d rules", rules.count)
        } catch {
            NSLog("[Parakatt] Failed to set dictionary rules: %@", error.localizedDescription)
        }
    }

    func getHotwordSettings() -> ParakattCore.HotwordSettings {
        bridge?.getHotwordSettings() ?? ParakattCore.HotwordSettings(enabled: false, phrases: [], strength: 1.5)
    }

    func setHotwordSettings(_ settings: ParakattCore.HotwordSettings) throws {
        // Push-to-talk can create its final processing session after capture starts.
        guard !isRecording, !isCaptureDraining, !isProcessing, !isMeetingActive else {
            throw NSError(domain: "Parakatt", code: 1, userInfo: [NSLocalizedDescriptionKey: "Finish the current recording before changing hotwords."])
        }
        guard let bridge else {
            throw NSError(domain: "Parakatt", code: 1, userInfo: [NSLocalizedDescriptionKey: "The engine is unavailable."])
        }
        try bridge.setHotwordSettings(settings)
    }

    // MARK: - Input device

    func setInputDevice(uid: String?) {
        audioCaptureService?.setInputDevice(uid: uid)
        NSLog("[Parakatt] Input device set to: %@", uid ?? "system default")
    }

    // MARK: - Hotkey configuration

    /// Load hotkey config from the Rust engine. Returns parsed key/modifiers/mode.
    func loadHotkeyConfig() -> (key: Key, modifiers: NSEvent.ModifierFlags, mode: String) {
        guard let bridge else {
            return (.space, [.option], "hold")
        }
        guard let config = try? bridge.getHotkeyConfig() else {
            return (.space, [.option], "hold")
        }
        let key = HotkeyService.keyFromString(config.key) ?? .space
        let modifiers = HotkeyService.modifiersFromStrings(config.modifiers)
        let mode = config.mode
        return (key, modifiers.isEmpty ? [.option] : modifiers, mode)
    }

    /// Save hotkey config and reconfigure the service.
    func setHotkey(key: Key, modifiers: NSEvent.ModifierFlags, mode: String) {
        let keyStr = HotkeyService.stringFromKey(key)
        let modStrs = HotkeyService.stringsFromModifiers(modifiers)
        let config = HotkeyConfig(key: keyStr, modifiers: modStrs, mode: mode)

        do {
            guard let bridge else { return }
            try bridge.setHotkeyConfig(config)
        } catch {
            errorMessage = "Could not change the keyboard shortcut: \(error.localizedDescription)"
            return
        }

        hotkeyService?.reconfigure(key: key, modifiers: modifiers, mode: mode)
        NSLog("[Parakatt] Hotkey updated: %@ + %@ (%@)", modStrs.joined(separator: "+"), keyStr, mode)
    }

    // MARK: - Behavior settings

    func setAutoPaste(_ enabled: Bool) {
        do {
            guard let bridge else { return }
            try bridge.setAutoPaste(enabled)
            autoPaste = enabled
        } catch {
            errorMessage = "Could not change auto-paste: \(error.localizedDescription)"
        }
    }

    func setDebugMode(_ enabled: Bool) {
        do {
            guard let bridge else { return }
            try bridge.setDebugMode(enabled)
            debugMode = enabled
        } catch {
            errorMessage = "Could not change diagnostic logging: \(error.localizedDescription)"
        }
    }

    func setSpeakerLabelsEnabled(_ enabled: Bool) {
        do {
            guard let bridge else { return }
            try bridge.setSpeakerLabelsEnabled(enabled)
            speakerLabelsEnabled = enabled
            if !enabled { settings.diarizationEnabled = false }
        } catch {
            errorMessage = "Could not change speaker labels: \(error.localizedDescription)"
        }
    }

    func setDiarizationEnabled(_ enabled: Bool) {
        do {
            guard let bridge else { return }
            try bridge.setDiarizationEnabled(enabled)
            settings.diarizationEnabled = enabled
            speakerLabelsEnabled = try bridge.getSpeakerLabelsEnabled()
        } catch {
            errorMessage = "Could not change local speaker separation: \(error.localizedDescription)"
        }
    }

    func setShowOverlay(_ enabled: Bool) {
        do {
            guard let bridge else { return }
            try bridge.setShowOverlay(enabled)
            showRecordingOverlay = enabled
        } catch {
            errorMessage = "Could not change recording overlay: \(error.localizedDescription)"
        }
    }

    // MARK: - Audio source preference

    /// Persist the preferred audio source bundle ID.
    func setPreferredAudioSource(bundleId: String?) {
        do {
            try bridge?.setPreferredAudioSource(bundleId)
        } catch {
            NSLog("[Parakatt] Failed to save audio source preference: %@", error.localizedDescription)
        }
    }

    // MARK: - Meeting transcription

    /// Start a meeting transcription session.
    @available(macOS 14.2, *)
    func startMeeting() {
        guard !isMeetingActive else { return }
        guard engineReady, let bridge else {
            errorMessage = "Engine not ready — download and load a model in Settings first"
            return
        }

        let session = MeetingSessionService(bridge: bridge)

        session.onProcessedText = { [weak self] text in self?.meetingTranscription = text }
        session.onChunkTranscribed = { [weak self] newText, accumulated, segments in
            guard let self else { return }
            self.meetingLatestChunk = newText
            self.meetingTranscription = accumulated
            if !segments.isEmpty {
                // Segments carry absolute-to-session timestamps already.
                // Track where the latest chunk starts so the live view can
                // highlight the new arrivals.
                let chunkStart = segments.first?.startSecs
                self.meetingSegments.append(contentsOf: segments)
                self.meetingLatestChunkStartSecs = chunkStart
            }
        }

        session.onChunkHealth = { [weak self] micDbfs, sysDbfs in
            self?.updateMeetingAudioStatus(micDbfs: micDbfs, sysDbfs: sysDbfs)
        }

        session.onSystemAudioHealth = { [weak self] health in
            self?.applySystemAudioHealth(health)
        }

        session.onMicLevel = { [weak self] peak in
            guard let self else { return }
            // Exponential moving average to smooth the bars without losing
            // responsiveness. Fast attack, slower release.
            let prev = self.meetingMicLevel
            let target = max(0, min(1, peak))
            let alpha: Float = target > prev ? 0.6 : 0.2
            self.meetingMicLevel = prev * (1 - alpha) + target * alpha
        }

        session.onSessionFinished = { [weak self] result in
            self?.isMeetingActive = false
            self?.meetingElapsedTimer?.invalidate()
            self?.meetingElapsedTimer = nil
            self?.meetingTranscription = result.text
            if let self { self.historyRevision &+= 1 }
            self?.meetingLatestChunk = nil
            self?.meetingLatestChunkStartSecs = nil
            self?.meetingAudioStatus = .unknown
            self?.meetingMicLevel = 0
            self?.isMeetingPaused = false
            self?.systemSilentSince = nil
            self?.sendTranscriptionNotification(preview: result.text, source: "meeting")
            NSLog("[Parakatt] Meeting finished: %.0fs, %d chars", result.durationSecs, result.text.count)
        }

        session.onError = { [weak self] message in
            self?.meetingAudioStatus = .error(message)
            self?.errorMessage = message
        }
        session.onSessionFailed = { [weak self] message in
            self?.isMeetingActive = false
            self?.meetingElapsedTimer?.invalidate()
            self?.meetingElapsedTimer = nil
            self?.meetingAudioStatus = .error(message)
            self?.errorMessage = message
        }

        meetingSession = session
        isMeetingActive = true
        isMeetingPaused = false
        meetingTranscription = nil
        meetingLatestChunk = nil
        meetingLatestChunkStartSecs = nil
        meetingSegments = []
        meetingElapsedTime = 0

        // Start elapsed time updates.
        meetingElapsedTimer = MainActorTimer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] in
            guard let self else { return }
            self.meetingElapsedTime = self.meetingSession?.elapsedTime ?? 0
        }

        do {
            let context = contextService?.currentContext()
            try session.start(
                processID: selectedAudioSourcePID,
                mode: activeMode,
                context: context,
                speakerLabelsEnabled: speakerLabelsEnabled
            )
            if let name = selectedAudioSourceName {
                NSLog("[Parakatt] Meeting capturing audio from: %@", name)
            }
        } catch {
            isMeetingActive = false
            meetingElapsedTimer?.invalidate()
            meetingElapsedTimer = nil

            if let audioErr = error as? SystemAudioCaptureError, case .permissionDenied = audioErr {
                meetingAudioStatus = .permissionDenied
                promptForSystemAudioPermission()
            } else {
                meetingAudioStatus = .error(error.localizedDescription)
                errorMessage = "Failed to start meeting: \(error.localizedDescription)"
            }
        }
    }

    /// Stop the meeting and finalize the transcription.
    @available(macOS 14.2, *)
    func stopMeeting() {
        guard isMeetingActive else { return }
        let context = contextService?.currentContext()
        meetingSession?.stop(mode: activeMode, context: context)
    }

    /// Cancel the meeting without saving.
    @available(macOS 14.2, *)
    func cancelMeeting() {
        guard isMeetingActive else { return }
        meetingSession?.cancel()
        isMeetingActive = false
        isMeetingPaused = false
        meetingElapsedTimer?.invalidate()
        meetingElapsedTimer = nil
        meetingTranscription = nil
        meetingLatestChunk = nil
        meetingLatestChunkStartSecs = nil
        meetingSegments = []
        meetingAudioStatus = .unknown
        meetingMicLevel = 0
        systemSilentSince = nil
    }

    /// Pause audio capture without ending the Rust session. The user keeps
    /// looking at what they've captured so far; resume to continue.
    @available(macOS 14.2, *)
    func pauseMeeting() {
        guard isMeetingActive, !isMeetingPaused else { return }
        meetingSession?.pause()
        isMeetingPaused = true
    }

    @available(macOS 14.2, *)
    func resumeMeeting() {
        guard isMeetingActive, isMeetingPaused else { return }
        do {
            try meetingSession?.resume()
            isMeetingPaused = false
        } catch {
            errorMessage = "Failed to resume meeting: \(error.localizedDescription)"
        }
    }

    /// Apply a per-chunk RMS sample to the meeting audio-status state machine.
    /// Runs on the main thread (callback is already marshalled there).
    private func updateMeetingAudioStatus(micDbfs: Double?, sysDbfs: Double?) {
        let micSilent = (micDbfs ?? -.infinity) < meetingSilenceDbfsThreshold
        let sysSilent = (sysDbfs ?? -.infinity) < meetingSilenceDbfsThreshold

        // If the existing status is a terminal "permissionDenied" / "error",
        // leave it — subsequent chunk health can't contradict those.
        if case .permissionDenied = meetingAudioStatus { return }
        if case .error = meetingAudioStatus { return }

        if micSilent && sysSilent {
            meetingAudioStatus = .bothSilent
            systemSilentSince = systemSilentSince ?? Date()
        } else if sysSilent {
            let since = systemSilentSince ?? Date()
            systemSilentSince = since
            meetingAudioStatus = .systemSilent(since: since)
            if Date().timeIntervalSince(since) >= meetingSilenceWarnAfterSecs {
                if errorMessage == nil {
                    errorMessage = "No audio from other apps detected. If this is a meeting, confirm the other app is playing to the selected output device."
                }
            }
        } else {
            meetingAudioStatus = .healthy
            systemSilentSince = nil
        }
    }

    /// Apply a tap-level SystemAudioHealth sample. Note: the per-chunk RMS
    /// path (updateMeetingAudioStatus) is the source of truth for "is the
    /// transcript going to be mic-only?". This only escalates to .systemEmpty
    /// when the tap itself reports persistent empty buffers — that's a
    /// distinct failure mode (wrong output device, not just quiet audio).
    private func applySystemAudioHealth(_ health: SystemAudioHealth) {
        if case .permissionDenied = meetingAudioStatus { return }
        if case .error = meetingAudioStatus { return }

        switch health {
        case .empty(let forSeconds) where forSeconds >= meetingSilenceWarnAfterSecs:
            meetingAudioStatus = .systemEmpty
            if errorMessage == nil {
                errorMessage = "System audio is not arriving. Check Parakatt's System Audio Recording permission, the selected meeting app, and its audio output device."
            }
        case .empty(let forSeconds) where forSeconds >= 2.0:
            // Intermediate state: tap isn't delivering yet but it's early
            // days. Let the user know we're mic-only for now without
            // escalating all the way to a hard error.
            let since = systemSilentSince ?? Date()
            systemSilentSince = since
            if case .systemEmpty = meetingAudioStatus { return }
            if case .bothSilent = meetingAudioStatus { return }
            meetingAudioStatus = .systemSilent(since: since)
        case .silent(let forSeconds) where forSeconds >= 2.0:
            let since = systemSilentSince ?? Date()
            systemSilentSince = since
            if case .systemEmpty = meetingAudioStatus { return }
            if case .bothSilent = meetingAudioStatus { return }
            meetingAudioStatus = .systemSilent(since: since)
        case .ok:
            systemSilentSince = nil
            meetingAudioStatus = .healthy
        default:
            break
        }
    }

    func setRecoveryAudio(_ enabled: Bool) {
        do { try bridge?.setRecoveryAudio(enabled); settings.recoveryAudio = enabled }
        catch { errorMessage = "Could not change audio recovery: \(error.localizedDescription)" }
    }

    func queryRecovery(completion: @escaping @MainActor @Sendable ([RecordingDraft]) -> Void) {
        guard let bridge else { completion([]); return }
        DispatchQueue.global(qos: .utility).async {
            let drafts = (try? bridge.recordingDrafts()) ?? []
            DispatchQueue.main.async { completion(drafts) }
        }
    }

    func cancelRecordingRecovery(id: String) { bridge?.cancelSession(sessionId: id) }
    func cancelHistoryProcessing(id: String) { bridge?.cancelHistoryProcessing(id: id) }

    /// Keep file access, parsing and database operations off the main actor.
    func withHistoryBridge<T: Sendable>(_ work: @escaping @Sendable (CoreBridge) throws -> T) async throws -> T {
        guard let bridge else { throw TranscriptImportFailure.unavailable }
        return try await Task.detached(priority: .userInitiated) { try work(bridge) }.value
    }

    func changeHistory(_ work: @escaping @Sendable (CoreBridge) throws -> Void, completion: @escaping @MainActor @Sendable (String?) -> Void) {
        guard let bridge else { completion("The engine is unavailable."); return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let error: String?
            do { try work(bridge); error = nil } catch let failure { error = failure.localizedDescription }
            DispatchQueue.main.async { [weak self] in
                self?.historyRevision &+= 1
                completion(error)
            }
        }
    }

    func queryHistoryPage(search: String?, source: String?, offset: UInt32, completion: @escaping @MainActor @Sendable (Result<[StoredTranscription], Error>) -> Void) {
        guard let bridge else { completion(.failure(NSError(domain: "Parakatt", code: 1, userInfo: [NSLocalizedDescriptionKey: "The engine is unavailable."]))); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try bridge.listTranscriptions(query: TranscriptionQuery(searchText: search, sourceFilter: source, limit: 101, offset: offset)) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func queryHistory(search: String?, source: String?, completion: @escaping @MainActor @Sendable ([StoredTranscription]) -> Void) {
        guard let bridge else { completion([]); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let query = TranscriptionQuery(searchText: search, sourceFilter: source, limit: 500, offset: 0)
            let rows = (try? bridge.listTranscriptions(query: query)) ?? []
            DispatchQueue.main.async { completion(rows) }
        }
    }

    func queryDetail(id: String, completion: @escaping @MainActor @Sendable (Result<HistoryDetailData, Error>) -> Void) {
        guard let bridge else { completion(.failure(NSError(domain: "Parakatt", code: 1, userInfo: [NSLocalizedDescriptionKey: "The engine is unavailable."]))); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                let rows = try bridge.getTranscriptionSegments(id: id)
                let processing = try bridge.getTranscriptionProcessing(id: id)
                let sections = try bridge.historySections(id: id)
                let item = try bridge.getTranscription(id: id)
                let imported = item.isProviderTranscript ? try bridge.importedPassages(id: id) : nil
                return HistoryDetailData(segments: rows, processing: processing, sections: sections, item: item,
                                         speakerLabels: try bridge.getTranscriptSpeakerLabels(id: id), imported: imported)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func systemHealth() async -> SystemHealth {
        let directory = appSupportDirectory()
        let registered = Bundle.main.bundleIdentifier.map {
            NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0)
        } ?? []
        return await Task.detached(priority: .utility) { [bridge] in
            SystemHealth.inspect(bridge: bridge, dataDirectory: directory, registered: registered)
        }.value
    }

    func queryModels(completion: @escaping @MainActor @Sendable ([ParakattCore.ModelInfo]) -> Void) {
        guard let bridge else { completion([]); return }
        let generation = UUID()
        modelQueryGeneration = generation
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let rows = bridge.listModels()
            DispatchQueue.main.async { [self] in
                guard self?.modelQueryGeneration == generation else { return }
                completion(rows)
            }
        }
    }

    func previewEnabled() -> Bool { bridge?.streamingPreviewEnabled() ?? true }
    func setPreviewEnabled(_ enabled: Bool) {
        do {
            try bridge?.setStreamingPreviewEnabled(enabled)
            if !enabled {
                audioInput.preview?.cancel()
                audioInput.previewActive = false
                stopStreamingUpdates()
                livePreviewCommitted = ""
                livePreviewTentative = ""
            } else if isRecording {
                previewFailedForRecording = false
                if let preview = audioInput.preview, preview.isStreamingAvailable {
                    try preview.start()
                    audioInput.previewActive = true
                } else { startStreamingUpdates() }
            } else { reloadSpeechModels() }
        } catch { errorMessage = error.localizedDescription }
    }

    func querySpeechStatus(completion: @escaping @MainActor @Sendable (SpeechRuntimeStatus) -> Void) {
        guard let bridge else { return }
        DispatchQueue.global(qos: .utility).async {
            let status = bridge.speechRuntimeStatus()
            DispatchQueue.main.async { completion(status) }
        }
    }

    func speechSettings() -> SpeechSettings? { bridge?.getSpeechSettings() }
    func saveSpeechSettings(_ settings: SpeechSettings) {
        do { try bridge?.setSpeechSettings(settings); reloadSpeechModels() }
        catch { errorMessage = error.localizedDescription }
    }

    // MARK: - Transcription history




    func updateTranscriptionTitle(id: String, title: String) {
        try? bridge?.updateTranscriptionTitle(id: id, title: title)
        historyRevision &+= 1
    }

    func deleteTranscription(id: String) {
        if mediaImports?.attachment(id) != nil { mediaImports?.discard(id); return }
        do {
            try bridge?.deleteTranscription(id: id)
            historyRevision &+= 1
            NSLog("[Parakatt] Deleted transcription: %@", id)
        } catch {
            NSLog("[Parakatt] Failed to delete transcription %@: %@", id, error.localizedDescription)
        }
    }

    func deleteTranscriptions(ids: [String]) -> Int {
        let imported = ids.filter { mediaImports?.attachment($0) != nil }
        for id in imported { mediaImports?.discard(id) }
        let ids = ids.filter { !imported.contains($0) }
        do {
            let count = try bridge?.deleteTranscriptions(ids: ids) ?? 0
            historyRevision &+= 1
            NSLog("[Parakatt] Bulk deleted %d transcriptions", count)
            return Int(count) + imported.count
        } catch {
            NSLog("[Parakatt] Failed to bulk delete: %@", error.localizedDescription)
            return 0
        }
    }


    // MARK: - Model management

    func loadModel(_ modelId: String) {
        if modelId.hasPrefix("nemotron-"), var settings = speechSettings() {
            settings.previewModel = modelId
            saveSpeechSettings(settings)
            return
        }
        isModelLoaded = false
        finalModelGate.update(.loading)
        let bridge = self.bridge
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let signpostID = OSSignpostID(log: signpostLog)
            os_signpost(.begin, log: signpostLog, name: "LoadModel", signpostID: signpostID, "%{public}s", modelId)
            defer { os_signpost(.end, log: signpostLog, name: "LoadModel", signpostID: signpostID) }

            guard let self else { return }
            do {
                try bridge?.loadModel(modelId)
                DispatchQueue.main.async {
                    self.isModelLoaded = true
                    self.finalModelGate.update(.ready)
                    self.activeModelId = modelId
                    self.errorMessage = nil
                    NSLog("[Parakatt] Loaded model: \(modelId)")
                }
            } catch {
                DispatchQueue.main.async {
                    self.finalModelGate.update(.failed(error.localizedDescription))
                    self.errorMessage = "Failed to load model: \(error.localizedDescription)"
                    NSLog("[Parakatt] Model load failed: \(error)")
                }
            }
        }
    }

    // MARK: - Model downloading

    private var downloadPollTimer: Timer?


    func startModelDownload(_ modelId: String) {
        do {
            try bridge?.startDownload(modelId)
            isDownloading = true
            startDownloadPolling()
            NSLog("[Parakatt] Started download: %@", modelId)
        } catch {
            errorMessage = "Failed to start download: \(error.localizedDescription)"
            NSLog("[Parakatt] Download start failed: %@", error.localizedDescription)
        }
    }

    func cancelModelDownload() {
        bridge?.cancelDownload()
        NSLog("[Parakatt] Download cancelled")
    }

    func deleteModel(_ modelId: String) {
        guard let bridge else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                try bridge.deleteModel(modelId)
                let models = bridge.listModels()
                DispatchQueue.main.async { [self] in
                    guard let self else { return }
                    if self.activeModelId == modelId { self.isModelLoaded = false; self.activeModelId = nil }
                    self.needsModelDownload = !models.contains { $0.providerType == "parakeet" && $0.downloaded }
                    self.modelInventoryRevision &+= 1
                }
            } catch { DispatchQueue.main.async { [self] in self?.errorMessage = error.localizedDescription } }
        }
    }

    private func startDownloadPolling() {
        downloadPollTimer?.invalidate()
        downloadPollTimer = MainActorTimer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] in
            self?.pollDownloadProgress()
        }
    }

    private func stopDownloadPolling() {
        downloadPollTimer?.invalidate()
        downloadPollTimer = nil
    }

    private func pollDownloadProgress() {
        guard let bridge else { return }

        guard let progress = try? bridge.getDownloadProgress() else { return }
        downloadProgress = progress

        switch progress.state {
        case .completed:
            stopDownloadPolling()
            isDownloading = false
            modelInventoryRevision &+= 1
            NSLog("[Parakatt] Download completed: %@", progress.modelId)
            if progress.modelId == "parakeet-tdt-0.6b-v3" {
                needsModelDownload = false
                loadModel(progress.modelId)
            } else if bridge.getSpeechSettings().previewModel == progress.modelId {
                // An explicit saved selection can load after its verified installation.
                reloadSpeechModels()
            }

        case .failed(let message):
            stopDownloadPolling()
            isDownloading = false
            errorMessage = "Download failed: \(message)"
            NSLog("[Parakatt] Download failed: %@", message)

        case .cancelled:
            stopDownloadPolling()
            isDownloading = false
            NSLog("[Parakatt] Download cancelled")

        case .idle:
            stopDownloadPolling()
            isDownloading = false

        case .downloading:
            break // keep polling
        }
    }

    private func watchProcessing(sessionID: String) {
        processingPollTimer?.invalidate()
        processingEvents = TranscriptEventStore(sessionID: sessionID)
        processingPollTimer = MainActorTimer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] in
            guard let self, let bridge else { return }
            let events = bridge.pollTranscriptionEvents(sessionId: sessionID)
            if self.processingEvents?.apply(events) == true {
                self.pttAccumulatedText = self.processingEvents?.text
                self.liveTranscription = self.processingEvents?.text
            }
        }
    }
    private func closeProcessing() {
        processingPollTimer?.invalidate()
        processingPollTimer = nil
        processingEvents?.close()
    }

    // MARK: - Processing

    /// Overlap between consecutive chunks to avoid cutting words at boundaries.
    private let overlapDurationSecs: Double = 2.0
    private let sttSampleRate: UInt32 = 16_000

    /// Single-shot transcription for short recordings (used when no incremental session was opened).
    private func processAudio(_ samples: [Float]) {
        isProcessing = true
        let generation = speechGeneration
        let job = SessionCancellation()
        let journal = audioInput.journal
        shortProcessing = job
        let selection = recordingContext

        let maxAmp = samples.map { abs($0) }.max() ?? 0
        NSLog("[Parakatt] Processing %d samples (%.1fs), maxAmp=%.4f, mode=%@, llm=%@",
              samples.count, Double(samples.count) / 16000.0, maxAmp, activeMode, llmProvider.isEmpty ? "none" : llmProvider)

        let bridge = self.bridge
        transcriptionQueue.async { [weak self] in
            let signpostID = OSSignpostID(log: signpostLog)
            os_signpost(.begin, log: signpostLog, name: "Transcribe", signpostID: signpostID, "samples: %d", samples.count)
            defer { os_signpost(.end, log: signpostLog, name: "Transcribe", signpostID: signpostID) }

            guard let self, let bridge else {
                DispatchQueue.main.async { [self] in self?.isProcessing = false }
                return
            }

            let context = selection.application
            let effectiveMode = selection.mode

            do {
                journal?.finish()
                let sessionID = generation.uuidString
                guard try job.start({ try bridge.startSession(sessionId: sessionID, source: "push_to_talk", mode: effectiveMode) }, onCancel: { bridge.cancelSession(sessionId: sessionID) }) else { return }
                defer { job.finish(); bridge.cancelSession(sessionId: sessionID) }
                let recognized = try bridge.processChunk(sessionId: sessionID, audioSamples: samples,
                    sampleRate: 16000, chunkIndex: 0, mode: effectiveMode, context: context)
                DispatchQueue.main.async {
                    guard self.speechGeneration == generation else { return }
                    self.liveTranscription = recognized.text
                    self.lastTranscription = recognized.text
                }
                let result = try bridge.finishSession(sessionId: sessionID, mode: effectiveMode,
                    context: context, source: "push_to_talk")

                DispatchQueue.main.async {
                    guard self.speechGeneration == generation else { return }
                    self.closeProcessing()
                    self.liveTranscription = result.text
                    self.isProcessing = false
                    self.lastTranscription = result.text
                    self.historyRevision &+= 1
                    self.errorMessage = nil

                    if !result.text.isEmpty {
                        self.pasteTranscriptionIfEnabled(result.text)
                        self.sendTranscriptionNotification(preview: result.text, source: "push_to_talk")
                        NSLog("[Parakatt] Result (%@, %.2fs): %d characters", self.activeMode, result.durationSecs, result.text.count)
                    } else {
                        NSLog("[Parakatt] Empty transcription (mode=%@, maxAmp=%.4f)", self.activeMode, maxAmp)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.speechGeneration == generation else { return }
                    self.closeProcessing()
                    self.isProcessing = false
                    self.errorMessage = "Transcription failed: \(error.localizedDescription)"
                    NSLog("[Parakatt] Transcription FAILED: %@", error.localizedDescription)
                }
            }
        }
    }

    private func pasteTranscriptionIfEnabled(_ text: String) {
        guard autoPaste else { return }
        let insertion = textInsertionService?.insertText(text) ?? .unavailable
        errorMessage = insertion.recoveryMessage
    }

    // MARK: - Incremental push-to-talk processing

    /// Transition from throwaway streaming preview to incremental session-based
    /// processing. Called after `firstChunkDelaySecs` of recording.
    private func startIncrementalSession() {
        guard isRecording, let bridge else { return }
        guard isModelLoaded else {
            let generation = speechGeneration
            finalModelGate.whenReady { [weak self] error in
                guard let self, self.speechGeneration == generation, self.isRecording else { return }
                if let error { self.errorMessage = error; return }
                self.startIncrementalSession()
            }
            return
        }

        let sessionId = speechGeneration.uuidString

        do {
            try bridge.startSession(sessionId: sessionId, source: "push_to_talk", mode: recordingContext.mode)
            watchProcessing(sessionID: sessionId)
        } catch {
            NSLog("[Parakatt] Failed to start PTT session: %@ — will use single-shot on stop",
                  error.localizedDescription)
            return  // pttSessionId stays nil → falls through to single-shot
        }

        pttSessionId = sessionId

        // Keep streaming preview running — it will compose accumulated chunk text
        // with a live preview of the unprocessed buffer tail, keeping the overlay
        // updated between chunk dispatches.

        // Dispatch the first chunk immediately (~5s of audio).
        dispatchPttChunk()

        // Set up repeating timer that wakes every pttDispatchTickSecs
        // and decides whether the audio buffer is in a state where it
        // should be flushed as a commit chunk. Policy lives in
        // dispatchPttChunk: dispatch when (a) buffer ≥ pttMinChunkSecs
        // AND (the speaker has been silent ≥ pttPauseSilenceCallbacks
        // OR buffer ≥ pttMaxChunkSecs).
        pttChunkTimer = MainActorTimer.scheduledTimer(
            withTimeInterval: pttDispatchTickSecs,
            repeats: true
        ) { [weak self] in
            self?.dispatchPttChunk()
        }

        NSLog("[Parakatt] Incremental session started (id: %@)", sessionId)
    }

    /// VAD-aware chunk dispatch policy.
    ///
    /// On every timer tick (every `pttDispatchTickSecs`), evaluate
    /// whether the audio buffer is in a state where we should flush
    /// it to the commit pipeline:
    ///
    ///   * If the buffer holds less than `pttMinChunkSecs` of audio,
    ///     do nothing — the model wastes work on too-short clips.
    ///   * Otherwise, dispatch when EITHER
    ///       - the speaker has been silent for at least
    ///         `pttPauseSilenceCallbacks` consecutive audio
    ///         callbacks (~500 ms), giving us a natural sentence
    ///         boundary, OR
    ///       - the buffer has reached `pttMaxChunkSecs`, the hard
    ///         upper bound that prevents the user being stuck on a
    ///         non-stop monologue.
    ///
    /// Chunks become variable-length and naturally aligned to
    /// pauses, which is dramatically more responsive than the old
    /// fixed 30 s × 28 s timer.
    private func dispatchPttChunk() {
        guard let sessionId = pttSessionId, isRecording, isModelLoaded else { return }

        let minSamples = Int(pttMinChunkSecs * Double(sttSampleRate))
        let maxSamples = Int(pttMaxChunkSecs * Double(sttSampleRate))
        let overlapSamples = Int(overlapDurationSecs * Double(sttSampleRate))

        audioInput.lock.lock()
        let bufferLen = audioInput.buffer.count
        let incomingOverlap = pttChunkIndex >= 2 ? overlapSamples : 0
        guard bufferLen >= minSamples + incomingOverlap else {
            audioInput.lock.unlock()
            return
        }
        let speakerPaused = audioInput.silentCallbacks >= pttPauseSilenceCallbacks
        let bufferAtCap = bufferLen >= maxSamples
        guard speakerPaused || bufferAtCap else {
            audioInput.lock.unlock()
            return
        }

        guard speechWork.reserve() else { audioInput.lock.unlock(); return }
        // Take up to maxSamples worth — variable-length chunks.
        let take = min(bufferLen, maxSamples)
        let chunkSamples = Array(audioInput.buffer.prefix(take))
        // First chunk has no prior chunk to overlap with — consume everything
        // to prevent the tail from re-processing the same audio.
        let consumed = pttChunkIndex == 0
            ? chunkSamples.count
            : max(0, chunkSamples.count - overlapSamples)
        if consumed > 0 {
            audioInput.buffer.removeFirst(consumed)
        }
        audioInput.lock.unlock()

        // The audio buffer just shrank — the buffered preview's
        // LA-2 is now operating on a shorter hypothesis than its
        // committed prefix, which would freeze the preview ("stuck
        // after ~2 sentences" bug). Reset the LA-2 state and the
        // gate watermark so the preview starts fresh on the new
        // (shorter) tail. The committed text we want the user to
        // see across chunk boundaries is `pttAccumulatedText`,
        // which is updated when the chunk processing returns.
        lastStreamingSampleCount = 0
        if let bpId = bufferedPreviewSessionId {
            try? bridge?.bufferedPreviewReset(sessionId: bpId)
        }

        let currentIndex = pttChunkIndex
        pttChunkIndex += 1
        let context = recordingContext.application
        let mode = recordingContext.mode

        let capacity = speechWork
        let bridge = self.bridge
        transcriptionQueue.async { [weak self] in
            defer { capacity.release() }
            guard let self, let bridge else { return }

            self.pttChunkLock.lock()
            defer { self.pttChunkLock.unlock() }

            do {
                let result = try bridge.processChunk(
                    sessionId: sessionId,
                    audioSamples: chunkSamples,
                    sampleRate: self.sttSampleRate,
                    chunkIndex: currentIndex,
                    chunkOverlapSecs: currentIndex >= 2 ? self.overlapDurationSecs : 0,
                    mode: mode,
                    context: context
                )
                // Pull the running accumulated text on demand instead of
                // having Rust clone it on every chunk.
                let acc = (try? bridge.getSessionText(sessionId: sessionId)) ?? ""
                if let llmErr = result.llmError {
                    NSLog("[Parakatt] PTT chunk %d LLM degraded (raw text used): %@", currentIndex, llmErr)
                }
                DispatchQueue.main.async {
                    if self.pttSessionId == sessionId && (self.isRecording || self.isProcessing) {
                        let newAccumulated = acc.isEmpty ? nil : acc
                        self.pttAccumulatedText = newAccumulated
                        // Immediately update live display to prevent flash/disappearance
                        // The streaming preview will append the tail on its next cycle
                        if let text = newAccumulated {
                            self.liveTranscription = text
                        }
                    }
                }
                NSLog("[Parakatt] PTT chunk %d: %d characters", currentIndex, result.text.count)
            } catch {
                NSLog("[Parakatt] PTT chunk %d failed: %@", currentIndex, error.localizedDescription)
            }
        }
    }

    // MARK: - Streaming (throwaway preview for initial seconds)

    private var streamingTimer: Timer?
    /// Interval between live transcription updates while recording.
    private let streamingInterval: TimeInterval = 2.0
    /// Minimum samples needed before first live transcription (1s at 16kHz).
    private let minSamplesForStreaming = 16000

    private func startStreamingUpdates() {
        streamingTimer?.invalidate()
        lastStreamingSampleCount = 0
        streamingTimer = MainActorTimer.scheduledTimer(withTimeInterval: streamingInterval, repeats: true) { [weak self] in
            self?.updateLiveTranscription()
        }
    }

    private func stopStreamingUpdates() {
        streamingTimer?.invalidate()
        streamingTimer = nil
        lastStreamingSampleCount = 0
    }

    private var isStreamTranscribing = false
    /// Sample count of the last buffer we ran the streaming preview on.
    /// Used to skip re-transcribing essentially the same audio when the
    /// user goes silent for a few seconds — re-running Parakeet on a
    /// frozen buffer produces slightly different decodings each pass
    /// (the model isn't bit-deterministic on edge inputs), which made
    /// the live preview flicker between alternates.
    private var lastStreamingSampleCount: Int = 0
    /// Minimum new audio (in samples) required since the last preview
    /// pass before we'll re-transcribe. 0.5 s at 16 kHz — anything
    /// less is almost certainly just silence accumulating.
    private let minNewSamplesForRestream = 8000
    /// Buffered preview LocalAgreement-2 session id, set when the
    /// fallback path takes over (no Nemotron loaded). Cleared on
    /// stopRecording.
    private var bufferedPreviewSessionId: String?

    func updateLiveTranscription() {
        guard isRecording, isModelLoaded, let bridge, !isStreamTranscribing,
              !speechWork.hasPendingWork else { return }

        // If the cache-aware streaming preview is doing its thing
        // we don't need to also run the buffered preview — they
        // both publish to livePreviewCommitted/Tentative and one
        // will dominate. Skip to save CPU.
        if audioInput.previewActive || previewFailedForRecording || bridge.streamingPreviewEnabled() == false { return }

        // Snapshot the current buffer (unprocessed tail during incremental mode)
        audioInput.lock.lock()
        let snapshot = Array(audioInput.buffer)
        audioInput.lock.unlock()

        guard snapshot.count >= minSamplesForStreaming else { return }

        // Skip ticks where the buffer hasn't grown by enough audio to
        // matter. Without this, every 2 s of silence after speech
        // would re-decode the exact same waveform and surface a
        // flickering "alternate" decoding to the user.
        //
        // Special case: if the buffer SHRANK since the last pass
        // (a chunk fired and consumed audio) we always run the
        // preview — there's a fresh tail to look at. The chunk
        // dispatch path resets `lastStreamingSampleCount` to 0
        // when it consumes audio so we hit this branch by length
        // comparison even if the new buffer is small.
        if snapshot.count < lastStreamingSampleCount {
            // Buffer shrank — fresh window, allow this pass.
            lastStreamingSampleCount = snapshot.count
        } else {
            let newSamples = snapshot.count - lastStreamingSampleCount
            if lastStreamingSampleCount > 0 && newSamples < minNewSamplesForRestream {
                return
            }
            lastStreamingSampleCount = snapshot.count
        }

        // Limit snapshot to last 30 seconds to avoid OOM on very long recordings
        let maxSamples = 30 * 16000
        let trimmed = snapshot.count > maxSamples
            ? Array(snapshot.suffix(maxSamples))
            : snapshot

        // Lazily start a buffered preview LA-2 session for this
        // recording so the LA-2 commit policy persists across
        // every preview tick.
        if bufferedPreviewSessionId == nil {
            let id = UUID().uuidString
            do {
                try bridge.bufferedPreviewStart(sessionId: id)
                bufferedPreviewSessionId = id
            } catch {
                NSLog("[Parakatt] Buffered preview start failed: %@", error.localizedDescription)
            }
        }
        guard let bpSessionId = bufferedPreviewSessionId else { return }

        isStreamTranscribing = true
        let generation = speechGeneration

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            defer {
                DispatchQueue.main.async { self.isStreamTranscribing = false }
            }

            do {
                let result = try bridge.bufferedPreviewUpdate(
                    sessionId: bpSessionId,
                    audioSamples: trimmed,
                    sampleRate: 16000
                )
                DispatchQueue.main.async {
                    if self.isRecording && self.speechGeneration == generation && self.bufferedPreviewSessionId == bpSessionId {
                        // Compose the display text. Three sources:
                        //   1. pttAccumulatedText: text already
                        //      committed by the chunk pipeline
                        //      (everything finalized in past chunks)
                        //   2. result.committedText: LA-2 stable
                        //      prefix from THIS preview window
                        //      (current unprocessed tail)
                        //   3. result.tentativeText: LA-2 unstable
                        //      tail (might still revise)
                        //
                        // Concatenate (1) + (2) into the committed
                        // surface and put (3) into tentative. The
                        // overlay's two-style display reads both.
                        let chunkPrefix = self.pttAccumulatedText ?? ""
                        let committedFull: String
                        if chunkPrefix.isEmpty {
                            committedFull = result.committedText
                        } else if result.committedText.isEmpty {
                            committedFull = chunkPrefix
                        } else {
                            committedFull = "\(chunkPrefix) \(result.committedText)"
                        }
                        self.livePreviewCommitted = committedFull
                        self.livePreviewTentative = result.tentativeText

                        let display: String
                        if result.tentativeText.isEmpty {
                            display = committedFull
                        } else if committedFull.isEmpty {
                            display = result.tentativeText
                        } else {
                            display = "\(committedFull) \(result.tentativeText)"
                        }
                        self.liveTranscription = display.isEmpty ? nil : display
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    if self.isRecording && self.speechGeneration == generation && self.bufferedPreviewSessionId == bpSessionId {
                        // A busy model is transient; retry this audio on the next tick.
                        self.lastStreamingSampleCount = 0
                    }
                }
            }
        }
    }

    // MARK: - Notifications

    private func sendTranscriptionNotification(preview: String, source: String) {
        guard ProcessInfo.processInfo.environment["PARAKATT_STOP_LATENCY"] == nil else { return }
        let title = source == "meeting" ? "Meeting transcription ready" : "Transcription complete"
        let body = String(preview.prefix(100))
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { @Sendable granted, error in
            if let error {
                NSLog("[Parakatt] Notification permission error: %@", error.localizedDescription)
            }
            guard granted else { return }

            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request) { @Sendable error in
                if let error {
                    NSLog("[Parakatt] Failed to send notification: %@", error.localizedDescription)
                }
            }
        }
    }

    // MARK: - Audio buffer

    /// Number of consecutive near-silent audio callbacks.
    /// Threshold: callbacks are ~every 100ms, so 50 = ~5 seconds of silence.
    private let silenceCallbackThreshold = 50
    /// After this many consecutive silent callbacks (~10 s) we stop
    /// feeding the streaming preview model to save CPU/battery. The
    /// silence→speech transition trigger in appendAudioSamples will
    /// resume it on the next sound.
    private let livePreviewSleepCallbacks: Int = 100

    /// Threshold for warning about long push-to-talk recordings (5 minutes).
    private let longRecordingWarningSamples = 5 * 60 * 16000

    nonisolated private func appendAudioSamples(_ samples: [Float]) {
        audioInput.journal?.append(samples, source: .mixed)
        audioInput.lock.lock()
        let overflow = audioInput.buffer.count + samples.count > 60 * 16000
        if !overflow { audioInput.buffer.append(contentsOf: samples) }
        let total = audioInput.buffer.count
        audioInput.lock.unlock()
        if overflow {
            audioInput.journal?.markSpeechGap()
            DispatchQueue.main.async { [weak self] in
                self?.errorMessage = "Speech processing could not keep up. Recording is incomplete; review recovery in History."
                self?.stopRecording()
            }
            return
        }

        // Feed the cache-aware streaming preview in parallel. The
        // service does its own backpressure (drops if a feed is
        // already in flight) so we can call it on every audio
        // callback without queue pile-up. Power saver: if the user
        // has been silent for ≥livePreviewSleepCallbacks ticks
        // (~10 s) we skip feeding the model entirely. The silence→
        // speech transition trigger below will kick the service
        // again as soon as audio resumes.
        if audioInput.previewActive && audioInput.silentCallbacks < livePreviewSleepCallbacks {
            audioInput.preview?.enqueue(samples)
        }

        // Warn once when push-to-talk exceeds 5 minutes.
        if total > longRecordingWarningSamples && !audioInput.longRecordingWarned {
            audioInput.longRecordingWarned = true
            let durationMins = Double(total) / 16000.0 / 60.0
            NSLog("[Parakatt] WARNING: Push-to-talk recording exceeds %.0f minutes — consider using meeting mode for long recordings", durationMins)
        }

        // Compute RMS for audio level visualization
        let sumOfSquares = samples.reduce(Float(0)) { $0 + $1 * $1 }
        let rms = sqrt(sumOfSquares / Float(max(samples.count, 1)))
        // Normalize: typical speech RMS ~0.01-0.1, scale up for display
        let normalized = min(rms * 10, 1.0)
        let smoothed = 0.3 * audioInput.smoothedLevel + 0.7 * normalized
        audioInput.smoothedLevel = smoothed
        // Track silence: if RMS is near zero, count consecutive silent callbacks.
        // Detect a "speech resumed after silence" transition so we can
        // kick the live preview immediately instead of waiting for the
        // next streaming-timer tick. Without this, the user got 0 to 2
        // seconds of "nothing happening" UI after they started speaking
        // again following a pause.
        let wasSilentBefore = audioInput.silentCallbacks > 5
        if rms < 0.001 {
            audioInput.silentCallbacks += 1
        } else {
            audioInput.silentCallbacks = 0
        }
        let speechResumed = wasSilentBefore && rms >= 0.001
        if speechResumed {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.isRecording else { return }
                // Bypass the "buffer hasn't grown enough" gate by
                // resetting the watermark; we want this pass to run
                // even if only ~one frame of new audio has arrived.
                self.lastStreamingSampleCount = 0
                self.updateLiveTranscription()
            }
        }
        // Detect clipping: any sample at +/-1.0 means the signal is saturated
        let maxAmp = samples.lazy.map { abs($0) }.max() ?? 0
        let clipping = maxAmp >= 0.99
        let meterNow = CFAbsoluteTimeGetCurrent()
        if meterNow - audioInput.lastMeterUpdate >= 0.05 {
            audioInput.lastMeterUpdate = meterNow
            DispatchQueue.main.async {
                self.lastCaptureCallback = meterNow
                self.currentAudioLevel = smoothed
                self.silenceDetected = self.audioInput.silentCallbacks >= self.silenceCallbackThreshold
                if clipping { self.audioClippingDetected = true }
            }
        }

        audioInput.sampleCount += 1
        if audioInput.sampleCount % 50 == 1 {
            NSLog("[Parakatt] Audio callback #%d, buffer: %d samples (%.1fs)", audioInput.sampleCount, total, Double(total) / 16000.0)
        }
    }

    // MARK: - Permission helpers

    private func promptForSystemAudioPermission() {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "System Audio Recording Permission Required"
            alert.informativeText = "Parakatt needs permission to capture system audio for meeting transcription.\n\nClick \"Open System Settings\" and enable Parakatt under Screen & System Audio Recording, then try starting the meeting again."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Cancel")

            NSApp.activate(ignoringOtherApps: true)
            let response = alert.runModal()

            if response == .alertFirstButtonReturn {
                PermissionService.openPrivacySettings(.systemAudio)
            }
        }
    }

    // MARK: - Directories

    private func appSupportDirectory() -> URL {
        if let path = ProcessInfo.processInfo.environment["PARAKATT_DATA_ROOT"] { return URL(fileURLWithPath: path, isDirectory: true) }
        // Falls back to ~/Library/Application Support if the platform
        // ever decides to return an empty array (which it doesn't on
        // any sane macOS install, but `.first!` was a real crash path).
        if let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return url
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Application Support")
    }

    private func modelsDirectory() -> URL {
        let dir = appSupportDirectory().appendingPathComponent("Parakatt/models")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func configDirectory() -> URL {
        let dir = appSupportDirectory().appendingPathComponent("Parakatt/config")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// UI-facing summary of meeting-time audio capture health.
/// Driven by MeetingSessionService.onChunkHealth and the system-audio tap's
/// own onHealth signal. Distinguishes "only your voice is being captured"
/// from "everything is fine" so the user doesn't have to infer it from a
/// missing transcript at the end.
enum MeetingAudioStatus: Equatable {
    /// No meeting active, or no signal observed yet.
    case unknown
    /// Both sources delivering signal above the silence threshold.
    case healthy
    /// Mic has signal but system audio has been silent or empty for a while.
    /// `since` marks when we first noticed; use it to decide whether to
    /// surface a warning to the user.
    case systemSilent(since: Date)
    /// Both mic and system are effectively silent. Usually transient.
    case bothSilent
    /// The system-audio tap reports empty buffers (e.g. wrong output device
    /// is the aggregate's main, or no audio is playing).
    case systemEmpty
    /// User hasn't granted Screen & System Audio Recording.
    case permissionDenied
    /// Any other capture failure.
    case error(String)
}

import ParakattCore

/// Thin wrapper around the UniFFI-generated Rust Engine.
///
/// Adapts between the Swift service layer and the generated Rust bindings.
// The only stored state is UniFFI's Sendable Engine. Internal test subclasses
// must restate Sendable and synchronize any state they add.
class CoreBridge: LivePreviewCore, @unchecked Sendable {
    private let engine: Engine

    func localOnly() throws -> Bool { try engine.getLocalOnly() }
    func setLocalOnly(_ enabled: Bool) throws { try engine.setLocalOnly(enabled: enabled) }

    func retentionPeriods() throws -> (UInt32, UInt32) {
        try (engine.getRetentionDays(), engine.getNoteRetentionDays())
    }

    func setRetentionPeriods(transcripts: UInt32, notes: UInt32) throws {
        try engine.setRetentionPeriods(transcripts: transcripts, notes: notes)
    }

    func previewCleanup() throws -> RetentionPreview { try engine.previewCleanup() }

    func confirmCleanup(_ plan: RetentionPreview) throws {
        _ = try engine.confirmCleanup(revision: plan.revision)
    }

    func archiveProject(id: String) throws -> String { try engine.getArchiveProject(id: id) }

    func setArchiveProject(id: String, name: String) throws {
        try engine.setArchiveProject(id: id, name: name)
    }

    func searchArchive(_ query: ArchiveQuery, offset: UInt32 = 0) throws -> ArchivePage {
        try engine.searchArchive(query: query, offset: offset)
    }

    func archiveContext(_ hit: ArchiveHit) throws -> ArchiveContext {
        try engine.archiveContext(hit: hit)
    }

    func actionPage(completed: Bool?, owner: String, series: String?, offset: UInt32) throws -> [ActionRow] {
        try engine.listMeetingActions(completed: completed, owner: owner, series: series, offset: offset)
    }

    func dailyActions(window: ActionWindow, owner: String, series: String?, offset: UInt32) throws -> DailyActionPage {
        try engine.dailyMeetingActions(window: window, owner: owner, series: series, offset: offset)
    }

    func assignAction(_ row: ActionRow, owner: String?, date: String?) throws {
        try engine.assignMeetingAction(id: row.recordId, actionId: row.action.id, owner: owner, dueDate: date)
    }

    func meetingSeries(id: String) throws -> String? { try engine.getMeetingSeries(id: id) }

    func setSeries(id: String, name: String?) throws {
        try engine.setMeetingSeries(id: id, series: name)
    }

    func minuteEntries(id: String) throws -> [MinuteEntry] {
        try engine.getMinuteEntries(id: id)
    }

    func confirmMinute(id: String, kind: MinuteKind, text: String, index: UInt32, quote: String) throws {
        try engine.confirmMinute(id: id, kind: kind, text: text, index: index, quote: quote)
    }

    func removeMinute(id: String, entryID: String) throws {
        try engine.removeMinute(id: id, entryId: entryID)
    }

    func suggestMinute(id: String, kind: MinuteKind, index: UInt32, quote: String, provider: LlmSettings) throws -> String {
        try engine.suggestMinute(id: id, kind: kind, index: index, quote: quote, selected: provider)
    }

    func minutes(id: String, template: MinutesTemplate) throws -> String {
        try engine.renderMeetingMinutes(id: id, template: template)
    }

    func meetingActions(id: String) throws -> [MeetingAction] {
        try engine.getMeetingActions(id: id)
    }

    func addMeetingAction(id: String, draft: MeetingActionDraft, source: UInt32) throws -> MeetingAction {
        try engine.addMeetingAction(id: id, text: draft.text, owner: draft.ownerValue,
                                    dueDate: draft.dateValue, sourceUtterance: source)
    }

    func setMeetingAction(id: String, actionID: String, completed: Bool) throws {
        try engine.completeMeetingAction(id: id, actionId: actionID, completed: completed)
    }

    func importedPassages(id: String) throws -> [TranscriptUtterance] {
        try engine.getImportedUtterances(id: id)
    }

    func previewTranscript(_ request: TranscriptImportRequest) throws -> [TranscriptUtterance] {
        try engine.previewTranscript(request: request)
    }

    func importTranscript(_ request: TranscriptImportRequest) throws -> TranscriptImportResult {
        try engine.importTranscript(request: request)
    }

    func createImport(kind: String, input: String, title: String, mode: String) throws -> ImportJob { try engine.createImportJob(kind: kind, input: input, title: title, mode: mode) }
    func importJobs() throws -> [ImportJob] { try engine.listImportJobs() }
    func importJob(_ id: String) throws -> ImportJob { try engine.getImportJob(id: id) }
    func importState(_ id: String, _ state: String, message: String = "") throws -> ImportJob { try engine.setImportState(id: id, state: state, message: message) }
    func attachMedia(_ id: String, _ attachment: MediaAttachment) throws -> ImportJob { try engine.attachImportMedia(id: id, attachment: attachment) }
    func importChunk(_ id: String, samples: [Float], offset: Double) throws -> ImportJob { try engine.processImportChunk(id: id, samples: samples, mediaOffsetSecs: offset) }
    func invalidateImportSource(_ id: String) throws { try engine.invalidateImportSource(id: id) }
    func processImportText(_ id: String) throws { try engine.processImportText(id: id) }

    init(modelsDir: String, configDir: String, activeMode: String = "") throws {
        let config = EngineConfig(
            modelsDir: modelsDir,
            configDir: configDir,
            activeSttModel: nil,
            activeLlmProvider: nil,
            activeMode: activeMode
        )
        self.engine = try Engine(engineConfig: config)
    }

    func endCapture(id: String) { engine.endCapture(id: id) }
    func beginCapture(id: String, source: String, mode: String) throws { try engine.beginCapture(id: id, source: source, mode: mode) }
    func appendCaptureAudio(id: String, source: ChunkSource, samples: [Float]) throws { try engine.appendCaptureAudio(id: id, source: source, samples: samples) }
    func markCaptureGap(id: String, audioLost: Bool) throws { try engine.markCaptureGap(id: id, audioLost: audioLost) }
    func getRecoveryAudio() -> Bool { engine.getRecoveryAudio() }
    func setRecoveryAudio(_ value: Bool) throws { try engine.setRecoveryAudio(enabled: value) }
    func recordingDrafts() throws -> [RecordingDraft] { try engine.listRecordingDrafts() }
    func recoverRecording(id: String, audio: Bool) throws { try engine.recoverRecording(id: id, transcribeAudio: audio) }
    func discardRecordingDraft(id: String) throws { try engine.discardRecordingDraft(id: id) }
    func historySections(id: String) throws -> [HistorySection] { try engine.getHistorySections(id: id) }
    func cancelHistoryProcessing(id: String) { engine.cancelHistoryProcessing(id: id) }
    func retryHistoryProcessing(id: String) throws { try engine.retryHistoryProcessing(id: id) }
    func editTranscription(id: String, text: String) throws { try engine.editTranscription(id: id, text: text) }
    func undoTranscriptionEdit(id: String) throws { try engine.undoTranscriptionEdit(id: id) }
    func getTranscriptSpeakerLabels(id: String) throws -> [SpeakerLabel] { try engine.getTranscriptSpeakerLabels(id: id) }
    func speakerReview(id: String) throws -> SpeakerReview {
        try engine.getSpeakerReview(id: id)
    }
    func editSpeakers(id: String, revision: String, indices: [UInt32], display: String?) throws {
        try engine.editSpeakers(id: id, revision: revision, indices: indices, display: display)
    }
    func undoSpeakers(id: String, revision: String) throws {
        try engine.undoSpeakers(id: id, revision: revision)
    }
    func teamsSources() throws -> [TeamsSource] {
        try engine.listTeamsSources()
    }
    func compareTeams(id: String, revision: String, teamsID: String) throws -> [TeamsMatch] {
        try engine.compareTeams(id: id, revision: revision, teamsId: teamsID)
    }
    func setTranscriptSpeakerAlias(id: String, original: String, display: String) throws {
        try engine.setTranscriptSpeakerAlias(id: id, original: original, display: display)
    }


    /// Load an STT model by ID (e.g. "whisper-base.en").
    func loadModel(_ modelId: String) throws {
        try engine.loadModel(modelId: modelId)
    }


    /// Check if an STT model is loaded and ready.
    func isModelLoaded() -> Bool {
        engine.isModelLoaded()
    }

    func streamingPreviewEnabled() -> Bool { (try? engine.getStreamingPreviewEnabled()) ?? true }
    func setStreamingPreviewEnabled(_ value: Bool) throws { try engine.setStreamingPreviewEnabled(enabled: value) }
    func getSpeechSettings() -> SpeechSettings { engine.getSpeechSettings() }
    func setSpeechSettings(_ settings: SpeechSettings) throws { try engine.setSpeechSettings(settings: settings) }
    func speechRuntimeStatus() -> SpeechRuntimeStatus { engine.speechRuntimeStatus() }

    func getChatGptAccount() -> String? { engine.getChatgptAccount() }
    func setChatGptAccount(_ id: String?) throws { try engine.setChatgptAccount(accountId: id) }

    func getProviderSettings(_ provider: String) -> LlmSettings { engine.getProviderSettings(provider: provider) }
    func ollamaThinkingControls(baseUrl: String, model: String) throws -> [String] { try engine.ollamaThinkingControls(baseUrl: baseUrl, model: model) }
    func getLlmSettings() -> LlmSettings { engine.getLlmSettings() }
    func getGenerationSettings() -> GenerationSettings { engine.getGenerationSettings() }
    func setGenerationSettings(_ settings: GenerationSettings) throws { try engine.setGenerationSettings(settings: settings) }
    func legacyCredentials() -> [LegacyCredential] { engine.legacyCredentials() }
    func acknowledgeCredentialMigration(_ credential: LegacyCredential) throws { try engine.acknowledgeCredentialMigration(credential: credential) }
    func credentialAccount(_ provider: String) -> String { engine.credentialAccount(provider: provider) }
    func getTranscriptionProcessing(id: String) throws -> ProcessingSummary { try engine.getTranscriptionProcessing(id: id) }
    func pollTranscriptionEvents(sessionId: String) -> [TranscriptionEvent] { engine.pollTranscriptionEvents(sessionId: sessionId) }

    /// List available models with download status.
    func listModels() -> [ModelInfo] {
        engine.listModels()
    }

    /// List configured modes.
    func listModes() -> [ModeConfig] {
        engine.listModes()
    }

    /// Update dictionary rules.
    func setDictionaryRules(_ rules: [ReplacementRule]) throws {
        try engine.setDictionaryRules(rules: rules)
    }

    /// Get current dictionary rules.
    func getDictionaryRules() -> [ReplacementRule] {
        engine.getDictionaryRules()
    }

    func getHotwordSettings() -> HotwordSettings {
        engine.getHotwordSettings()
    }

    func setHotwordSettings(_ settings: HotwordSettings) throws {
        try engine.setHotwordSettings(settings: settings)
    }

    // MARK: - Behavior settings

    /// Get whether debug logging is enabled.
    func getDebugMode() throws -> Bool {
        try engine.getDebugMode()
    }

    /// Enable or disable debug logging.
    func setDebugMode(_ enabled: Bool) throws {
        try engine.setDebugMode(enabled: enabled)
    }

    /// Get whether meeting transcripts are tagged by speaker.
    func getSpeakerLabelsEnabled() throws -> Bool {
        try engine.getSpeakerLabelsEnabled()
    }

    func getDiarizationEnabled() throws -> Bool { try engine.getDiarizationEnabled() }
    func setDiarizationEnabled(_ enabled: Bool) throws { try engine.setDiarizationEnabled(enabled: enabled) }

    /// Enable or disable speaker labelling for meetings.
    func setSpeakerLabelsEnabled(_ enabled: Bool) throws {
        try engine.setSpeakerLabelsEnabled(enabled: enabled)
    }

    /// Get whether auto-paste after transcription is enabled.
    func getAutoPaste() throws -> Bool {
        try engine.getAutoPaste()
    }

    /// Enable or disable auto-paste after transcription.
    func setAutoPaste(_ enabled: Bool) throws {
        try engine.setAutoPaste(enabled: enabled)
    }

    /// Get whether the recording overlay is shown.
    func getShowOverlay() throws -> Bool {
        try engine.getShowOverlay()
    }

    /// Enable or disable the recording overlay.
    func setShowOverlay(_ enabled: Bool) throws {
        try engine.setShowOverlay(enabled: enabled)
    }

    // MARK: - Hotkey config

    /// Get current hotkey configuration.
    func getHotkeyConfig() throws -> HotkeyConfig {
        try engine.getHotkeyConfig()
    }

    /// Set and persist hotkey configuration.
    func setHotkeyConfig(_ config: HotkeyConfig) throws {
        try engine.setHotkeyConfig(config: config)
    }

    /// Get the preferred audio source bundle ID.
    func getPreferredAudioSource() throws -> String? {
        try engine.getPreferredAudioSource()
    }

    /// Set and persist the preferred audio source bundle ID.
    func setPreferredAudioSource(_ bundleId: String?) throws {
        try engine.setPreferredAudioSource(bundleId: bundleId)
    }

    /// Configure the LLM provider at runtime.
    func configureLlm(provider: String, baseUrl: String, model: String, apiKey: String?) throws {
        try engine.configureLlm(provider: provider, baseUrl: baseUrl, model: model, apiKey: apiKey)
    }

    /// Fetch available models from an LLM provider.
    func listLlmModels(provider: String, baseUrl: String, apiKey: String?) throws -> [String] {
        try engine.listLlmModels(provider: provider, baseUrl: baseUrl, apiKey: apiKey)
    }

    /// Test the current LLM connection.
    func testLlmPipeline() throws -> ProviderDiagnostic { try engine.testLlmPipeline() }



    // MARK: - Modes

    func getActiveMode() -> String { engine.getActiveMode() }
    func setActiveMode(_ mode: String) throws { try engine.setActiveMode(mode: mode) }

    /// Get per-app mode defaults as (bundleId, modeName) pairs.
    func getAppModeDefaults() throws -> [(String, String)] {
        let raw = try engine.getAppModeDefaults()
        return raw.compactMap { pair in
            guard pair.count == 2 else { return nil }
            return (pair[0], pair[1])
        }
    }

    /// Set a per-app mode default. Pass empty mode to remove.
    func setAppModeDefault(bundleId: String, mode: String) throws {
        try engine.setAppModeDefault(bundleId: bundleId, mode: mode)
    }

    /// Resolve which mode to use for a given app, falling back to the global default.
    func resolveModeForApp(bundleId: String?) throws -> String {
        try engine.resolveModeForApp(bundleId: bundleId)
    }

    // MARK: - Profiles

    /// List available config profile names.
    func listProfiles() -> [String] {
        engine.listProfiles()
    }

    /// Save the current config as a named profile.
    func saveProfile(_ name: String) throws {
        try engine.saveProfile(name: name)
    }

    /// Load a named profile, replacing the current config.
    func loadProfile(_ name: String) throws {
        try engine.loadProfile(name: name)
    }

    /// Delete a named profile.
    func deleteProfile(_ name: String) throws {
        try engine.deleteProfile(name: name)
    }

    /// Save or update a custom mode.
    func saveMode(_ mode: ModeConfig) throws {
        try engine.saveMode(mode: mode)
    }

    /// Delete a custom mode by name. Built-in modes cannot be deleted.
    func deleteMode(_ name: String) throws {
        try engine.deleteMode(name: name)
    }

    // MARK: - Statistics

    /// Get usage statistics as (label, value) pairs.
    func getStatistics() throws -> [(String, String)] {
        let raw = try engine.getStatistics()
        return raw.compactMap { pair in
            guard pair.count == 2 else { return nil }
            return (pair[0], pair[1])
        }
    }

    // MARK: - Model downloading

    /// Start downloading a model in the background.
    func startDownload(_ modelId: String) throws {
        try engine.startDownload(modelId: modelId)
    }

    /// Cancel an in-progress download.
    func cancelDownload() {
        engine.cancelDownload()
    }

    /// Get current download progress (poll on a timer).
    func getDownloadProgress() throws -> DownloadProgress {
        try engine.getDownloadProgress()
    }

    /// Delete a downloaded model's files.
    func deleteModel(_ modelId: String) throws {
        try engine.deleteModel(modelId: modelId)
    }

    // MARK: - Session-based chunked transcription (meetings / long-form)

    /// Start a new chunked transcription session.
    func startSession(sessionId: String, source: String = "meeting", mode: String = "dictation") throws {
        try engine.startRecording(sessionId: sessionId, source: source, mode: mode)
    }

    /// Process one audio chunk within a session.
    /// Dictionary + LLM processing is applied per-chunk to avoid
    /// accumulating a huge transcript for the LLM at session end.
    ///
    /// `chunkOverlapSecs` lets the caller declare how many seconds at
    /// the start of `audioSamples` are a re-encoding of audio the
    /// previous chunk already covered. Pass > 0 to use the
    /// authoritative time-based dedup (NeMo middle-token style),
    /// pass 0 when the audio contains no overlap.
    func processChunk(
        sessionId: String,
        audioSamples: [Float],
        sampleRate: UInt32,
        chunkIndex: UInt32,
        chunkOverlapSecs: Double = 0.0,
        mode: String,
        context: AppContextInfo?
    ) throws -> ChunkResult {
        let ctx = context.map {
            AppContext(
                appBundleId: $0.appBundleId,
                appName: $0.appName,
                selectedText: $0.selectedText,
                windowTitle: $0.windowTitle
            )
        }
        if chunkOverlapSecs > 0.0 {
            return try engine.processChunkWithOverlap(
                sessionId: sessionId,
                audioSamples: audioSamples,
                sampleRate: sampleRate,
                chunkIndex: chunkIndex,
                chunkOverlapSecs: chunkOverlapSecs,
                mode: mode,
                context: ctx
            )
        }
        return try engine.processChunk(
            sessionId: sessionId,
            audioSamples: audioSamples,
            sampleRate: sampleRate,
            chunkIndex: chunkIndex,
            mode: mode,
            context: ctx
        )
    }

    /// Dispatch a chunk tagged with its audio source for the
    /// speaker-labelled meeting pipeline. Pair a mic and a system
    /// call with the same `sliceIndex` to cover one wall-clock slice.
    func processSourceChunk(
        sessionId: String,
        source: ChunkSource,
        sliceIndex: UInt32,
        audioSamples: [Float],
        sampleRate: UInt32,
        chunkOverlapSecs: Double = 0.0,
        mode: String,
        context: AppContextInfo?
    ) throws -> ChunkResult {
        let ctx = context.map {
            AppContext(
                appBundleId: $0.appBundleId,
                appName: $0.appName,
                selectedText: $0.selectedText,
                windowTitle: $0.windowTitle
            )
        }
        return try engine.processSourceChunk(
            sessionId: sessionId,
            source: source,
            sliceIndex: sliceIndex,
            audioSamples: audioSamples,
            sampleRate: sampleRate,
            chunkOverlapSecs: chunkOverlapSecs,
            mode: mode,
            context: ctx
        )
    }

    /// Finish a session and return the accumulated result.
    func finishSession(
        sessionId: String,
        mode: String,
        context: AppContextInfo?,
        source: String? = nil
    ) throws -> TranscriptionResult {
        let ctx = context.map {
            AppContext(
                appBundleId: $0.appBundleId,
                appName: $0.appName,
                selectedText: $0.selectedText,
                windowTitle: $0.windowTitle
            )
        }
        return try engine.finishSession(
            sessionId: sessionId,
            mode: mode,
            context: ctx,
            source: source
        )
    }

    /// Get the running accumulated transcript for a session, on demand.
    /// `processChunk` no longer returns it on every call to avoid the
    /// per-chunk full-string clone; pull it via this when you actually
    /// need to refresh a UI surface.
    func getSessionText(sessionId: String) throws -> String {
        try engine.getSessionText(sessionId: sessionId)
    }

    // MARK: - Streaming preview (cache-aware Nemotron path)








    func shouldUseStreamingPreview() -> Bool { engine.shouldUseStreamingPreview() }

    func streamingNativeChunkSamples() -> UInt32 {
        engine.streamingNativeChunkSamples()
    }

    func startStreamingSession(sessionId: String) throws {
        try engine.startStreamingSession(sessionId: sessionId)
    }

    func feedStreamingChunk(
        sessionId: String,
        audioSamples: [Float]
    ) throws -> StreamingChunkResult {
        try engine.feedStreamingChunk(
            sessionId: sessionId,
            audioSamples: audioSamples
        )
    }

    func finishStreamingSession(sessionId: String) throws -> String {
        try engine.finishStreamingSession(sessionId: sessionId)
    }

    func cancelStreamingSession(sessionId: String) {
        engine.cancelStreamingSession(sessionId: sessionId)
    }

    // MARK: - Buffered preview (Nemotron-absent fallback)
    //
    // When the cache-aware streaming model isn't loaded the live
    // preview falls back to running Parakeet TDT on a growing audio
    // tail every few hundred milliseconds. These calls pipe each
    // pass through LocalAgreement-2 so the user STILL sees the
    // committed/tentative split instead of a flickering raw
    // transcript.

    func bufferedPreviewStart(sessionId: String) throws {
        try engine.bufferedPreviewStart(sessionId: sessionId)
    }

    func bufferedPreviewUpdate(
        sessionId: String,
        audioSamples: [Float],
        sampleRate: UInt32
    ) throws -> StreamingChunkResult {
        try engine.bufferedPreviewUpdate(
            sessionId: sessionId,
            audioSamples: audioSamples,
            sampleRate: sampleRate
        )
    }

    func bufferedPreviewFinish(sessionId: String) throws -> String {
        try engine.bufferedPreviewFinish(sessionId: sessionId)
    }

    func bufferedPreviewReset(sessionId: String) throws {
        try engine.bufferedPreviewReset(sessionId: sessionId)
    }


    /// Cancel and discard a session.
    func cancelSession(sessionId: String) {
        engine.cancelSession(sessionId: sessionId)
    }

    // MARK: - Transcription history

    /// List transcriptions with optional filtering and search.
    func listTranscriptions(query: TranscriptionQuery) throws -> [StoredTranscription] {
        try engine.listTranscriptions(query: query)
    }

    /// Full-text search across all transcriptions.


    /// Get a single transcription by ID.
    func getTranscription(id: String) throws -> StoredTranscription {
        try engine.getTranscription(id: id)
    }

    /// Update the title of a transcription.
    func updateTranscriptionTitle(id: String, title: String) throws {
        try engine.updateTranscriptionTitle(id: id, title: title)
    }

    /// Delete a transcription from history.
    func deleteTranscription(id: String) throws {
        try engine.deleteTranscription(id: id)
    }

    /// Delete multiple transcriptions. Returns the number deleted.
    func deleteTranscriptions(ids: [String]) throws -> UInt32 {
        try engine.deleteTranscriptions(ids: ids)
    }

    /// Get timestamp segments for a transcription (for timeline display).
    func getTranscriptionSegments(id: String) throws -> [TimestampedSegment] {
        try engine.getTranscriptionSegments(id: id)
    }
}

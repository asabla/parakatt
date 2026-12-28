import ParakattCore

struct HistoryDetailData {
    let item: StoredTranscription?
    let sections: [HistorySection]
    let segments: [TimestampedSegment]
    let recognizedText: String?
    let processingStatus: String?
    let hasSpeakerLabels: Bool
    let speakerHues: [String: Double]
    let speakerLabels: [SpeakerLabel]
    init(segments: [TimestampedSegment] = [], processing: ProcessingSummary? = nil, sections: [HistorySection] = [], item: StoredTranscription? = nil, speakerLabels: [SpeakerLabel] = [], imported: [TranscriptUtterance]? = nil) {
        self.item = item
        self.speakerLabels = speakerLabels
        self.sections = sections
        self.segments = segments
        // A provider can supply a mix of timed and untimed passages. The
        // subtitle segments alone would omit every untimed speaker turn.
        self.recognizedText = imported?.map { passage in
            let time = passage.startSecs.map { "[\($0)s] " } ?? ""
            let label = passage.speaker.map { "\($0): " } ?? ""
            return time + label + passage.text
        }.joined(separator: "\n\n") ?? processing?.recognizedText
        self.processingStatus = processing?.status
        let speakers = Set(segments.compactMap(\.speaker))
        self.hasSpeakerLabels = !speakers.isEmpty
        self.speakerHues = Dictionary(uniqueKeysWithValues: speakers.map { ($0, Self.hue(for: $0)) })
    }
    private static func hue(for name: String) -> Double {
        let hash = name.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return Double(hash % 360) / 360
    }
}


extension StoredTranscription {
    var isProviderTranscript: Bool {
        source == "import" && (audioSource == "teams" || audioSource == "slack")
    }

    var isVideoImport: Bool { source == "import" && !isProviderTranscript }
    var isMeetingRecord: Bool { source == "meeting" || isProviderTranscript }

    var historySourceName: String {
        if isProviderTranscript { return audioSource == "teams" ? "Teams meeting" : "Slack Huddle" }
        if isVideoImport { return "Video" }
        return isMeetingRecord ? "Meeting" : "Voice Note"
    }

    var historyIcon: String {
        if isVideoImport { return "video.fill" }
        return isMeetingRecord ? "person.2.fill" : "mic.fill"
    }
}

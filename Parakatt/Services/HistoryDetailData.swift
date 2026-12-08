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
    init(segments: [TimestampedSegment] = [], processing: ProcessingSummary? = nil, sections: [HistorySection] = [], item: StoredTranscription? = nil, speakerLabels: [SpeakerLabel] = []) {
        self.item = item
        self.speakerLabels = speakerLabels
        self.sections = sections
        self.segments = segments
        self.recognizedText = processing?.recognizedText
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


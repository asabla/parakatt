import Foundation
import ParakattCore

struct MeetingActionDraft: Sendable {
    var text = ""
    var owner = ""
    var dueDate = ""

    var ownerValue: String? { optional(owner) }
    var dateValue: String? { optional(dueDate) }
    var hasText: Bool { optional(text) != nil }

    private func optional(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct MeetingFollowUp: Sendable {
    let title: String
    let passages: [TranscriptUtterance]
    let provider: LlmSettings
    var actions: [MeetingAction]
    var series: String?

    init(id: String, bridge: CoreBridge) throws {
        let item = try bridge.getTranscription(id: id)
        title = item.title ?? "Meeting"
        if item.isProviderTranscript {
            // The core indexes the full provider transcript, including untimed turns.
            passages = try bridge.importedPassages(id: id)
        } else {
            passages = try bridge.getTranscriptionSegments(id: id).map {
                TranscriptUtterance(text: $0.text, speaker: $0.speaker, startSecs: $0.startSecs, endSecs: $0.endSecs)
            }
        }
        actions = try bridge.meetingActions(id: id)
        series = try bridge.meetingSeries(id: id)
        provider = bridge.getLlmSettings()
    }
}

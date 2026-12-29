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
    let origin: String
    let passages: [TranscriptUtterance]
    let editedNotes: String?
    var actions: [MeetingAction]
    var series: String?

    init(id: String, bridge: CoreBridge) throws {
        let item = try bridge.getTranscription(id: id)
        title = item.title ?? "Meeting"
        if item.isProviderTranscript {
            let source = try bridge.transcriptOrigin(id: id)
            origin = "\(source.provider) · \(source.sourceId)"
            // The core indexes the full provider transcript, including untimed turns.
            passages = try bridge.importedPassages(id: id)
        } else {
            origin = "local · \(id)"
            passages = try bridge.getTranscriptionSegments(id: id).map {
                TranscriptUtterance(text: $0.text, speaker: $0.speaker, startSecs: $0.startSecs, endSecs: $0.endSecs)
            }
        }
        let recognized = try bridge.getTranscriptionProcessing(id: id).recognizedText
        editedNotes = item.text == recognized ? nil : item.text
        actions = try bridge.meetingActions(id: id)
        series = try bridge.meetingSeries(id: id)
    }

    func markdown() -> String {
        var lines = ["# \(escaped(title))", "", "Source: \(escaped(origin))", ""]
        if let editedNotes { lines += ["## Edited notes", "", escaped(editedNotes), ""] }
        lines += ["## Confirmed actions", ""]
        for action in actions {
            let details = [action.owner, action.dueDate].compactMap { $0 }.joined(separator: " · ")
            let suffix = details.isEmpty ? "" : " — \(escaped(details))"
            lines.append("- [\(action.completed ? "x" : " ")] \(escaped(action.text))\(suffix)")
            lines.append("  - Source utterance \(action.sourceUtterance): \(escaped(action.sourceQuote))")
            lines.append("")
        }
        lines += ["## Source transcript", ""]
        for passage in passages {
            let stamp = passage.startSecs.map { String(format: "[%.3fs] ", $0) } ?? ""
            let label = passage.speaker.map { "\($0): " } ?? ""
            lines += [escaped(stamp + label + passage.text), ""]
        }
        return lines.joined(separator: "\n")
    }

    private func escaped(_ value: String) -> String {
        var result = ""
        for character in value {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\\", "\u{60}", "*", "_", "{", "}", "[", "]", "(", ")", "#", "+", "!", "|", "-":
                result += "\\\(character)"
            default: result.append(character)
            }
        }
        return result
    }
}

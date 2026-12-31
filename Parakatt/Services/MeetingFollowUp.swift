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

enum ActionViewFilter: String, CaseIterable, Sendable {
    case open = "Open"
    case completed = "Completed"
    case all = "All"
    case daily = "Daily"
    case overdue = "Overdue"
    case today = "Due today"
    case upcoming = "Next 7 days"

    private var window: ActionWindow? {
        switch self {
        case .daily: .daily
        case .overdue: .overdue
        case .today: .today
        case .upcoming: .upcoming
        case .open, .completed, .all: nil
        }
    }

    func load(bridge: CoreBridge, owner: String, series: String, offset: UInt32) throws -> ActionBoardPage {
        let name = series.trimmingCharacters(in: .whitespacesAndNewlines)
        let filter = name.isEmpty ? nil : name
        if let window {
            let page = try bridge.dailyActions(window: window, owner: owner, series: filter, offset: offset)
            return ActionBoardPage(rows: page.rows, daily: page, agenda: nil)
        }
        let completed = self == .all ? nil : self == .completed
        let rows = try bridge.actionPage(completed: completed, owner: owner, series: filter, offset: offset)
        return ActionBoardPage(rows: rows, daily: nil, agenda: self == .open ? filter : nil)
    }
}

struct ActionBoardPage: Sendable {
    let rows: [ActionRow]
    let daily: DailyActionPage?
    let agenda: String?

    var hasMore: Bool { daily?.hasMore ?? (rows.count == 100) }

    func deadline(_ row: ActionRow) -> String? {
        guard let due = row.action.dueDate else { return nil }
        guard let today = daily?.today else { return "Due \(due)" }
        if due < today { return "Overdue · \(due)" }
        return due == today ? "Due today · \(due)" : "Upcoming · \(due)"
    }
}

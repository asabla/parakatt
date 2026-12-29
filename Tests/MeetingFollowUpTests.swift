import XCTest
@testable import ParakattApp

final class MeetingFollowUpTests: XCTestCase {
    func testActionsKeepUntimedEvidenceAndSeparateEditedNotes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = try CoreBridge(modelsDir: root.appendingPathComponent("models").path, configDir: root.path)
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/huddle.json")
        let preview = try TranscriptPreview.file(file, bridge: bridge)
        let id = try preview.commit(title: "Planning", bridge: bridge).id
        try bridge.setTranscriptSpeakerAlias(id: id, original: "U123", display: "Taylor")
        try bridge.editTranscription(id: id, text: "Edited <notes>")
        let before = try MeetingFollowUp(id: id, bridge: bridge)
        XCTAssertEqual(before.passages.count, 2)
        XCTAssertNil(before.passages.first?.startSecs)
        XCTAssertEqual(before.passages.first?.speaker, "Taylor")
        var input = MeetingActionDraft(text: "Review *plan*", owner: "  ", dueDate: "2026-02-31")
        XCTAssertThrowsError(try bridge.addMeetingAction(id: id, draft: input, source: 0))
        input.dueDate = "2026-03-01"
        XCTAssertThrowsError(try bridge.addMeetingAction(id: id, draft: input, source: 2))
        let action = try bridge.addMeetingAction(id: id, draft: input, source: 0)
        XCTAssertNil(action.owner)
        XCTAssertEqual(action.sourceQuote, "No timestamp here.")
        try bridge.setMeetingAction(id: id, actionID: action.id, completed: true)
        let completed = try MeetingFollowUp(id: id, bridge: bridge)
        XCTAssertEqual(completed.actions.count, 1)
        let minutes = try bridge.minutes(id: id, template: .full)
        XCTAssertTrue(minutes.contains("- [x] Review \\*plan\\*"))
        XCTAssertTrue(minutes.contains("Edited &lt;notes&gt;"))
        XCTAssertTrue(minutes.contains("Taylor: No timestamp here."))
        XCTAssertTrue(minutes.contains("U456: Uppföljning på fredag."))
        try bridge.setMeetingAction(id: id, actionID: action.id, completed: false)
        XCTAssertEqual(try MeetingFollowUp(id: id, bridge: bridge).actions, [action])
        try bridge.setSeries(id: id, name: "Staff")
        XCTAssertEqual(try MeetingFollowUp(id: id, bridge: bridge).series, "Staff")
        let page = try bridge.actionPage(completed: false, owner: "", series: "Staff", offset: 0)
        let row = try XCTUnwrap(page.first)
        XCTAssertEqual(row.recordId, id)
        try bridge.assignAction(row, owner: "Sam", date: nil)
        let updated = try bridge.actionPage(completed: nil, owner: "sam", series: nil, offset: 0)
        XCTAssertEqual(updated.first?.action.sourceQuote, action.sourceQuote)
        XCTAssertNil(updated.first?.action.dueDate)
        let quote = row.action.sourceQuote
        XCTAssertThrowsError(try bridge.confirmMinute(id: id, kind: .decision, text: "Approved", index: 1, quote: quote))
        try bridge.confirmMinute(id: id, kind: .decision, text: "Approved", index: 0, quote: quote)
        let brief = try bridge.minutes(id: id, template: .brief)
        XCTAssertTrue(brief.contains("## Decisions"))
        XCTAssertTrue(brief.contains("Approved"))
        XCTAssertFalse(brief.contains("## Source transcript"))
        let entry = try XCTUnwrap(bridge.minuteEntries(id: id).first)
        XCTAssertEqual(entry.sourceQuote, quote)
        try bridge.removeMinute(id: id, entryID: entry.id)
        XCTAssertFalse(try bridge.minutes(id: id, template: .full).contains("Approved"))
        XCTAssertTrue(try bridge.minutes(id: id, template: .agenda).contains("Sam"))
        try bridge.setSeries(id: id, name: nil)
        XCTAssertTrue(try bridge.actionPage(completed: false, owner: "", series: "Staff", offset: 0).isEmpty)
    }
}

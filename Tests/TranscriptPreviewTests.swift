import XCTest
import ParakattCore
@testable import ParakattApp

final class TranscriptPreviewTests: XCTestCase {
    func testReviewAndConfirmationUseOneSnapshotWithoutReopeningTheFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = try CoreBridge(modelsDir: root.appendingPathComponent("models").path, configDir: root.path)
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let file = root.appendingPathComponent("Review.JSON")
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("huddle.json"), to: file)
        let preview = try TranscriptPreview.file(file, bridge: bridge)
        XCTAssertEqual(preview.speakers, 2)
        XCTAssertNil(preview.passages.first?.startSecs)
        XCTAssertEqual(preview.passages.first?.speaker, "U123")
        XCTAssertEqual(preview.passages.last?.startSecs, 0.5)
        let query = TranscriptionQuery(searchText: nil, sourceFilter: nil, limit: 10, offset: 0)
        XCTAssertTrue(try bridge.listTranscriptions(query: query).isEmpty)
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try preview.commit(title: " ", bridge: bridge))
        XCTAssertTrue(try bridge.listTranscriptions(query: query).isEmpty)
        let result = try preview.commit(title: " Weekly review ", bridge: bridge)
        XCTAssertTrue(result.created)
        let saved = try bridge.getTranscription(id: result.id)
        XCTAssertEqual(saved.title, "Weekly review")
        XCTAssertTrue(saved.text.contains("No timestamp here."))
        try bridge.editTranscription(id: result.id, text: "My notes")
        let duplicate = try preview.commit(title: "Other title", bridge: bridge)
        XCTAssertEqual(duplicate.id, result.id)
        XCTAssertFalse(duplicate.created)
        XCTAssertEqual(try bridge.getTranscription(id: result.id).text, "My notes")
    }

    func testTeamsAndInvalidFileBoundaries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = try CoreBridge(modelsDir: root.appendingPathComponent("models").path, configDir: root.path)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/meeting.vtt")
        let preview = try TranscriptPreview.file(fixture, bridge: bridge)
        XCTAssertEqual(preview.providerName, "Microsoft Teams")
        XCTAssertEqual(preview.passages.first?.speaker, "Åsa")
        XCTAssertThrowsError(try TranscriptPreview.file(root.appendingPathComponent("recording.mp4"), bridge: bridge))
        let file = root.appendingPathComponent("invalid.vtt")
        for bytes in [Data([0xff]), Data("Not a transcript".utf8), Data(repeating: 65, count: 8 * 1024 * 1024 + 1)] {
            try bytes.write(to: file)
            XCTAssertThrowsError(try TranscriptPreview.file(file, bridge: bridge))
        }
    }
}

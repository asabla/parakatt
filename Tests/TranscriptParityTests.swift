import XCTest
import ParakattCore
@testable import ParakattApp

/// Run the same files through both desktop bindings without a speech model.
final class TranscriptParityTests: XCTestCase {
    func testOfflineArchiveRequiresCurrentEvidenceAndConfirmedCleanup() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bridge = try CoreBridge(modelsDir: directory.appendingPathComponent("models").path, configDir: directory.path)
        try bridge.setLocalOnly(true)
        XCTAssertTrue(try bridge.localOnly())
        XCTAssertThrowsError(try bridge.configureLlm(provider: "ollama", baseUrl: "http://localhost", model: "fixture", apiKey: nil))
        try bridge.setRetentionPeriods(transcripts: 14, notes: 7)
        let periods = try bridge.retentionPeriods()
        XCTAssertEqual(periods.0, 14)
        XCTAssertEqual(periods.1, 7)
        let preview = try bridge.previewCleanup()
        XCTAssertEqual(preview.transcripts, 0)
        try bridge.setRetentionPeriods(transcripts: 7, notes: 1)
        XCTAssertThrowsError(try bridge.confirmCleanup(preview))
        try bridge.confirmCleanup(bridge.previewCleanup())

        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let content = try String(contentsOf: fixtures.appendingPathComponent("huddle.json"), encoding: .utf8)
        let request = TranscriptImportRequest(provider: .slack, sourceId: nil, title: "Planning", content: content)
        let id = try bridge.importTranscript(request).id
        try bridge.setArchiveProject(id: id, name: "Office")
        XCTAssertEqual(try bridge.archiveProject(id: id), "Office")
        let query = ArchiveQuery(phrase: "timestamp", participant: "U123", source: "slack",
                                 project: "Office", fromDate: "", throughDate: "")
        let hit = try XCTUnwrap(bridge.searchArchive(query).hits.first)
        XCTAssertEqual(hit.recordId, id)
        XCTAssertNil(hit.passage.startSecs)
        XCTAssertEqual(try bridge.archiveContext(hit).after?.text, "Uppföljning på fredag.")
        try bridge.deleteTranscription(id: id)
        XCTAssertThrowsError(try bridge.archiveContext(hit))
        XCTAssertTrue(try bridge.searchArchive(query).hits.isEmpty)
    }

    func testImportedMeetingsKeepLabelsTimingAndCorrections() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bridge = try CoreBridge(modelsDir: directory.appendingPathComponent("models").path, configDir: directory.path)
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let cases: [(String, TranscriptProvider, String, Int)] = [
            ("meeting.vtt", .teams, "Åsa", 2),
            ("huddle.json", .slack, "U456", 1),
        ]
        for (file, provider, original, timedCount) in cases {
            let content = try String(contentsOf: fixtures.appendingPathComponent(file), encoding: .utf8)
            let request = TranscriptImportRequest(provider: provider, sourceId: file, title: file, content: content)
            let result = try bridge.importTranscript(request)
            XCTAssertTrue(result.created)
            XCTAssertEqual(result.utteranceCount, 2)
            let item = try bridge.getTranscription(id: result.id)
            XCTAssertTrue(item.isMeetingRecord)
            XCTAssertFalse(item.isVideoImport)
            let segments = try bridge.getTranscriptionSegments(id: result.id)
            let detail = HistoryDetailData(segments: segments, item: item, imported: try bridge.importedPassages(id: result.id))
            if provider == .slack {
                XCTAssertTrue(try XCTUnwrap(detail.recognizedText).contains("U123: No timestamp here."))
            }
            XCTAssertEqual(segments.count, timedCount)
            let first = try XCTUnwrap(segments.first)
            XCTAssertEqual(first.speaker, original)
            XCTAssertEqual(first.text, "Uppföljning på fredag.")
            XCTAssertEqual(first.startSecs, 0.5)
            XCTAssertEqual(first.endSecs, 2.5)
            try bridge.setTranscriptSpeakerAlias(id: result.id, original: original, display: "Åsa Lind")
            let duplicate = try bridge.importTranscript(request)
            XCTAssertFalse(duplicate.created)
            XCTAssertEqual(duplicate.id, result.id)
            XCTAssertEqual(try bridge.getTranscriptionSegments(id: result.id).first?.speaker, "Åsa Lind")
            let labels = try bridge.getTranscriptSpeakerLabels(id: result.id)
            XCTAssertEqual(labels.count, 2)
            XCTAssertTrue(labels.contains { $0.original == original && $0.providerAttributed })
            try bridge.setTranscriptSpeakerAlias(id: result.id, original: original, display: "")
            XCTAssertEqual(try bridge.getTranscriptionSegments(id: result.id).first?.speaker, original)
        }
    }

    func testReviewKeepsUntimedTurnsAndRejectsStaleSelections() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bridge = try CoreBridge(modelsDir: directory.appendingPathComponent("models").path, configDir: directory.path)
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let content = try String(contentsOf: fixtures.appendingPathComponent("huddle.json"), encoding: .utf8)
        let result = try bridge.importTranscript(TranscriptImportRequest(provider: .slack, sourceId: nil, title: "Test", content: content))
        let id = result.id
        XCTAssertTrue(try bridge.teamsSources().isEmpty)
        let initial = try bridge.speakerReview(id: id)
        try bridge.editSpeakers(id: id, revision: initial.revision, indices: [0, 1], display: "Morgan")
        XCTAssertThrowsError(try bridge.undoSpeakers(id: id, revision: initial.revision))
        let edited = try bridge.speakerReview(id: id)
        XCTAssertTrue(edited.canUndo)
        XCTAssertEqual(edited.passages.first?.original, "U123")
        XCTAssertEqual(edited.passages.first?.passage.speaker, "Morgan")
        XCTAssertEqual(try bridge.getTranscriptionSegments(id: id).first?.speaker, "Morgan")
        try bridge.undoSpeakers(id: id, revision: edited.revision)
        XCTAssertEqual(try bridge.speakerReview(id: id).revision, initial.revision)
    }
}

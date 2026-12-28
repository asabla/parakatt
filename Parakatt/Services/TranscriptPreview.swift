import Foundation
import ParakattCore

enum TranscriptImportFailure: LocalizedError {
    case unavailable, unsupportedFile, invalidFile

    var errorDescription: String? {
        switch self {
        case .unavailable: "The history database is unavailable. Reopen Parakatt and try again."
        case .unsupportedFile: "Choose a Teams WebVTT file or a Slack Huddle JSON file."
        case .invalidFile: "Choose a regular UTF-8 file no larger than 8 MiB."
        }
    }
}

/// A confirmation always consumes exactly the bytes reviewed by the user.
/// No file handle, security-scoped URL or network credential survives preparation.
struct TranscriptPreview: Sendable {
    private let request: TranscriptImportRequest
    let passages: [TranscriptUtterance]
    let speakers: Int
    var title: String { request.title }
    var providerName: String { request.provider == .teams ? "Microsoft Teams" : "Slack Huddle" }

    init(request: TranscriptImportRequest, bridge: CoreBridge) throws {
        self.request = request
        let rows = try bridge.previewTranscript(request)
        passages = rows
        speakers = Set(rows.compactMap(\.speaker)).count
    }

    static func file(_ url: URL, bridge: CoreBridge) throws -> Self {
        let provider: TranscriptProvider
        switch url.pathExtension.lowercased() {
        case "vtt": provider = .teams
        case "json": provider = .slack
        default: throw TranscriptImportFailure.unsupportedFile
        }
        #if os(macOS)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        #endif
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw TranscriptImportFailure.invalidFile
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = 8 * 1024 * 1024
        var bytes = Data()
        while let chunk = try file.read(upToCount: min(65536, limit + 1 - bytes.count)), !chunk.isEmpty {
            bytes.append(chunk)
            guard bytes.count <= limit else { throw TranscriptImportFailure.invalidFile }
        }
        guard let content = String(data: bytes, encoding: .utf8) else { throw TranscriptImportFailure.invalidFile }
        let title = url.deletingPathExtension().lastPathComponent
        return try Self(request: TranscriptImportRequest(provider: provider, sourceId: nil, title: title, content: content), bridge: bridge)
    }

    func commit(title: String, bridge: CoreBridge) throws -> TranscriptImportResult {
        var confirmed = request
        confirmed.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return try bridge.importTranscript(confirmed)
    }
}

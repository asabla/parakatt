import Foundation
import ParakattCore

struct SlackHuddle: Identifiable, Sendable {
    let id: String
    let title: String

    static func validFileID(_ value: String) -> Bool {
        value.wholeMatch(of: /F[A-Z0-9]{1,63}/) != nil
    }

    /// Extract only the ID. Never open a pasted permalink or retain its query.
    static func fileID(_ reference: String, workspace: String) throws -> String {
        let input = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        if validFileID(input) { return input }
        guard input.utf8.count <= 4096,
              !input.contains(where: { $0.isWhitespace || $0 == "\\" }),
              input.rangeOfCharacter(from: .controlCharacters) == nil,
              let url = URLComponents(string: input), url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.port == nil,
              let host = url.percentEncodedHost?.lowercased(),
              host.wholeMatch(of: /[a-z0-9-]+\.slack\.com/) != nil
        else { throw TranscriptConnectionError.slackReference }

        let parts = url.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard (4...5).contains(parts.count), parts[0].isEmpty,
              validFileID(String(parts[3])) else { throw TranscriptConnectionError.slackReference }
        let owner = String(parts[2])
        switch parts[1] {
        case "docs" where owner == workspace && (parts.count == 4 || parts[4].isEmpty):
            break
        case "files" where owner == workspace || owner.wholeMatch(of: /[UW][A-Z0-9]{1,63}/) != nil:
            break
        default:
            throw TranscriptConnectionError.slackReference
        }
        return String(parts[3])
    }
}

private struct SlackFile: Decodable {
    struct Transcript: Decodable {
        // Require an object. Leave passage validation to the shared preview parser.
        init(from decoder: Decoder) throws {
            _ = try decoder.container(keyedBy: CodingKeys.self)
        }

        private enum CodingKeys: String, CodingKey { case lines }
    }
    let id: String
    let title: String?
    let name: String?
    let huddle_transcription: Transcript?
    let huddle_transcript_file_id: String?

    func linkedID() throws -> String? {
        guard let linked = huddle_transcript_file_id else { return nil }
        guard linked != id, SlackHuddle.validFileID(linked) else { throw TranscriptConnectionError.invalid }
        return linked
    }

    func listedHuddle() throws -> SlackHuddle? {
        let linked = try linkedID()
        guard huddle_transcription != nil || linked != nil else { return nil }
        guard SlackHuddle.validFileID(id) else { throw TranscriptConnectionError.invalid }
        let label = [title, name].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "Slack Huddle"
        return SlackHuddle(id: id, title: label)
    }
}

extension TranscriptWeb {
    func slackSources(_ account: TranscriptAccount, channel: String) async throws -> [SlackHuddle] {
        struct Page: Decodable {
            struct Paging: Decodable {
                let page: Int
                let pages: Int
                let total: Int?
            }
            let ok: Bool
            let files: [SlackFile]?
            let paging: Paging?
        }
        let filter = channel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard filter.isEmpty || filter.wholeMatch(of: /[CGD][A-Z0-9]{1,63}/) != nil else {
            throw TranscriptConnectionError.slackChannel
        }
        try await verify(account, provider: .slack)
        var results: [SlackHuddle] = []
        var seen = Set<String>()
        var remaining = Self.maximum
        var first: Page.Paging?
        for number in 1...20 {
            var url = "https://slack.com/api/files.list?count=100&page=\(number)"
            if !filter.isEmpty { url += "&channel=\(filter)" }
            let data = try await request(url, token: account.token)
            guard data.count <= remaining else { throw TranscriptConnectionError.slackPages }
            remaining -= data.count
            let page = try decode(Page.self, data)
            guard page.ok else { throw TranscriptConnectionError.denied }
            guard let files = page.files, files.count <= 100, let paging = page.paging,
                  paging.page == number, (0...20).contains(paging.pages),
                  paging.pages >= number || (number == 1 && files.isEmpty && paging.pages == 0),
                  !files.isEmpty || paging.pages <= 1 else { throw TranscriptConnectionError.slackPages }
            if let first {
                guard first.pages == paging.pages, first.total == paging.total else {
                    throw TranscriptConnectionError.slackPages
                }
            } else {
                first = paging
            }
            for file in files {
                guard !file.id.isEmpty, seen.insert(file.id).inserted else { throw TranscriptConnectionError.slackPages }
                if let huddle = try file.listedHuddle() { results.append(huddle) }
            }
            if number >= paging.pages {
                guard paging.total == nil || paging.total == seen.count else { throw TranscriptConnectionError.slackPages }
                return results
            }
        }
        throw TranscriptConnectionError.slackPages
    }

    func slackRequest(_ account: TranscriptAccount, fileID: String, title: String = "Slack Huddle") async throws -> TranscriptImportRequest {
        struct Reply: Decodable {
            let ok: Bool
            let file: SlackFile?
        }
        let original = try SlackHuddle.fileID(fileID, workspace: account.workspace)
        try await verify(account, provider: .slack)
        var current = original
        for _ in 0..<2 {
            let data = try await request("https://slack.com/api/files.info?file=\(current)", token: account.token)
            let reply = try decode(Reply.self, data)
            guard reply.ok, let file = reply.file else { throw TranscriptConnectionError.denied }
            guard file.id == current else { throw TranscriptConnectionError.invalid }
            if file.huddle_transcription != nil {
                guard let content = String(data: data, encoding: .utf8) else { throw TranscriptConnectionError.invalid }
                return TranscriptImportRequest(provider: .slack, sourceId: "\(account.workspace)/\(original)",
                                               title: title, content: content)
            }
            guard let linked = try file.linkedID() else { break }
            current = linked
        }
        throw TranscriptConnectionError.missingTranscript
    }
}

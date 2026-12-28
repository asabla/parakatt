import Foundation
import ParakattCore

struct TeamsWorkAccount: Sendable {
    let web: TranscriptWeb
    private let tenant: String
    private let clientID: String
    private var authority: String { "https://login.microsoftonline.com/\(tenant)/oauth2/v2.0" }

    init(web: TranscriptWeb, tenant: String, clientID: String) throws {
        guard let directory = UUID(uuidString: tenant), let client = UUID(uuidString: clientID) else {
            throw TranscriptConnectionError.identifier
        }
        self.web = web
        self.tenant = directory.uuidString.lowercased()
        self.clientID = client.uuidString.lowercased()
    }

    func begin() async throws -> MeetingDeviceCode {
        let data = try await web.request("\(authority)/devicecode", form: [
            "client_id": clientID, "scope": "User.Read OnlineMeetingTranscript.Read.All"
        ])
        let code = try web.decode(MeetingDeviceCode.self, data)
        guard (1...1800).contains(code.expires_in), (1...60).contains(code.interval),
              !code.device_code.isEmpty, (1...32).contains(code.user_code.count),
              code.user_code.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" })
        else { throw TranscriptConnectionError.invalid }
        return code
    }

    func finish(_ code: MeetingDeviceCode) async throws -> TranscriptAccount {
        struct Grant: Decodable {
            let error: String?
            let access_token: String?
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(code.expires_in))
        var delay = code.interval
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .seconds(delay))
            guard ContinuousClock.now < deadline else { break }
            let data = try await web.request("\(authority)/token", form: [
                "client_id": clientID, "device_code": code.device_code,
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code"
            ], poll: true)
            let grant = try web.decode(Grant.self, data)
            switch grant.error {
            case "authorization_pending": continue
            case "slow_down": delay += 5
            case nil:
                guard let token = grant.access_token else { throw TranscriptConnectionError.denied }
                return try await web.identity(.teams, token: token, tenant: tenant)
            default: throw TranscriptConnectionError.expired
            }
        }
        throw TranscriptConnectionError.expired
    }
}

extension TranscriptWeb {
    func identity(_ provider: MeetingProvider, token: String, tenant: String = "") async throws -> TranscriptAccount {
        switch provider {
        case .teams:
            struct User: Decodable {
                let id: String
                let displayName: String?
            }
            guard UUID(uuidString: tenant) != nil else { throw TranscriptConnectionError.identity }
            let data = try await request("https://graph.microsoft.com/v1.0/me?$select=id,displayName", token: token)
            let user = try decode(User.self, data)
            guard !user.id.isEmpty else { throw TranscriptConnectionError.identity }
            return TranscriptAccount(provider: .teams, accountID: user.id, workspace: tenant,
                                     label: user.displayName ?? user.id, token: token)
        case .slack:
            struct Workspace: Decodable {
                let ok: Bool
                let team_id: String?
                let user_id: String?
                let team: String?
                let user: String?
            }
            let data = try await request("https://slack.com/api/auth.test", token: token)
            let workspace = try decode(Workspace.self, data)
            guard workspace.ok, let team = workspace.team_id, let user = workspace.user_id,
                  !team.isEmpty, !user.isEmpty else { throw TranscriptConnectionError.denied }
            return TranscriptAccount(provider: .slack, accountID: user, workspace: team,
                                     label: "\(workspace.team ?? team) · \(workspace.user ?? user)", token: token)
        }
    }

    private func verify(_ account: TranscriptAccount, provider: MeetingProvider) async throws {
        guard account.provider == provider else { throw TranscriptConnectionError.identity }
        let current = try await identity(provider, token: account.token, tenant: account.workspace)
        guard current.accountID == account.accountID, current.workspace == account.workspace else {
            throw TranscriptConnectionError.identity
        }
    }

    private func teamsURL(_ meeting: String) throws -> String {
        try "https://graph.microsoft.com/v1.0/me/onlineMeetings/\(Self.component(meeting))/transcripts"
    }

    func teamsSources(_ account: TranscriptAccount, meeting: String) async throws -> [TeamsTranscript] {
        struct Page: Decodable {
            let value: [TeamsTranscript]
        }
        let url = try teamsURL(meeting)
        try await verify(account, provider: .teams)
        let data = try await request(url, token: account.token)
        let sources = try decode(Page.self, data).value
        guard !sources.isEmpty else { throw TranscriptConnectionError.missingTranscript }
        guard Set(sources.map(\.id)).count == sources.count,
              sources.allSatisfy({ !$0.id.isEmpty }) else { throw TranscriptConnectionError.invalid }
        return sources
    }

    func teamsRequest(_ account: TranscriptAccount, meeting: String, source: TeamsTranscript) async throws -> TranscriptImportRequest {
        let url = try "\(teamsURL(meeting))/\(Self.component(source.id))/content"
        try await verify(account, provider: .teams)
        let data = try await request(url, token: account.token, accept: "text/vtt")
        guard var content = String(data: data, encoding: .utf8) else { throw TranscriptConnectionError.invalid }
        if content.hasPrefix("\u{feff}") { content.removeFirst() }
        return TranscriptImportRequest(provider: .teams, sourceId: "me/\(meeting)/\(source.id)",
                                       title: "Teams meeting", content: content)
    }

    func slackRequest(_ account: TranscriptAccount, fileID: String) async throws -> TranscriptImportRequest {
        struct Reply: Decodable {
            struct File: Decodable {
                struct Transcript: Decodable {}
                let id: String
                let huddle_transcription: Transcript?
                let huddle_transcript_file_id: String?
            }
            let ok: Bool
            let file: File?
        }
        try await verify(account, provider: .slack)
        var current = fileID
        for _ in 0..<2 {
            let url = try "https://slack.com/api/files.info?file=\(Self.component(current))"
            let data = try await request(url, token: account.token)
            let reply = try decode(Reply.self, data)
            guard reply.ok, let file = reply.file else { throw TranscriptConnectionError.denied }
            guard file.id == current else { throw TranscriptConnectionError.invalid }
            if file.huddle_transcription != nil {
                guard let content = String(data: data, encoding: .utf8) else { throw TranscriptConnectionError.invalid }
                return TranscriptImportRequest(provider: .slack, sourceId: "\(account.workspace)/\(fileID)",
                                               title: "Slack Huddle", content: content)
            }
            guard let linked = file.huddle_transcript_file_id, linked != current else { break }
            current = linked
        }
        throw TranscriptConnectionError.missingTranscript
    }
}

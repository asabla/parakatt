import Foundation
import ParakattCore

struct TeamsWorkAccount: Sendable {
    let web: TranscriptWeb
    private let tenant: String
    private let clientID: String
    private let meetingLinks: Bool
    private var authority: String { "https://login.microsoftonline.com/\(tenant)/oauth2/v2.0" }

    init(web: TranscriptWeb, tenant: String, clientID: String, meetingLinks: Bool = false) throws {
        guard let directory = UUID(uuidString: tenant), let client = UUID(uuidString: clientID) else {
            throw TranscriptConnectionError.identifier
        }
        self.web = web
        self.meetingLinks = meetingLinks
        self.tenant = directory.uuidString.lowercased()
        self.clientID = client.uuidString.lowercased()
    }

    func begin() async throws -> MeetingDeviceCode {
        let scopes = "User.Read OnlineMeetingTranscript.Read.All" + (meetingLinks ? " OnlineMeetings.Read" : "")
        let data = try await web.request("\(authority)/devicecode", form: [
            "client_id": clientID, "scope": scopes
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
            let scope: String?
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
                var account = try await web.identity(.teams, token: token, tenant: tenant)
                let granted = grant.scope?.split(separator: " ").contains("OnlineMeetings.Read") ?? true
                account.meetingLinks = meetingLinks && granted
                return account
            default: throw TranscriptConnectionError.expired
            }
        }
        throw TranscriptConnectionError.expired
    }
}

private struct GraphPage<Row: Decodable>: Decodable {
    let value: [Row]
    let next: String?

    enum CodingKeys: String, CodingKey {
        case value
        case next = "@odata.nextLink"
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

    // Keep the cursor opaque. Check the original collection before sending a bearer
    // token, including on responses that point to another otherwise trusted service.
    private func graphPath(_ address: String) throws -> [String] {
        guard address.utf8.count <= 16384, address.hasPrefix("https://graph.microsoft.com/v1.0/"),
              let url = URLComponents(string: address), url.fragment == nil,
              !address.contains(where: { $0.isWhitespace || $0.isNewline })
        else { throw TranscriptConnectionError.invalid }
        return try url.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map { part in
            guard let segment = String(part).removingPercentEncoding, segment != ".", segment != ".."
            else { throw TranscriptConnectionError.invalid }
            return segment
        }
    }

    private func graphRows<Row: Decodable>(_ type: Row.Type, url: String, token: String) async throws -> [Row] {
        let path = try graphPath(url)
        var address = url
        var visited = Set<String>()
        var rows: [Row] = []
        var remaining = Self.maximum
        for _ in 0..<20 {
            guard try graphPath(address) == path, visited.insert(address).inserted else {
                throw TranscriptConnectionError.invalid
            }
            let data = try await request(address, token: token)
            guard data.count <= remaining else { throw TranscriptConnectionError.limit }
            remaining -= data.count
            let page = try decode(GraphPage<Row>.self, data)
            guard page.value.count <= 1000 - rows.count else { throw TranscriptConnectionError.pageLimit }
            rows.append(contentsOf: page.value)
            guard let next = page.next else { return rows }
            address = next
        }
        throw TranscriptConnectionError.pageLimit
    }

    private func lookupURL(_ reference: String, account: TranscriptAccount) throws -> String {
        guard account.meetingLinks == true else { throw TranscriptConnectionError.linksDisabled }
        guard reference.utf8.count <= 4096,
              !reference.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\\" }),
              let link = URLComponents(string: reference), link.scheme?.lowercased() == "https",
              let host = link.host?.lowercased(), ["teams.microsoft.com", "teams.cloud.microsoft"].contains(host),
              link.user == nil, link.password == nil, link.port == nil || link.port == 443,
              link.fragment == nil,
              ["/l/meetup-join/", "/meet/"].contains(where: { link.path.hasPrefix($0) && link.path.count > $0.count })
        else { throw TranscriptConnectionError.invalidLink }

        // Treat the pasted URL as data in a Graph filter. Never navigate to it.
        let escaped = reference.replacingOccurrences(of: "'", with: "''")
        guard let filter = "JoinWebUrl eq '\(escaped)'".addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { throw TranscriptConnectionError.invalidLink }
        return "https://graph.microsoft.com/v1.0/me/onlineMeetings?$filter=\(filter)"
    }

    func teamsMeeting(_ account: TranscriptAccount, reference: String) async throws -> TeamsMeeting {
        struct Match: Decodable {
            let id: String
            let subject: String?
        }
        let input = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        let meeting: Match
        if input.contains("://") {
            let url = try lookupURL(input, account: account)
            try await verify(account, provider: .teams)
            let matches = try await graphRows(Match.self, url: url, token: account.token)
            guard matches.count == 1, let match = matches.first else { throw TranscriptConnectionError.ambiguousMeeting }
            meeting = match
        } else {
            _ = try Self.component(input)
            try await verify(account, provider: .teams)
            meeting = Match(id: input, subject: nil)
        }
        let url = try teamsURL(meeting.id)
        let sources = try await graphRows(TeamsTranscript.self, url: url, token: account.token)
        guard !sources.isEmpty else { throw TranscriptConnectionError.missingTranscript }
        guard Set(sources.map(\.id)).count == sources.count else { throw TranscriptConnectionError.invalid }
        for source in sources { _ = try Self.component(source.id) }
        let subject = meeting.subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return TeamsMeeting(id: meeting.id, title: subject.isEmpty ? "Teams meeting" : subject, transcripts: sources)
    }

    func teamsRequest(_ account: TranscriptAccount, meeting: TeamsMeeting, sourceID: String) async throws -> TranscriptImportRequest {
        guard meeting.transcripts.contains(where: { $0.id == sourceID }) else { throw TranscriptConnectionError.invalid }
        let url = try "\(teamsURL(meeting.id))/\(Self.component(sourceID))/content"
        try await verify(account, provider: .teams)
        let data = try await request(url, token: account.token, accept: "text/vtt")
        guard var content = String(data: data, encoding: .utf8) else { throw TranscriptConnectionError.invalid }
        if content.hasPrefix("\u{feff}") { content.removeFirst() }
        return TranscriptImportRequest(provider: .teams, sourceId: "me/\(meeting.id)/\(sourceID)",
                                       title: meeting.title, content: content)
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

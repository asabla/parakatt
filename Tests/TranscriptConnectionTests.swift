import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ParakattApp

final class TranscriptConnectionTests: XCTestCase {
    private static let tenant = "01234567-89ab-cdef-0123-456789abcdef"

    func testTeamsDeviceLoginAndExplicitTranscriptSelection() async throws {
        let web = TranscriptWeb { request in
            let url = try XCTUnwrap(request.url)
            let form = String(decoding: request.httpBody ?? Data(), as: UTF8.self).removingPercentEncoding
            if url.host == "login.microsoftonline.com" {
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                XCTAssertEqual(request.httpMethod, "POST")
                if url.path.hasSuffix("/devicecode") {
                    XCTAssertEqual(form?.split(separator: "&").last, "scope=User.Read OnlineMeetingTranscript.Read.All")
                    XCTAssertFalse(form?.contains("offline_access") == true)
                    return .init(status: 200, body: Data(#"{"user_code":"TEST","device_code":"a+b","interval":1,"expires_in":30}"#.utf8))
                }
                XCTAssertTrue(form?.contains("device_code=a+b") == true)
                return .init(status: 200, body: Data(#"{"access_token":"synthetic"}"#.utf8))
            }
            XCTAssertEqual(url.host, "graph.microsoft.com")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
            if url.path == "/v1.0/me" {
                return .init(status: 200, body: Data(#"{"id":"user","displayName":"Alex"}"#.utf8))
            }
            if url.path.hasSuffix("/transcripts") {
                return .init(status: 200, body: Data(#"{"value":[{"id":"first"},{"id":"second"}]}"#.utf8))
            }
            XCTAssertTrue(url.absoluteString.contains("/onlineMeetings/a%2Fb/transcripts/second/content"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/vtt")
            return .init(status: 200, body: Data("\u{feff}WEBVTT".utf8))
        }
        let signIn = try TeamsWorkAccount(web: web, tenant: Self.tenant, clientID: Self.tenant)
        let code = try await signIn.begin()
        let account = try await signIn.finish(code)
        let list = try await web.teamsMeeting(account, reference: "a/b")
        let reviewed = try await web.teamsRequest(account, meeting: list, sourceID: XCTUnwrap(list.transcripts.last).id)
        XCTAssertEqual(reviewed.content, "WEBVTT")
        XCTAssertEqual(reviewed.sourceId, "me/a/b/second")
        XCTAssertThrowsError(try TeamsWorkAccount(web: web, tenant: "../authority", clientID: Self.tenant))
    }

    private static let graphAccount = TranscriptAccount(
        provider: .teams, accountID: "user", workspace: tenant, label: "Alex", token: "synthetic"
    )

    func testTeamsFollowsOpaqueCursorsAndListsOnlyMetadata() async throws {
        let next = "https://graph.microsoft.com/v1.0/me/onlineMeetings/a-b%2Fc/transcripts?$skiptoken=A%2BB%3D"
        let web = TranscriptWeb { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
            if url.path == "/v1.0/me" {
                return .init(status: 200, body: Data(#"{"id":"user"}"#.utf8))
            }
            if url.absoluteString == next {
                return .init(status: 200, body: Data(#"{"value":[{"id":"second","createdDateTime":"2026-03-08T10:00:00Z"}]}"#.utf8))
            }
            XCTAssertNil(url.query)
            XCTAssertTrue(url.path.hasSuffix("/transcripts"))
            let page: [String: Any] = ["value": [["id": "first"]], "@odata.nextLink": next]
            return .init(status: 200, body: try JSONSerialization.data(withJSONObject: page))
        }
        let rows = try await web.teamsMeeting(Self.graphAccount, reference: "a-b/c").transcripts
        XCTAssertEqual(rows.map(\.id), ["first", "second"])
        XCTAssertEqual(rows.last?.createdDateTime, "2026-03-08T10:00:00Z")
    }

    func testTeamsRejectsCursorsOutsideTheSelectedCollectionAndCycles() async throws {
        let initial = "https://graph.microsoft.com/v1.0/me/onlineMeetings/M/transcripts"
        for next in [
            initial, initial + "?page=2#fragment", initial + "/extra",
            "https://slack.com/v1.0/me/onlineMeetings/M/transcripts",
            "https://graph.microsoft.com/v1.0/me/onlineMeetings/N/transcripts",
            "https://graph.microsoft.com:444/v1.0/me/onlineMeetings/M/transcripts",
            "https://graph.microsoft.com/v1.0/me/messages"
        ] {
            let web = TranscriptWeb { request in
                let url = try XCTUnwrap(request.url)
                if url.path == "/v1.0/me" {
                    return .init(status: 200, body: Data(#"{"id":"user"}"#.utf8))
                }
                XCTAssertEqual(url.absoluteString, initial)
                let page: [String: Any] = ["value": [["id": "first"]], "@odata.nextLink": next]
                return .init(status: 200, body: try JSONSerialization.data(withJSONObject: page))
            }
            do {
                _ = try await web.teamsMeeting(Self.graphAccount, reference: "M")
                XCTFail("Partial list accepted")
            } catch TranscriptConnectionError.invalid {}
        }
    }

    func testTeamsFailsClosedOnDuplicateOrExcessiveResults() async throws {
        for count in [2, 1001] {
            let web = TranscriptWeb { request in
                if request.url?.path == "/v1.0/me" {
                    return .init(status: 200, body: Data(#"{"id":"user"}"#.utf8))
                }
                let rows = Array(repeating: ["id": "same"], count: count)
                return .init(status: 200, body: try JSONSerialization.data(withJSONObject: ["value": rows]))
            }
            do {
                _ = try await web.teamsMeeting(Self.graphAccount, reference: "M")
                XCTFail("Invalid list accepted")
            } catch TranscriptConnectionError.invalid where count == 2 {
            } catch TranscriptConnectionError.pageLimit where count == 1001 {}
        }
    }

    func testOptInResolvesOneJoinLinkAndImportsOnlySelectedContent() async throws {
        let link = "https://teams.microsoft.com/l/meetup-join/a'b%2Fc/0?context=%7Babc%7D&hint=a+b"
        let web = TranscriptWeb { request in
            let url = try XCTUnwrap(request.url)
            if url.host == "login.microsoftonline.com" {
                if url.path.hasSuffix("/devicecode") {
                    let form = String(decoding: request.httpBody ?? Data(), as: UTF8.self).removingPercentEncoding
                    XCTAssertEqual(form?.split(separator: "&").last, "scope=User.Read OnlineMeetingTranscript.Read.All OnlineMeetings.Read")
                    return .init(status: 200, body: Data(#"{"user_code":"TEST","device_code":"x","interval":1,"expires_in":30}"#.utf8))
                }
                return .init(status: 200, body: Data(#"{"access_token":"synthetic","scope":"OnlineMeetings.Read OnlineMeetingTranscript.Read.All User.Read"}"#.utf8))
            }
            XCTAssertEqual(url.host, "graph.microsoft.com")
            switch url.path {
            case "/v1.0/me":
                return .init(status: 200, body: Data(#"{"id":"user"}"#.utf8))
            case "/v1.0/me/onlineMeetings":
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                XCTAssertEqual(query, [URLQueryItem(name: "$filter", value: "JoinWebUrl eq '\(link.replacingOccurrences(of: "'", with: "''"))'")])
                XCTAssertTrue(url.absoluteString.contains("%2B"))
                return .init(status: 200, body: Data(#"{"value":[{"id":"M","subject":"Project review"}]}"#.utf8))
            case "/v1.0/me/onlineMeetings/M/transcripts":
                if url.query == nil {
                    return .init(status: 200, body: Data(#"{"value":[{"id":"first"}],"@odata.nextLink":"https://graph.microsoft.com/v1.0/me/onlineMeetings/M/transcripts?$skiptoken=abc"}"#.utf8))
                }
                return .init(status: 200, body: Data(#"{"value":[{"id":"second"}]}"#.utf8))
            case "/v1.0/me/onlineMeetings/M/transcripts/second/content":
                return .init(status: 200, body: Data("WEBVTT".utf8))
            default:
                XCTFail("Unexpected request")
                throw TranscriptConnectionError.invalid
            }
        }
        let signIn = try TeamsWorkAccount(web: web, tenant: Self.tenant, clientID: Self.tenant, meetingLinks: true)
        let account = try await signIn.finish(signIn.begin())
        XCTAssertEqual(account.meetingLinks, true)
        let meeting = try await web.teamsMeeting(account, reference: link)
        XCTAssertEqual(meeting.title, "Project review")
        XCTAssertEqual(meeting.transcripts.map(\.id), ["first", "second"])
        do {
            _ = try await web.teamsRequest(account, meeting: meeting, sourceID: "missing")
            XCTFail("Unlisted transcript was accepted")
        } catch TranscriptConnectionError.invalid {}
        let request = try await web.teamsRequest(account, meeting: meeting, sourceID: "second")
        XCTAssertEqual(request.sourceId, "me/M/second")
        XCTAssertEqual(request.title, meeting.title)
    }

    func testSavedAccountsDefaultToIDOnlyAndInvalidLinksNeverLeaveTheDevice() async throws {
        let web = TranscriptWeb { _ in
            XCTFail("Invalid reference sent to provider")
            throw TranscriptConnectionError.network
        }
        let raw = String(decoding: try JSONEncoder().encode(Self.graphAccount), as: UTF8.self)
        let store = TranscriptAccountStore(read: { _ in raw }, write: { _, _ in false })
        var account = try XCTUnwrap(store.load(.teams))
        do {
            _ = try await web.teamsMeeting(account, reference: "https://teams.microsoft.com/meet/123")
            XCTFail("Optional permission used without opt-in")
        } catch TranscriptConnectionError.linksDisabled {}
        account.meetingLinks = true
        for link in [
            "https://teams.microsoft.com.evil.example/meet/123", "http://teams.microsoft.com/meet/123",
            "https://name@teams.microsoft.com/meet/123", "https://teams.microsoft.com:8443/meet/123",
            "https://teams.microsoft.com/l/chat/123", "https://teams.microsoft.com/meet/123#fragment"
        ] {
            do {
                _ = try await web.teamsMeeting(account, reference: link)
                XCTFail("Unrecognized meeting link accepted")
            } catch TranscriptConnectionError.invalidLink {}
        }
    }

    func testTeamsPageLimitNeverReturnsTheFirstTwentyPages() async throws {
        let web = TranscriptWeb { request in
            let url = try XCTUnwrap(request.url)
            if url.path == "/v1.0/me" {
                return .init(status: 200, body: Data(#"{"id":"user"}"#.utf8))
            }
            let number = Int(url.query?.dropFirst("page=".count) ?? "") ?? 1
            XCTAssertLessThanOrEqual(number, 20)
            let next = "https://graph.microsoft.com/v1.0/me/onlineMeetings/M/transcripts?page=\(number + 1)"
            let page: [String: Any] = ["value": [["id": String(number)]], "@odata.nextLink": next]
            return .init(status: 200, body: try JSONSerialization.data(withJSONObject: page))
        }
        do {
            _ = try await web.teamsMeeting(Self.graphAccount, reference: "M")
            XCTFail("Truncated list accepted")
        } catch TranscriptConnectionError.pageLimit {}
    }

    func testTeamsLookupRequiresPermissionInTheReturnedGrantWhenProvided() async throws {
        let web = TranscriptWeb { request in
            if request.url?.path.hasSuffix("/token") == true {
                return .init(status: 200, body: Data(#"{"access_token":"synthetic","scope":"User.Read OnlineMeetingTranscript.Read.All"}"#.utf8))
            }
            XCTAssertEqual(request.url?.path, "/v1.0/me")
            return .init(status: 200, body: Data(#"{"id":"user"}"#.utf8))
        }
        let signIn = try TeamsWorkAccount(web: web, tenant: Self.tenant, clientID: Self.tenant, meetingLinks: true)
        let challenge = MeetingDeviceCode(user_code: "TEST", device_code: "fixture", expires_in: 30, interval: 1)
        let account = try await signIn.finish(challenge)
        XCTAssertEqual(account.meetingLinks, false)
        do {
            _ = try await web.teamsMeeting(account, reference: "https://teams.microsoft.com/meet/123")
            XCTFail("Link accepted without meeting metadata permission")
        } catch TranscriptConnectionError.linksDisabled {}
    }

    func testMultipleMatchesAcrossPagesNeverSelectAMeeting() async throws {
        var account = Self.graphAccount
        account.meetingLinks = true
        let web = TranscriptWeb { request in
            let url = try XCTUnwrap(request.url)
            if url.path == "/v1.0/me" {
                return .init(status: 200, body: Data(#"{"id":"user"}"#.utf8))
            }
            XCTAssertEqual(url.path, "/v1.0/me/onlineMeetings")
            if url.query == "page=2" {
                return .init(status: 200, body: Data(#"{"value":[{"id":"B"}]}"#.utf8))
            }
            return .init(status: 200, body: Data(#"{"value":[{"id":"A"}],"@odata.nextLink":"https://graph.microsoft.com/v1.0/me/onlineMeetings?page=2"}"#.utf8))
        }
        do {
            _ = try await web.teamsMeeting(account, reference: "https://teams.cloud.microsoft/meet/123?p=code")
            XCTFail("Ambiguous link accepted")
        } catch TranscriptConnectionError.ambiguousMeeting {}
    }

    private static let slackAccount = TranscriptAccount(
        provider: .slack, accountID: "U1", workspace: "T1", label: "Work", token: "synthetic"
    )

    func testSlackReferenceFixtures() throws {
        struct Example: Decodable {
            let input: String
            let id: String?
        }
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/slack-references.json")
        for example in try JSONDecoder().decode([Example].self, from: Data(contentsOf: file)) {
            if let expected = example.id {
                XCTAssertEqual(try SlackHuddle.fileID(example.input, workspace: "T1"), expected)
            } else {
                XCTAssertThrowsError(try SlackHuddle.fileID(example.input, workspace: "T1"), example.input)
            }
        }
    }

    private static func slackListing(_ pages: [String]) -> TranscriptWeb {
        TranscriptWeb { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.host, "slack.com")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
            if url.path == "/api/auth.test" {
                return .init(status: 200, body: Data(#"{"ok":true,"team_id":"T1","user_id":"U1"}"#.utf8))
            }
            XCTAssertEqual(url.path, "/api/files.list")
            let index = try XCTUnwrap(pages.indices.first { url.query == "count=100&page=\($0 + 1)&channel=C1" })
            return .init(status: 200, body: Data(pages[index].utf8))
        }
    }

    func testSlackListsAdvertisedHuddlesAcrossPagesWithoutReadingOtherFiles() async throws {
        let web = Self.slackListing([
            #"{"ok":true,"paging":{"page":1,"pages":2,"total":3},"files":[{"id":"F0","title":"Notes"},{"id":"F1","title":"Review","huddle_transcript_file_id":"F2"}]}"#,
            #"{"ok":true,"paging":{"page":2,"pages":2,"total":3},"files":[{"id":"F3","name":"Review","huddle_transcription":{}}]}"#
        ])
        let sources = try await web.slackSources(Self.slackAccount, channel: " C1 ")
        XCTAssertEqual(sources.map(\.id), ["F1", "F3"])
        XCTAssertEqual(sources.map(\.title), ["Review", "Review"])
    }

    func testSlackRejectsIncompleteListingsAndBrokenReferences() async throws {
        let first = #"{"ok":true,"paging":{"page":1,"pages":2,"total":2},"files":[{"id":"F1","huddle_transcription":{}}]}"#
        for pages in [
            [first, first],
            [first, #"{"ok":true,"paging":{"page":2,"pages":2,"total":2},"files":[{"id":"F1"}]}"#],
            [first, #"{"ok":true,"paging":{"page":2,"pages":3,"total":3},"files":[{"id":"F2"}]}"#],
            [first, #"{"ok":false,"error":"private"}"#],
            [#"{"ok":true,"files":[]}"#],
            [#"{"ok":true,"paging":{"page":1,"pages":21},"files":[{"id":"F1"}]}"#],
            [#"{"ok":true,"paging":{"page":1,"pages":1,"total":2},"files":[{"id":"F1"}]}"#],
            [#"{"ok":true,"paging":{"page":1,"pages":1},"files":[{"id":"F1","huddle_transcript_file_id":"F1"}]}"#]
        ] {
            do {
                _ = try await Self.slackListing(pages).slackSources(Self.slackAccount, channel: "C1")
                XCTFail("Partial or invalid listing accepted")
            } catch let error as TranscriptConnectionError {
                XCTAssertFalse(error.localizedDescription.contains("private"))
            }
        }
    }

    func testSlackInvalidInputNeverSendsCredentials() async throws {
        let web = TranscriptWeb { _ in
            XCTFail("No network request expected")
            throw TranscriptConnectionError.invalid
        }
        do {
            _ = try await web.slackRequest(Self.slackAccount, fileID: "https://work.slack.com/docs/T2/F1")
            XCTFail("Different workspace accepted")
        } catch TranscriptConnectionError.slackReference {}
        do {
            _ = try await web.slackSources(Self.slackAccount, channel: "C1&page=2")
            XCTFail("Invalid channel accepted")
        } catch TranscriptConnectionError.slackChannel {}
    }

    func testSlackOnlyReadsTheSelectedFileAndOneLinkedTranscript() async throws {
        for second in [
            #"{"id":"F3","huddle_transcription":{}}"#,
            #"{"id":"F2","huddle_transcript_file_id":"F3"}"#,
            #"{"id":"F2","title":"AI notes"}"#
        ] {
            let web = TranscriptWeb { request in
                let url = try XCTUnwrap(request.url)
                if url.path == "/api/auth.test" {
                    return .init(status: 200, body: Data(#"{"ok":true,"team_id":"T1","user_id":"U1"}"#.utf8))
                }
                XCTAssertEqual(url.path, "/api/files.info")
                if url.query == "file=F1" {
                    return .init(status: 200, body: Data(#"{"ok":true,"file":{"id":"F1","huddle_transcript_file_id":"F2"}}"#.utf8))
                }
                XCTAssertEqual(url.query, "file=F2")
                return .init(status: 200, body: Data(#"{"ok":true,"file":\#(second)}"#.utf8))
            }
            do {
                _ = try await web.slackRequest(Self.slackAccount, fileID: "F1")
                XCTFail("Unexpected file accepted")
            } catch TranscriptConnectionError.missingTranscript {
            } catch TranscriptConnectionError.invalid {}
        }
    }

    func testSlackFollowsOneFileReferenceAndChecksWorkspaceFirst() async throws {
        let web = TranscriptWeb { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.host, "slack.com")
            XCTAssertFalse(url.absoluteString.contains("synthetic"))
            switch url.path {
            case "/api/auth.test":
                return .init(status: 200, body: Data(#"{"ok":true,"team_id":"T1","user_id":"U1"}"#.utf8))
            case "/api/files.info" where url.query == "file=F1":
                return .init(status: 200, body: Data(#"{"ok":true,"file":{"id":"F1","huddle_transcript_file_id":"F2"}}"#.utf8))
            case "/api/files.info" where url.query == "file=F2":
                return .init(status: 200, body: Data(#"{"ok":true,"file":{"id":"F2","huddle_transcription":{"lines":[{"text":"Hello"}]}}}"#.utf8))
            default:
                XCTFail("Unexpected request")
                throw TranscriptConnectionError.invalid
            }
        }
        let account = try await web.identity(.slack, token: "synthetic")
        let request = try await web.slackRequest(account, fileID: "F1")
        XCTAssertEqual(request.sourceId, "T1/F1")
        XCTAssertTrue(request.content.contains("Hello"))
        let link = "https://work.slack.com/docs/T1/F1?private=true"
        let linked = try await web.slackRequest(account, fileID: link, title: "Weekly review")
        XCTAssertEqual(linked.sourceId, request.sourceId)
        XCTAssertEqual(linked.title, "Weekly review")
        XCTAssertEqual(linked.content, request.content)
        let other = TranscriptAccount(provider: .slack, accountID: "U1", workspace: "T2", label: "Other", token: "synthetic")
        do {
            _ = try await web.slackRequest(other, fileID: "F1")
            XCTFail("Wrong workspace accepted")
        } catch TranscriptConnectionError.identity {}
    }

    func testDisallowedDestinationsAndErrorsDoNotExposeResponses() async throws {
        let web = TranscriptWeb { request in
            XCTAssertEqual(request.url?.host, "slack.com")
            return .init(status: 403, body: Data("private provider response".utf8))
        }
        for destination in ["http://slack.com", "https://slack.com.example.org", "https://slack.com@other.example", "https://slack.com:8080"] {
            do {
                _ = try await web.request(destination, token: "synthetic")
                XCTFail("Unsupported URL accepted")
            } catch TranscriptConnectionError.identifier {}
        }
        do {
            _ = try await web.identity(.slack, token: "synthetic")
            XCTFail("Access should be denied")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("private provider response"))
        }
        let oversized = TranscriptWeb { _ in .init(status: 200, body: Data(count: TranscriptWeb.maximum + 1)) }
        do {
            _ = try await oversized.identity(.slack, token: "synthetic")
            XCTFail("Oversized response accepted")
        } catch TranscriptConnectionError.limit {}
    }

    func testCredentialStoreRejectsCrossProviderReadsAndFailedWrites() throws {
        let account = TranscriptAccount(provider: .slack, accountID: "U1", workspace: "T1", label: "Work", token: "synthetic")
        let raw = String(decoding: try JSONEncoder().encode(account), as: UTF8.self)
        let store = TranscriptAccountStore(read: { _ in raw }, write: { _, _ in false })
        XCTAssertEqual(try store.load(.slack)?.workspace, "T1")
        XCTAssertThrowsError(try store.load(.teams))
        XCTAssertThrowsError(try store.save(account))
        XCTAssertThrowsError(try store.remove(.slack))
    }
}

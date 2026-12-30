import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum TranscriptConnectionError: LocalizedError {
    case identifier, denied, expired, identity, network, invalid, limit, keychain, missingTranscript, throttled
    case slackReference, slackChannel, slackPages
    case pageLimit, linksDisabled, invalidLink, ambiguousMeeting

    var errorDescription: String? {
        switch self {
        case .slackReference: "Enter a Slack file or canvas link from this workspace, or its file ID."
        case .slackChannel: "Enter a Slack channel ID or leave the filter blank."
        case .slackPages: "Cannot list all Slack files. Narrow by channel or use a file link or ID."
        case .identifier: "Check the account and source IDs."
        case .linksDisabled: "Use a Graph meeting ID or reconnect with meeting link lookup enabled."
        case .invalidLink: "Enter a Microsoft Teams work meeting link or Graph meeting ID."
        case .ambiguousMeeting: "No unique accessible meeting matched this link. Check the link and account or use a Graph meeting ID."
        case .denied: "Access denied. Check the approved permissions and meeting or workspace access."
        case .expired: "Sign-in expired or was declined. Disconnect and sign in again."
        case .identity: "The service returned a different account. Disconnect and verify your work account."
        case .network: "Could not reach the service. Check your connection and try again."
        case .invalid: "The service returned an unexpected response."
        case .limit: "The response exceeds the 8 MiB limit."
        case .pageLimit: "Too many results to list safely. Choose a more specific meeting or import a transcript file."
        case .keychain: "Cannot access macOS Keychain. Unlock it and try again."
        case .missingTranscript: "No accessible transcript was found. A summary alone cannot be imported."
        case .throttled: "The service is busy. Wait before trying again."
        }
    }
}

enum MeetingProvider: String, Codable, CaseIterable, Sendable {
    case teams = "Teams"
    case slack = "Slack"
}

struct TranscriptAccount: Codable, Sendable {
    let provider: MeetingProvider
    let accountID: String
    let workspace: String
    let label: String
    let token: String
    // Accounts saved before link lookup was available keep ID-only access.
    var meetingLinks: Bool?
}

struct TeamsMeeting: Sendable {
    let id: String
    let title: String
    let transcripts: [TeamsTranscript]
}

struct MeetingDeviceCode: Decodable, Sendable {
    let user_code: String
    let device_code: String
    let expires_in: Int
    let interval: Int
}

struct TeamsTranscript: Decodable, Identifiable, Sendable {
    let id: String
    let createdDateTime: String?
}

/// Use an ephemeral session, bounded reads and fixed service hosts. Reject every
/// redirect, including a redirect to another approved service.
struct TranscriptWeb: Sendable {
    struct Response: Sendable {
        let status: Int
        let body: Data
    }
    let send: @Sendable (URLRequest) async throws -> Response

    func request(_ url: String, token: String? = nil, form: [String: String]? = nil,
                 accept: String = "application/json", poll: Bool = false) async throws -> Data {
        guard let destination = URL(string: url), destination.scheme == "https",
              destination.user == nil, destination.password == nil, destination.port == nil,
              let host = destination.host,
              (form != nil && token == nil && host == "login.microsoftonline.com") ||
              (form == nil && token != nil && ["graph.microsoft.com", "slack.com"].contains(host))
        else { throw TranscriptConnectionError.identifier }
        var request = URLRequest(url: destination, timeoutInterval: 30)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let token {
            guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw TranscriptConnectionError.denied
            }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let form {
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let fields = try form.sorted { $0.key < $1.key }.map { key, value in
                try "\(key)=\(Self.component(value))"
            }
            request.httpBody = Data(fields.joined(separator: "&").utf8)
        }
        try Task.checkCancellation()
        let response: Response
        do { response = try await send(request) }
        catch is CancellationError { throw CancellationError() }
        catch let failure as TranscriptConnectionError { throw failure }
        catch { throw TranscriptConnectionError.network }
        try Task.checkCancellation()
        guard response.body.count <= Self.maximum else { throw TranscriptConnectionError.limit }
        switch response.status {
        case 200: return response.body
        case 400 where poll: return response.body
        case 401: throw TranscriptConnectionError.expired
        case 403: throw TranscriptConnectionError.denied
        case 404: throw TranscriptConnectionError.missingTranscript
        case 429, 503: throw TranscriptConnectionError.throttled
        default: throw TranscriptConnectionError.invalid
        }
    }

    static let maximum = 8 * 1024 * 1024

    static func component(_ value: String) throws -> String {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.utf8.count <= 4096, value != ".", value != "..",
              !value.contains("://"), value.rangeOfCharacter(from: .controlCharacters) == nil,
              let encoded = value.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { throw TranscriptConnectionError.identifier }
        return encoded
    }

    func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        guard let value = try? JSONDecoder().decode(type, from: data) else { throw TranscriptConnectionError.invalid }
        return value
    }
}

#if os(macOS)
private final class BlockTranscriptRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension TranscriptWeb {
    static let live = Self { request in
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: BlockTranscriptRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw TranscriptConnectionError.invalid }
        guard response.expectedContentLength <= Int64(TranscriptWeb.maximum) else { throw TranscriptConnectionError.limit }
        var data = Data()
        for try await byte in bytes {
            guard data.count < TranscriptWeb.maximum else { throw TranscriptConnectionError.limit }
            data.append(byte)
        }
        return Response(status: http.statusCode, body: data)
    }
}
#endif

/// Keep one explicitly selected account per service. Tokens never go into
/// preferences, transcript origins or the import preview.
struct TranscriptAccountStore: Sendable {
    let read: @Sendable (String) throws -> String?
    let write: @Sendable (String, String) -> Bool

    private func key(_ provider: MeetingProvider) -> String { "meeting-import-v1-\(provider.rawValue)" }

    func load(_ provider: MeetingProvider) throws -> TranscriptAccount? {
        guard let raw = try read(key(provider)) else { return nil }
        guard let account = try? JSONDecoder().decode(TranscriptAccount.self, from: Data(raw.utf8)),
              account.provider == provider, !account.accountID.isEmpty, !account.workspace.isEmpty,
              !account.token.isEmpty else { throw TranscriptConnectionError.keychain }
        return account
    }

    func save(_ account: TranscriptAccount) throws {
        let value = String(decoding: try JSONEncoder().encode(account), as: UTF8.self)
        guard write(key(account.provider), value) else { throw TranscriptConnectionError.keychain }
    }

    func remove(_ provider: MeetingProvider) throws {
        guard write(key(provider), "") else { throw TranscriptConnectionError.keychain }
    }
}

import SwiftUI
import ParakattCore

struct TranscriptConnectionView: View {
    @EnvironmentObject private var appState: AppState
    let provider: MeetingProvider
    let prepared: (TranscriptPreview) -> Void

    @State private var account: TranscriptAccount?
    @State private var tenant = ""
    @State private var clientID = ""
    @State private var slackToken = ""
    @State private var sourceID = ""
    @State private var prompt: String?
    @State private var sources: [TeamsTranscript] = []
    @State private var chosen: String?
    @State private var problem: String?
    @State private var work: Task<Void, Never>?
    @State private var loaded = false

    nonisolated private static let store = TranscriptAccountStore(read: { key in
        do { return try KeychainService.read(key) }
        catch { throw TranscriptConnectionError.keychain }
    }, write: { key, value in KeychainService.set(value, forKey: key) })

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let prompt {
                Text("Sign in with your work account using this code")
                Text(prompt).font(.title.monospaced()).textSelection(.enabled)
                if let url = URL(string: "https://microsoft.com/devicelogin") {
                    Link("Open Microsoft device sign-in", destination: url)
                }
                Text("Keep the code private. Verify the app and permissions before approving.")
                    .foregroundStyle(.secondary)
            } else if let account {
                connected(account).disabled(work != nil)
            } else if loaded {
                connectionForm.disabled(work != nil)
            } else if work == nil {
                Button("Retry Keychain", action: load)
            }
            if work != nil {
                HStack { ProgressView().controlSize(.small); Text("Working…").foregroundStyle(.secondary) }
            }
            if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear(perform: load)
        .onDisappear { work?.cancel(); slackToken = ""; prompt = nil }
    }

    @ViewBuilder private var connectionForm: some View {
        if provider == .teams {
            Text("Connect a Microsoft work account").font(.headline)
            Text("OnlineMeetingTranscript.Read.All allows reading meeting transcripts your account can access. User.Read verifies the signed-in account. Administrator approval may be required.")
            TextField("Directory (tenant) ID", text: $tenant)
            TextField("Application (client) ID", text: $clientID)
            Button("Sign in with Microsoft…") {
                run {
                    let signIn = try TeamsWorkAccount(web: .live, tenant: tenant, clientID: clientID)
                    let challenge = try await signIn.begin()
                    prompt = challenge.user_code
                    try await connect(signIn.finish(challenge))
                }
            }.disabled(tenant.isEmpty || clientID.isEmpty)
        } else {
            Text("Connect a Slack workspace").font(.headline)
            Text("Use an approved app token with files:read. Parakatt verifies the workspace and account with auth.test and reads only the Huddle file you select and its linked transcript.")
            SecureField("Slack app token", text: $slackToken)
            Button("Verify and connect") {
                let token = slackToken
                slackToken = ""
                run { try await connect(TranscriptWeb.live.identity(.slack, token: token)) }
            }.disabled(slackToken.isEmpty)
        }
        Text("The access token is stored in macOS Keychain. No chat, calendar or write permissions are requested. Disconnect to remove the local credential.")
            .font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private func connected(_ account: TranscriptAccount) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(account.label).font(.headline)
                Text("\(account.workspace) · \(account.accountID)").font(.caption).textSelection(.enabled)
            }
            Spacer()
            Button("Disconnect") {
                let service = provider
                run {
                    try await Task.detached { try Self.store.remove(service) }.value
                    self.account = nil
                    sourceID = ""
                    sources = []
                    chosen = nil
                }
            }
        }
        if provider == .teams {
            TextField("Microsoft Graph meeting ID", text: $sourceID)
                .onChange(of: sourceID) { sources = []; chosen = nil }
            Button("Find transcripts") {
                run {
                    sources = []
                    chosen = nil
                    sources = try await TranscriptWeb.live.teamsSources(account, meeting: sourceID)
                }
            }.disabled(sourceID.isEmpty)
            if !sources.isEmpty {
                Picker("Transcript", selection: $chosen) {
                    Text("Select a transcript").tag(nil as String?)
                    ForEach(sources) { source in
                        Text("\(source.createdDateTime ?? "Transcript") · \(source.id)").tag(Optional(source.id))
                    }
                }
                Button("Preview transcript") {
                    guard let source = sources.first(where: { $0.id == chosen }) else { return }
                    run { try await review(TranscriptWeb.live.teamsRequest(account, meeting: sourceID, source: source)) }
                }.disabled(chosen == nil)
            }
        } else {
            TextField("Slack Huddle file or canvas ID", text: $sourceID)
            Button("Preview Huddle") {
                run { try await review(TranscriptWeb.live.slackRequest(account, fileID: sourceID)) }
            }.disabled(sourceID.isEmpty)
        }
    }

    private func load() {
        let service = provider
        run {
            let saved = try await Task.detached { try Self.store.load(service) }.value
            try Task.checkCancellation()
            account = saved
            loaded = true
        }
    }

    private func connect(_ verified: TranscriptAccount) async throws {
        try Task.checkCancellation()
        try await Task.detached { try Self.store.save(verified) }.value
        account = verified
    }

    private func review(_ request: TranscriptImportRequest) async throws {
        let preview = try await appState.withHistoryBridge { try TranscriptPreview(request: request, bridge: $0) }
        try Task.checkCancellation()
        prepared(preview)
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        problem = nil
        work = Task {
            defer { work = nil; prompt = nil }
            do { try await operation() }
            catch is CancellationError { return }
            catch { problem = error.localizedDescription }
        }
    }
}

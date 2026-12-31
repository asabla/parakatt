import SwiftUI
import ParakattCore

struct TranscriptConnectionView: View {
    @EnvironmentObject private var appState: AppState
    let provider: MeetingProvider
    let prepared: (TranscriptPreview) -> Void

    @State private var account: TranscriptAccount?
    @State private var tenant = ""
    @State private var clientID = ""
    @State private var channel = ""
    @State private var huddles: [SlackHuddle]?
    @State private var slackToken = ""
    @State private var sourceID = ""
    @State private var prompt: String?
    @State private var meetingLinks = false
    @State private var meeting: TeamsMeeting?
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
            Toggle("Look up Teams meeting links", isOn: $meetingLinks)
            Text("Optional OnlineMeetings.Read lets Parakatt look up meeting details for a pasted link. Leave it off to use Graph meeting IDs.")
                .font(.caption).foregroundStyle(.secondary)
            TextField("Directory (tenant) ID", text: $tenant)
            TextField("Application (client) ID", text: $clientID)
            Button("Sign in with Microsoft…") {
                run {
                    let signIn = try TeamsWorkAccount(web: .live, tenant: tenant, clientID: clientID, meetingLinks: meetingLinks)
                    let challenge = try await signIn.begin()
                    prompt = challenge.user_code
                    try await connect(signIn.finish(challenge))
                }
            }.disabled(tenant.isEmpty || clientID.isEmpty)
        } else {
            Text("Connect a Slack workspace").font(.headline)
            Text("Use an approved app token with files:read. Parakatt verifies the workspace and account with auth.test before listing files or reading a selected Huddle and its linked transcript.")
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
                    channel = ""
                    huddles = nil
                    sourceID = ""
                    meeting = nil
                    meetingLinks = false
                    chosen = nil
                }
            }
        }
        if provider == .teams {
            TextField(account.meetingLinks == true ? "Teams meeting link or Graph meeting ID" : "Microsoft Graph meeting ID",
                      text: $sourceID)
                .onChange(of: sourceID) { meeting = nil; chosen = nil; problem = nil }
            if account.meetingLinks != true {
                Text("To use meeting links, disconnect and sign in with link lookup enabled.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("Find transcripts") {
                run {
                    meeting = nil
                    chosen = nil
                    meeting = try await TranscriptWeb.live.teamsMeeting(account, reference: sourceID)
                }
            }.disabled(sourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let meeting {
                Text(meeting.title).font(.headline).lineLimit(1)
                Picker("Transcript", selection: $chosen) {
                    Text("Select a transcript (\(meeting.transcripts.count) available)").tag(nil as String?)
                    ForEach(meeting.transcripts) { source in
                        Text("\(source.createdDateTime ?? "Transcript") · \(source.id)").tag(Optional(source.id))
                    }
                }
                Button("Preview transcript") {
                    guard let chosen else { return }
                    run { try await review(TranscriptWeb.live.teamsRequest(account, meeting: meeting, sourceID: chosen)) }
                }.disabled(chosen == nil)
            }
        } else {
            slackPicker(account)
        }
    }

    @ViewBuilder private func slackPicker(_ account: TranscriptAccount) -> some View {
        TextField("Slack file or canvas link or ID", text: $sourceID)
            .onChange(of: sourceID) { problem = nil }
        HStack {
            TextField("Channel ID (optional)", text: $channel)
                .onChange(of: channel) { huddles = nil; sourceID = ""; problem = nil }
            Button("Find Huddle transcripts") {
                run {
                    huddles = nil
                    sourceID = ""
                    huddles = try await TranscriptWeb.live.slackSources(account, channel: channel)
                }
            }
        }
        Text("Find reads file listings visible to the app. Enter a link or ID directly to skip listing.")
            .font(.caption).foregroundStyle(.secondary)
        if let huddles {
            if huddles.isEmpty {
                Text("No files advertised a transcript. Try a link, file ID or JSON export.")
            } else {
                let selection = Binding<String?>(
                    get: { huddles.first { $0.id == sourceID }?.id },
                    set: { sourceID = $0 ?? "" }
                )
                Picker("Huddle", selection: selection) {
                    Text("Select a transcript (\(huddles.count) available)").tag(nil as String?)
                    ForEach(huddles) { source in
                        Text("\(source.id) · \(source.title)").tag(Optional(source.id))
                    }
                }
            }
        }
        Button("Preview Huddle") {
            let title = huddles?.first { $0.id == sourceID }?.title ?? "Slack Huddle"
            run { try await review(TranscriptWeb.live.slackRequest(account, fileID: sourceID, title: title)) }
        }.disabled(sourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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

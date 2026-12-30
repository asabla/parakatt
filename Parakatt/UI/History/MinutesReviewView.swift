import SwiftUI
import ParakattCore
import UniformTypeIdentifiers

struct MinutesReviewView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let recordID: String
    let meeting: MeetingFollowUp
    @State private var selection: Int?
    @State private var kind = MinuteKind.decision
    @State private var provider = Provider.none
    @State private var draft = ""
    @State private var entries: [MinuteEntry] = []
    @State private var removing: MinuteEntry?
    @State private var replaceDraft = false
    @State private var template = MinutesTemplate.full
    @State private var preview: String?
    @State private var busy = false
    @State private var problem: String?
    @State private var status = ""

    private enum Provider: Hashable { case none, quote, configured }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Meeting minutes").font(.title2.bold())
            Text(meeting.title).lineLimit(1).foregroundStyle(.secondary)
            TabView {
                review.tabItem { Text("Review") }
                confirmed.tabItem { Text("Decisions and notes") }
                export.tabItem { Text("Export") }
            }.disabled(busy)
            HStack {
                if busy { ProgressView().controlSize(.small) }
                if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
                else { Text(status).foregroundStyle(.secondary) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            }
        }
        .padding(20).frame(width: 720, height: 540)
        .interactiveDismissDisabled(busy)
        .onAppear { perform { try await reload() } }
        .alert("Replace the current draft?", isPresented: $replaceDraft) {
            Button("Replace", action: suggest)
            Button("Cancel", role: .cancel) {}
        }
    }

    private var review: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading) {
                Text("Supporting passage").font(.headline)
                List(meeting.passages.indices, id: \.self, selection: $selection) { index in
                    PassageView(passage: meeting.passages[index]).tag(index)
                }.onChange(of: selection) { clearDraft() }
            }
            VStack(alignment: .leading, spacing: 10) {
                Picker("Entry", selection: $kind) {
                    Text("Decision").tag(MinuteKind.decision)
                    Text("Note").tag(MinuteKind.note)
                    Text("Action").tag(MinuteKind.action)
                }.pickerStyle(.segmented).onChange(of: kind) { clearDraft() }
                Picker("Provider", selection: $provider) {
                    Text("Choose a provider…").tag(Provider.none)
                    Text("Local · copy quote").tag(Provider.quote)
                    if !meeting.provider.provider.isEmpty && !meeting.provider.model.isEmpty {
                        Text("\(meeting.provider.provider) · \(meeting.provider.model)").tag(Provider.configured)
                    }
                }
                Text(provider == .configured
                     ? "Suggest wording sends only the selected quote to \(LlmProviderPresentation.destination(meeting.provider.provider, url: meeting.provider.baseUrl)). Verify every claim."
                     : "Write manually or choose a provider. Copying a quote stays on this Mac.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Suggest wording") {
                    if draft.isEmpty { suggest() } else { replaceDraft = true }
                }.disabled(selection == nil || provider == .none)
                TextEditor(text: $draft).border(Color.secondary.opacity(0.25))
                Button("Confirm and save", action: confirm)
                    .disabled(selection == nil || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.frame(width: 330)
        }.padding(12)
    }

    private var confirmed: some View {
        List(entries, id: \.id) { entry in
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(entry.kind == .decision ? "Decision" : "Note").font(.headline)
                    Spacer()
                    Button("Remove…") { removing = entry }.buttonStyle(.borderless)
                }
                Text(entry.text)
                Text("“\(entry.sourceQuote)”").foregroundStyle(.secondary).textSelection(.enabled)
            }.padding(.vertical, 4)
        }
        .overlay {
            if entries.isEmpty { Text("No confirmed decisions or notes.").foregroundStyle(.secondary) }
        }
        .alert("Remove this entry?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { entry in
            Button("Remove", role: .destructive) { remove(entry.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("The supporting transcript stays in History.") }
    }

    private var export: some View {
        VStack {
            HStack {
                Picker("Template", selection: $template) {
                    Text("Full minutes").tag(MinutesTemplate.full)
                    Text("Brief minutes").tag(MinutesTemplate.brief)
                    Text("Next agenda").tag(MinutesTemplate.agenda)
                }.onChange(of: template) { preview = nil }
                Button("Preview Markdown") {
                    let id = recordID, format = template
                    preview = nil
                    perform {
                        preview = try await appState.withHistoryBridge { try $0.minutes(id: id, template: format) }
                    }
                }
            }
            if let preview {
                ScrollView {
                    Text(verbatim: preview).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("Export reviewed Markdown…") { save(preview) }
            } else {
                Spacer()
                Text("Preview confirmed items before saving. Drafts are excluded.").foregroundStyle(.secondary)
                Spacer()
            }
        }.padding(12)
    }

    private func clearDraft() {
        draft = ""
        provider = .none
        problem = nil
        status = ""
    }

    private func suggest() {
        guard let selection, let index = UInt32(exactly: selection) else { return }
        let quote = meeting.passages[selection].text
        if provider == .quote { draft = quote; return }
        guard provider == .configured else { return }
        let id = recordID, category = kind, chosen = meeting.provider
        perform {
            draft = try await appState.withHistoryBridge {
                try $0.suggestMinute(id: id, kind: category, index: index, quote: quote, provider: chosen)
            }
        }
    }

    private func confirm() {
        guard let selection, let index = UInt32(exactly: selection) else { return }
        let id = recordID, category = kind, text = draft, quote = meeting.passages[selection].text
        perform {
            try await appState.withHistoryBridge {
                try $0.confirmMinute(id: id, kind: category, text: text, index: index, quote: quote)
            }
            clearDraft()
            status = category == .action ? "Saved. Assign owners and dates in Actions." : "Saved to Decisions and notes."
            try await reload()
        }
    }

    private func remove(_ entryID: String) {
        let id = recordID
        perform {
            try await appState.withHistoryBridge { try $0.removeMinute(id: id, entryID: entryID) }
            try await reload()
        }
    }

    private func reload() async throws {
        preview = nil
        let id = recordID
        entries = try await appState.withHistoryBridge { try $0.minuteEntries(id: id) }
    }

    private func save(_ markdown: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "Meeting minutes.md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform {
            try await Task.detached(priority: .userInitiated) {
                try markdown.write(to: url, atomically: true, encoding: .utf8)
            }.value
            status = "Minutes exported."
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        problem = nil
        status = ""
        Task {
            defer { busy = false }
            do { try await operation() } catch { problem = error.localizedDescription }
        }
    }
}

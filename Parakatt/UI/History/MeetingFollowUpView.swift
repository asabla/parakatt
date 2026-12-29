import SwiftUI
import ParakattCore
import UniformTypeIdentifiers

struct MeetingFollowUpView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let recordID: String
    @State private var meeting: MeetingFollowUp?
    @State private var draft = MeetingActionDraft()
    @State private var selected: Int?
    @State private var seriesName = ""
    @State private var agenda = false
    @State private var busy = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Meeting actions").font(.title2.bold())
            if let meeting {
                Text(meeting.title).lineLimit(1).foregroundStyle(.secondary)
                HStack {
                    TextField("Series name (clear to unlink)", text: $seriesName)
                    Button("Save series", action: saveSeries).disabled(series == meeting.series)
                    Button("Next agenda…") { agenda = true }
                        .disabled(series == nil || series != meeting.series)
                }.disabled(busy)
                .sheet(isPresented: $agenda, onDismiss: { Task { await load() } }) {
                    ActionBoardView(series: meeting.series ?? "")
                }
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading) {
                        Text("Select a supporting passage").font(.headline)
                        List(meeting.passages.indices, id: \.self, selection: $selected) { index in
                            PassageView(passage: meeting.passages[index]).tag(index)
                        }.listStyle(.bordered)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("New action").font(.headline)
                        TextField("What needs to happen?", text: $draft.text, axis: .vertical).lineLimit(1...4)
                        TextField("Owner (optional)", text: $draft.owner)
                        TextField("Due date (YYYY-MM-DD, optional)", text: $draft.dueDate)
                        Button("Add action", action: add).disabled(selected == nil || !draft.hasText)
                        Divider()
                        Text("Confirmed actions").font(.headline)
                        if meeting.actions.isEmpty {
                            Text("No confirmed actions yet.").foregroundStyle(.secondary)
                            Spacer()
                        } else {
                            List(meeting.actions, id: \.id) { action in
                                actionRow(action)
                            }.listStyle(.bordered)
                        }
                    }.frame(width: 290)
                }.disabled(busy)
            } else if busy {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Spacer()
                Button("Retry") { Task { await load() } }
            }
            if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button("Export minutes…", action: export).disabled(meeting == nil || busy)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            }
        }
        .padding(20)
        .frame(width: 720, height: 560)
        .interactiveDismissDisabled(busy)
        .task(id: recordID) { await load() }
    }

    private func actionRow(_ action: MeetingAction) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(action.text).strikethrough(action.completed)
            if let owner = action.owner { Text(owner).font(.caption) }
            if let date = action.dueDate { Text("Due \(date)").font(.caption) }
            Text("“\(action.sourceQuote)”").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Button(action.completed ? "Reopen" : "Mark complete") { toggle(action) }
                .buttonStyle(.borderless)
        }.padding(.vertical, 4)
    }

    private var series: String? {
        let value = seriesName.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func saveSeries() {
        let id = recordID, name = series
        perform {
            try await appState.withHistoryBridge { try $0.setSeries(id: id, name: name) }
            meeting?.series = name
            seriesName = name ?? ""
        }
    }

    private func load() async {
        let id = recordID
        busy = true
        problem = nil
        defer { busy = false }
        do {
            meeting = try await appState.withHistoryBridge { try MeetingFollowUp(id: id, bridge: $0) }
            seriesName = meeting?.series ?? ""
        } catch { problem = error.localizedDescription }
    }

    private func add() {
        guard !busy, let selected, let source = UInt32(exactly: selected),
              meeting?.passages.indices.contains(selected) == true else { return }
        let id = recordID, input = draft
        perform {
            let action = try await appState.withHistoryBridge { try $0.addMeetingAction(id: id, draft: input, source: source) }
            meeting?.actions.append(action)
            draft = MeetingActionDraft()
        }
    }

    private func toggle(_ action: MeetingAction) {
        let id = recordID
        perform {
            try await appState.withHistoryBridge {
                try $0.setMeetingAction(id: id, actionID: action.id, completed: !action.completed)
            }
            if let index = meeting?.actions.firstIndex(where: { $0.id == action.id }) {
                meeting?.actions[index].completed = !action.completed
            }
        }
    }

    private func export() {
        guard let meeting else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "Meeting minutes.md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform {
            try await Task.detached(priority: .userInitiated) {
                try meeting.markdown().write(to: url, atomically: true, encoding: .utf8)
            }.value
        }
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do { try await work() } catch { problem = error.localizedDescription }
        }
    }
}

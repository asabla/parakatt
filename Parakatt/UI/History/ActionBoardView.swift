import SwiftUI
import ParakattCore

struct ActionBoardView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [ActionRow] = []
    @State private var status: Bool? = false
    @State private var owner = ""
    @State private var series: String
    @State private var agendaName: String?
    @State private var offset: UInt32 = 0
    @State private var selection: String?
    @State private var assignment = MeetingActionDraft()
    @State private var busy = false
    @State private var problem: String?
    @State private var showingSource = false
    @State private var passages: [TranscriptUtterance] = []

    init(series: String = "") {
        _series = State(initialValue: series)
    }

    private var selected: ActionRow? { rows.first { $0.action.id == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(agendaName.map { "Next agenda · " + $0 } ?? "Confirmed actions").font(.title2.bold())
            HStack {
                Picker("Status", selection: $status) {
                    Text("Open").tag(Optional(false))
                    Text("Completed").tag(Optional(true))
                    Text("All").tag(nil as Bool?)
                }.labelsHidden().frame(width: 120)
                TextField("Filter by owner", text: $owner)
                TextField("Exact series name", text: $series)
                Button("Apply filters") { refresh() }.keyboardShortcut(.defaultAction)
            }
            List(rows, id: \.action.id, selection: $selection) { row in
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.action.text).strikethrough(row.action.completed)
                    Text(details(row)).font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 4)
            }.overlay {
                if busy { ProgressView() }
                else if rows.isEmpty { Text("No matching actions").foregroundStyle(.secondary) }
            }
            .onChange(of: selection) {
                assignment = MeetingActionDraft(owner: selected?.action.owner ?? "", dueDate: selected?.action.dueDate ?? "")
                problem = nil
            }
            if let row = selected {
                editor(row)
            }
            if let problem { Text(problem).foregroundStyle(.red) }
            HStack {
                Button("Previous") { refresh(offset - 100) }.disabled(offset == 0)
                Text("Page \(offset / 100 + 1)").foregroundStyle(.secondary)
                Button("Next") { refresh(offset + 100) }.disabled(rows.count < 100)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 690, height: 500)
        .disabled(busy).interactiveDismissDisabled(busy)
        .onAppear { refresh() }
    }

    private func details(_ row: ActionRow) -> String {
        [row.title, String(row.createdAt.prefix(10)), row.series, row.action.owner, row.action.dueDate]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func editor(_ row: ActionRow) -> some View {
        VStack(alignment: .leading) {
            HStack {
                Text(row.action.sourceQuote).lineLimit(3).textSelection(.enabled)
                Spacer()
                Button("Show passage") { openSource(row) }
            }
            HStack {
                TextField("Owner", text: $assignment.owner)
                TextField("YYYY-MM-DD", text: $assignment.dueDate)
                Button("Save assignment") { update(row, toggle: false) }
                Button(row.action.completed ? "Reopen" : "Mark complete") { update(row, toggle: true) }
            }
        }
        .sheet(isPresented: $showingSource) {
            VStack {
                Text(row.title).font(.headline)
                ScrollViewReader { reader in
                    List(passages.indices, id: \.self) { i in
                        PassageView(passage: passages[i])
                            .listRowBackground(i == Int(row.action.sourceUtterance) ? Color.accentColor.opacity(0.18) : Color.clear)
                    }.onAppear { reader.scrollTo(Int(row.action.sourceUtterance), anchor: .center) }
                }
                Button("Done") { showingSource = false }.keyboardShortcut(.cancelAction)
            }.padding(16).frame(width: 580, height: 380)
        }
    }

    private func openSource(_ row: ActionRow) {
        run {
            let source = try await appState.withHistoryBridge { try MeetingFollowUp(id: row.recordId, bridge: $0).passages }
            let index = Int(row.action.sourceUtterance)
            guard source.indices.contains(index), source[index].text == row.action.sourceQuote else {
                problem = "The original passage changed. The saved quote is still available."
                return
            }
            passages = source
            showingSource = true
        }
    }

    private func update(_ row: ActionRow, toggle: Bool) {
        let value = assignment
        run {
            try await appState.withHistoryBridge { bridge in
                if toggle {
                    try bridge.setMeetingAction(id: row.recordId, actionID: row.action.id, completed: !row.action.completed)
                } else {
                    try bridge.assignAction(row, owner: value.ownerValue, date: value.dateValue)
                }
            }
            try await load(offset)
        }
    }

    private func refresh(_ start: UInt32 = 0) { run { try await load(start) } }

    private func load(_ start: UInt32) async throws {
        let filter = series.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = owner, state = status
        let results = try await appState.withHistoryBridge {
            try $0.actionPage(completed: state, owner: name, series: filter.isEmpty ? nil : filter, offset: start)
        }
        if results.isEmpty && start > 0 { try await load(start - 100); return }
        agendaName = state == false && !filter.isEmpty ? filter : nil
        rows = results
        offset = start
        selection = nil
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do { try await operation() } catch { problem = error.localizedDescription }
        }
    }
}

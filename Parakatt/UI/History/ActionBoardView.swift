import SwiftUI
import ParakattCore

struct ActionBoardView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var page = ActionBoardPage(rows: [], daily: nil, agenda: nil)
    @State private var status: ActionViewFilter = .open
    @State private var owner = ""
    @State private var series: String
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

    private var selected: ActionRow? { page.rows.first { $0.action.id == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(page.agenda.map { "Next agenda · " + $0 } ?? "Confirmed actions").font(.title2.bold())
            HStack {
                Picker("Action view", selection: $status) {
                    ForEach(ActionViewFilter.allCases, id: \.self) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .labelsHidden().frame(width: 130)
                .onChange(of: status) { refresh() }
                TextField("Filter by owner", text: $owner)
                TextField("Exact series name", text: $series)
                Button("Apply filters") { refresh() }.keyboardShortcut(.defaultAction)
            }
            if let daily = page.daily {
                Text("\(daily.today)  ·  Overdue \(daily.overdue)  ·  Due today \(daily.dueToday)  ·  Next 7 days \(daily.upcoming)")
                    .font(.callout.monospacedDigit())
            }
            List(page.rows, id: \.action.id, selection: $selection) { row in
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.action.text).strikethrough(row.action.completed)
                    Text(details(row)).font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 4)
            }.overlay {
                if busy { ProgressView() }
                else if page.rows.isEmpty { Text("No matching actions").foregroundStyle(.secondary) }
            }
            .onChange(of: selection) {
                assignment = MeetingActionDraft(owner: selected?.action.owner ?? "", dueDate: selected?.action.dueDate ?? "")
                if selection != nil { problem = nil }
            }
            if let row = selected {
                editor(row)
            }
            if let problem { Text(problem).foregroundStyle(.red) }
            HStack {
                Button("Previous") { refresh(offset - 100) }.disabled(offset == 0)
                Text("Page \(offset / 100 + 1)").foregroundStyle(.secondary)
                Button("Next") { refresh(offset + 100) }.disabled(!page.hasMore)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 690, height: 500)
        .disabled(busy).interactiveDismissDisabled(busy)
        .onAppear { refresh() }
    }

    private func details(_ row: ActionRow) -> String {
        [page.deadline(row), row.action.owner, row.title, String(row.createdAt.prefix(10)), row.series]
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
        let filter = status, name = owner, recurring = series
        let results: ActionBoardPage
        do {
            results = try await appState.withHistoryBridge {
                try filter.load(bridge: $0, owner: name, series: recurring, offset: start)
            }
        } catch {
            page = ActionBoardPage(rows: [], daily: nil, agenda: nil)
            selection = nil
            offset = 0
            throw error
        }
        if results.rows.isEmpty && start > 0 { try await load(start - 100); return }
        page = results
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

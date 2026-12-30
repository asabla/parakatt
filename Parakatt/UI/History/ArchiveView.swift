import SwiftUI
import ParakattCore

struct ArchiveView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var filters = ArchiveQuery(phrase: "", participant: "", source: "", project: "", fromDate: "", throughDate: "")
    @State private var page: ArchivePage?
    @State private var offset: UInt32 = 0
    @State private var selectedID: String?
    @State private var context: ArchiveContext?
    @State private var message = ""
    @State private var busy = false

    private var selected: ArchiveHit? {
        page?.hits.first { $0.recordId == selectedID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Search meeting passages").font(.title2.bold())
            Text("Search original passages on this Mac. Dates use UTC.").foregroundStyle(.secondary)
            controls
            results
            if let hit = selected, let context {
                evidence(hit, context)
            }
            if !message.isEmpty { Text(message).font(.callout) }
            HStack {
                Button("Previous") { search(offset - 25) }.disabled(offset == 0)
                Text("Page \(offset / 25 + 1)").foregroundStyle(.secondary)
                Button("Next") { search(offset + 25) }.disabled(page?.hasMore != true)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 720, height: 610)
        .disabled(busy).interactiveDismissDisabled(busy)
        .onChange(of: filters) { reset() }
        .onChange(of: appState.historyRevision) { reset() }
    }

    private var controls: some View {
        VStack {
            HStack {
                TextField("Words spoken together", text: $filters.phrase)
                TextField("Participant", text: $filters.participant)
                TextField("Exact project", text: $filters.project)
            }
            HStack {
                TextField("From YYYY-MM-DD", text: $filters.fromDate)
                TextField("Through YYYY-MM-DD", text: $filters.throughDate)
                Picker("Source", selection: $filters.source) {
                    Text("All sources").tag("")
                    Text("Recordings").tag("meeting")
                    Text("Teams").tag("teams")
                    Text("Slack").tag("slack")
                    Text("Video").tag("video")
                }.labelsHidden().frame(width: 145)
                Button("Search") { search(0) }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private var results: some View {
        List(page?.hits ?? [], id: \.recordId, selection: $selectedID) { hit in
            VStack(alignment: .leading, spacing: 4) {
                Text(hit.title).fontWeight(.medium)
                Text([hit.date, hit.source.capitalized, hit.project, "Passage \(hit.position + 1)"]
                    .filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                Text(line(hit.passage)).lineLimit(2)
            }.padding(.vertical, 4)
        }
        .overlay {
            if busy { ProgressView() }
            else if page == nil { Text("Search to see the first matching passage per meeting or import.") }
            else if page?.hits.isEmpty == true { Text("No matching passage. There is insufficient evidence for these filters.") }
        }
        .onChange(of: selectedID) {
            context = nil
            if let selected { show(selected, copy: false) }
        }
    }

    private func line(_ passage: TranscriptUtterance) -> String {
        let time = passage.startSecs.map { String(format: " · %.1fs", $0) } ?? ""
        return (passage.speaker ?? "Unlabelled") + time + " — " + passage.text
    }

    private func evidence(_ hit: ArchiveHit, _ details: ArchiveContext) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if let before = details.before { Text(line(before)).foregroundStyle(.secondary) }
                    Text(line(hit.passage)).fontWeight(.medium)
                    if let after = details.after { Text(line(after)).foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 100)
            Divider()
            HStack {
                Text("Preview before copying. Names and other sensitive details may remain.").font(.caption)
                Spacer()
                Button("Copy masked excerpt") { show(hit, copy: true) }
            }
            ScrollView { Text(details.masked).frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 54)
        }
    }

    private func reset() {
        page = nil
        offset = 0
        selectedID = nil
        context = nil
        message = ""
    }

    private func search(_ start: UInt32) {
        let query = filters, revision = appState.historyRevision
        reset()
        busy = true
        Task {
            defer { busy = false }
            do {
                let found = try await appState.withHistoryBridge { try $0.searchArchive(query, offset: start) }
                guard revision == appState.historyRevision else { return }
                page = found
                offset = start
                selectedID = found.hits.first?.recordId
            } catch { message = error.localizedDescription }
        }
    }

    private func show(_ hit: ArchiveHit, copy: Bool) {
        message = ""
        Task {
            do {
                let details = try await appState.withHistoryBridge { try $0.archiveContext(hit) }
                guard hit == selected else { return }
                context = details
                if copy {
                    NSPasteboard.general.clearContents()
                    message = NSPasteboard.general.setString(details.masked, forType: .string)
                        ? "Masked excerpt copied." : "Could not copy the excerpt."
                }
            } catch {
                guard hit == selected else { return }
                reset()
                message = error.localizedDescription
            }
        }
    }
}

struct ArchiveProjectView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let recordID: String
    @State private var name = ""
    @State private var problem: String?
    @State private var ready = false

    var body: some View {
        VStack(alignment: .leading) {
            Text("Project").font(.headline)
            TextField("Name (clear to remove)", text: $name).disabled(!ready)
            if let problem { Text(problem).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.disabled(!ready).keyboardShortcut(.defaultAction)
            }
        }
        .padding().frame(width: 360)
        .task {
            let id = recordID
            do {
                name = try await appState.withHistoryBridge { try $0.archiveProject(id: id) }
                ready = true
            } catch { problem = error.localizedDescription }
        }
    }

    private func save() {
        let id = recordID, project = name
        ready = false
        appState.changeHistory({ try $0.setArchiveProject(id: id, name: project) }) { error in
            if let error { problem = error; ready = true }
            else { dismiss() }
        }
    }
}

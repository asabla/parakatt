import AVFoundation
import ParakattCore
import SwiftUI
import UniformTypeIdentifiers

struct SpeakerReviewView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let recordID: String
    let canCompare: Bool

    @State private var review: SpeakerReview?
    @State private var selection = Set<Int>()
    @State private var uncertainOnly = false
    @State private var name = ""
    @State private var sources: [TeamsSource] = []
    @State private var sourceID = ""
    @State private var matches: [Int: TeamsMatch] = [:]
    @State private var message = ""
    @State private var problem: String?
    @State private var busy = false
    @State private var changed = false
    @State private var recording: URL?
    @State private var audio: AVAudioEngine?

    private var passages: [SpeakerPassage] { review?.passages ?? [] }
    private var selected: Int? {
        guard selection.count == 1, let index = selection.first, passages.indices.contains(index) else { return nil }
        return index
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review speakers").font(.title2.bold())
            HStack {
                Toggle("Needs review only", isOn: $uncertainOnly)
                    .onChange(of: uncertainOnly) { clearSelection() }
                if canCompare {
                    Picker("Teams", selection: $sourceID) {
                        Text("Choose a transcript…").tag("")
                        ForEach(sources, id: \.id) { source in
                            Text("\(source.title) · \(source.importedAt.prefix(19)) · \(source.id.prefix(8))").tag(source.id)
                        }
                    }.onChange(of: sourceID) { clearComparison() }
                    Button("Compare") { perform { try await compare() } }.disabled(sourceID.isEmpty)
                }
            }
            passageList
            if let index = selected {
                details(index)
            }
            Text("Select some turns to split a speaker, or select several speakers to merge them under one name.")
                .font(.callout).foregroundStyle(.secondary)
            controls
            HStack {
                if busy { ProgressView().controlSize(.small) }
                if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
                else { Text(message).foregroundStyle(.secondary) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 780, height: 600)
        .disabled(busy).interactiveDismissDisabled(busy)
        .onAppear { perform { try await load() } }
        .onDisappear {
            stopAudio()
            if changed { appState.historyRevision &+= 1 }
        }
    }

    private var passageList: some View {
        let visible = passages.indices.filter { !uncertainOnly || passages[$0].uncertain }
        return List(visible, id: \.self, selection: $selection) { index in
            let row = passages[index]
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(row.passage.speaker ?? "Unlabelled").fontWeight(.medium)
                    Text(row.passage.startSecs.map { String(format: "%.1f s", $0) } ?? "Untimed")
                    if matches[index] != nil { Text("Teams suggestion").foregroundStyle(Color.accentColor) }
                    else if row.uncertain { Text("Needs review").foregroundStyle(.secondary) }
                }.font(.callout)
                Text(row.passage.text).lineLimit(2)
            }.padding(.vertical, 3).tag(index)
        }
        .overlay {
            if visible.isEmpty && !busy { Text("No matching passages").foregroundStyle(.secondary) }
        }
        .onChange(of: selection) { name = ""; stopAudio() }
    }

    private func details(_ index: Int) -> some View {
        let row = passages[index]
        return VStack(alignment: .leading, spacing: 6) {
            ScrollView {
                VStack(alignment: .leading) {
                    Text("Original · \(row.original ?? "Unlabelled")")
                    Text(row.passage.text)
                    if let match = matches[index] {
                        Text("Teams · \(String(format: "%.1f s", match.teamsStart)) · \(match.name) — \(match.quote)")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(height: 76)
            HStack {
                Button(recording == nil ? "Choose local WAV…" : "Change WAV…", action: chooseAudio)
                    .help(recording?.lastPathComponent ?? "Choose a matching WAV for this review only")
                Button("Replay up to 8 s") { replay(row.passage) }
                    .disabled(recording == nil || row.passage.startSecs == nil)
                Button("Stop", action: stopAudio).disabled(audio == nil)
                Spacer()
                if let match = matches[index] {
                    Button("Use Teams name") { name = match.name }
                }
            }
        }
    }

    private var selectedLabels: Set<String> {
        var labels = Set<String>()
        for index in selection {
            guard passages.indices.contains(index), let label = passages[index].passage.speaker,
                  !["Unknown speaker", "Overlapping speech", "System audio"].contains(label) else { return [] }
            labels.insert(label)
        }
        return labels
    }

    private func selectMatching() {
        let labels = selectedLabels
        selection = Set(passages.indices.filter { index in
            let row = passages[index]
            return (!uncertainOnly || row.uncertain) && labels.contains(row.passage.speaker ?? "")
        })
    }

    private var controls: some View {
        HStack {
            TextField("Confirmed name or speaker label", text: $name)
            Button("Confirm (\(selection.count))") { change(display: name) }
                .disabled(selection.isEmpty || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Select matching labels", action: selectMatching).disabled(selectedLabels.isEmpty)
            Button("Clear override") { change(display: nil) }
                .disabled(!selection.contains { passages.indices.contains($0) && passages[$0].corrected })
            Button("Undo last change") { change(display: nil, undo: true) }.disabled(review?.canUndo != true)
        }
    }

    private func clearSelection() {
        selection.removeAll()
        name = ""
        stopAudio()
    }

    private func clearComparison() {
        clearSelection()
        matches.removeAll()
        message = ""
    }

    private func load() async throws {
        let id = recordID
        review = try await appState.withHistoryBridge { try $0.speakerReview(id: id) }
        if canCompare { sources = try await appState.withHistoryBridge { try $0.teamsSources() } }
    }

    private func compare() async throws {
        clearComparison()
        guard let revision = review?.revision, !sourceID.isEmpty else { return }
        let id = recordID, source = sourceID
        let rows = try await appState.withHistoryBridge {
            try $0.compareTeams(id: id, revision: revision, teamsID: source)
        }
        matches = Dictionary(uniqueKeysWithValues: rows.map { (Int($0.index), $0) })
        message = rows.isEmpty ? "No unambiguous matches." : "\(rows.count) suggestions. Review the quotes before confirming."
    }

    private func change(display: String?, undo: Bool = false) {
        guard let revision = review?.revision else { return }
        let id = recordID, indices = selection.sorted().compactMap { UInt32(exactly: $0) }
        guard undo || (!indices.isEmpty && indices.count == selection.count) else { return }
        let comparing = !matches.isEmpty
        perform {
            try await appState.withHistoryBridge { bridge in
                if undo { try bridge.undoSpeakers(id: id, revision: revision) }
                else { try bridge.editSpeakers(id: id, revision: revision, indices: indices, display: display) }
            }
            changed = true
            clearComparison()
            try await load()
            if comparing { try await compare() }
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do { try await operation() } catch { problem = error.localizedDescription }
        }
    }

    private func chooseAudio() {
        stopAudio()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.wav]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url, url.isFileURL {
            recording = url
            message = "Replay from \(url.lastPathComponent) for this review only."
        }
    }

    private func stopAudio() {
        audio?.stop()
        audio = nil
    }

    private func replay(_ passage: TranscriptUtterance) {
        stopAudio()
        guard let recording, let start = passage.startSecs, let end = passage.endSecs else { return }
        do {
            let file = try AVAudioFile(forReading: recording)
            let rate = file.processingFormat.sampleRate
            guard start >= 0, end > start, rate >= 8000, rate <= 192000,
                  start * rate < Double(file.length) else {
                problem = "Check that this recording covers the selected passage."
                return
            }
            let first = AVAudioFramePosition(start * rate)
            let count = min(file.length - first, max(1, AVAudioFramePosition(min(8, end - start) * rate)))
            let engine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: file.processingFormat)
            node.scheduleSegment(file, startingFrame: first, frameCount: AVAudioFrameCount(count), at: nil)
            try engine.start()
            node.play()
            audio = engine
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}

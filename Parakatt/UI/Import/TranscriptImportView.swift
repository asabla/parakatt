import SwiftUI
import UniformTypeIdentifiers

struct TranscriptImportView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let onImported: (String) -> Void

    @State private var provider: MeetingProvider?
    @State private var preview: TranscriptPreview?
    @State private var title = ""
    @State private var busy = false
    @State private var problem: String?
    @State private var existingID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Import Transcript").font(.title2.bold())
            if let existingID {
                Label("Already in History", systemImage: "checkmark.circle")
                Text("Your previous edits and speaker corrections have been kept.")
                Spacer()
                HStack {
                    Spacer()
                    Button("Open in History") { finish(existingID) }.keyboardShortcut(.defaultAction)
                }
            } else {
                if let preview {
                    TextField("Meeting title", text: $title).textFieldStyle(.roundedBorder).disabled(busy)
                    Text("\(preview.providerName) · \(preview.passages.count) passages · \(preview.speakers) speaker labels")
                        .font(.callout).foregroundStyle(.secondary)
                    List(preview.passages.indices, id: \.self) { index in
                        PassageView(passage: preview.passages[index])
                    }.listStyle(.bordered)
                } else {
                    Picker("Source", selection: $provider) {
                        Text("File").tag(nil as MeetingProvider?)
                        ForEach(MeetingProvider.allCases, id: \.self) { source in
                            Text(source.rawValue).tag(Optional(source))
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(busy)
                    .onChange(of: provider) { problem = nil }
                    if let provider {
                        TranscriptConnectionView(provider: provider) { snapshot in
                            title = snapshot.title
                            preview = snapshot
                        }.id(provider)
                    } else {
                        Spacer()
                        VStack(spacing: 10) {
                            Image(systemName: "doc.text").font(.largeTitle).foregroundStyle(.secondary)
                            Text("Teams WebVTT or Slack Huddle JSON").font(.headline)
                            Text("Choose a UTF-8 file up to 8 MiB. Review it before saving to History.")
                                .foregroundStyle(.secondary)
                            Button("Choose File…", action: chooseFile).disabled(busy)
                        }.frame(maxWidth: .infinity)
                        Spacer()
                    }
                }
                if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
                HStack {
                    if preview != nil {
                        Button("Back") { preview = nil; problem = nil }
                    }
                    if busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    if let preview {
                        Button("Import") { save(preview) }
                            .keyboardShortcut(.defaultAction)
                            .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }.disabled(busy)
            }
        }
        .padding(20)
        .frame(width: 610, height: 480)
        .interactiveDismissDisabled(busy)
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, UTType(filenameExtension: "vtt") ?? .plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        problem = nil
        preview = nil
        Task {
            defer { busy = false }
            do {
                let snapshot = try await appState.withHistoryBridge { try TranscriptPreview.file(url, bridge: $0) }
                title = snapshot.title
                preview = snapshot
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func save(_ snapshot: TranscriptPreview) {
        let confirmedTitle = title
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do {
                let result = try await appState.withHistoryBridge { try snapshot.commit(title: confirmedTitle, bridge: $0) }
                if result.created { finish(result.id) } else { existingID = result.id }
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func finish(_ id: String) {
        onImported(id)
        dismiss()
    }
}

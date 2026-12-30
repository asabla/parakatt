import SwiftUI
import ParakattCore

struct RetentionSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @State private var transcriptDays = ""
    @State private var noteDays = ""
    @State private var plan: RetentionPreview?
    @State private var confirming = false
    @State private var busy = true
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("History retention").font(.headline)
            Text("Use 0 to keep all. Cleanup runs only after confirmation. Deleting a transcript removes all its notes, decisions and actions. Manage link imports separately.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("Transcripts")
                Spacer()
                TextField("Days", text: $transcriptDays).frame(width: 72)
                Text("days")
            }
            HStack {
                Text("Notes and decisions")
                Spacer()
                TextField("Days", text: $noteDays).frame(width: 72)
                Text("days")
            }
            HStack {
                Button("Save periods") { save(preview: false) }
                Button("Save and preview cleanup…") { save(preview: true) }
            }
            if !message.isEmpty { Text(message).font(.caption) }
        }
        .disabled(busy)
        .task {
            do {
                let periods = try await appState.withHistoryBridge { try $0.retentionPeriods() }
                transcriptDays = String(periods.0)
                noteDays = String(periods.1)
            } catch { message = error.localizedDescription }
            busy = false
        }
        .alert("Delete expired history?", isPresented: $confirming, presenting: plan) { preview in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { confirm(preview) }
        } message: { preview in
            Text("Permanently delete \(preview.transcripts) transcripts, \(preview.notes) notes or decisions and \(preview.actions) actions? This includes newer items attached to expired transcripts. Backups and external files remain.")
        }
    }

    private func save(preview: Bool) {
        guard let transcripts = UInt32(transcriptDays), let notes = UInt32(noteDays),
              transcripts <= 36500, notes <= 36500 else {
            message = "Use 0 to 36500 days for each period."
            return
        }
        busy = true
        plan = nil
        Task {
            defer { busy = false }
            do {
                try await appState.withHistoryBridge { try $0.setRetentionPeriods(transcripts: transcripts, notes: notes) }
                message = "Retention periods saved."
                guard preview else { return }
                let result = try await appState.withHistoryBridge { try $0.previewCleanup() }
                if result.transcripts == 0 && result.notes == 0 {
                    message = "Retention periods saved. Nothing has expired."
                } else {
                    plan = result
                    confirming = true
                }
            } catch { message = error.localizedDescription }
        }
    }

    private func confirm(_ preview: RetentionPreview) {
        busy = true
        appState.changeHistory({ try $0.confirmCleanup(preview) }) { error in
            busy = false
            if error == nil { appState.mediaImports?.refresh() }
            message = error ?? "Expired history deleted."
        }
    }
}

import SwiftUI

struct SystemHealthView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var permissions = PermissionService.status()
    @State private var snapshot: SystemHealth?
    @State private var revision = 0
    @State private var feedback = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("System Health").font(.title2.bold())
            Text("These checks run locally. Copy Report includes only the status values below.")
                .foregroundStyle(.secondary)
            if let snapshot {
                let checks = snapshot.checks(permissions: permissions, audio: appState.meetingAudioStatus,
                                             modelLoaded: appState.isModelLoaded)
                List(checks) { check in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(check.title)
                            Spacer()
                            Text(check.value).foregroundStyle(check.guidance == nil ? Color.secondary : .orange)
                        }
                        if let guidance = check.guidance {
                            Text(guidance).font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 3)
                }
                .accessibilityLabel("System checks")
                HStack {
                    Menu("Open Privacy Settings") {
                        Button("Microphone") { PermissionService.openPrivacySettings(.microphone) }
                        Button("Accessibility", action: PermissionService.openAccessibilitySettings)
                        Button("Screen & System Audio Recording") { PermissionService.openPrivacySettings(.systemAudio) }
                    }.fixedSize()
                    Button("Check Again") { revision += 1 }
                    Button("Copy Report") {
                        NSPasteboard.general.clearContents()
                        feedback = NSPasteboard.general.setString(SystemHealth.report(checks), forType: .string)
                            ? "Copied" : "Copy failed"
                    }
                    Text(feedback).font(.caption)
                    Spacer()
                    closeButton
                }
            } else {
                ProgressView("Checking the installation and model files…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack { Spacer(); closeButton }
            }
        }
        .padding(20)
        .frame(width: 620, height: 480)
        .task(id: revision) {
            snapshot = nil
            feedback = ""
            permissions = PermissionService.status()
            let result = await appState.systemHealth()
            if !Task.isCancelled { snapshot = result }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions = PermissionService.status()
            feedback = ""
        }
    }

    private var closeButton: some View {
        Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
    }
}

import Foundation
import Security

/// Only fixed labels and aggregate measurements cross the support-report boundary.
/// In particular, never include a capture error, device name, path or signing certificate.
struct SystemHealth: Sendable {
    enum Signature: String, Sendable {
        case team = "Team signature present"
        case local = "No signing team"
        case mismatch = "Bundle identity mismatch"
        case unavailable = "Signing identity unavailable"
    }

    struct Check: Identifiable {
        let title: String
        let value: String
        let guidance: String?
        var id: String { title }

        init(_ title: String, _ value: String, _ guidance: String? = nil) {
            self.title = title
            self.value = value
            self.guidance = guidance
        }
    }

    let signature: Signature
    let inApplications: Bool
    let otherCopies: Int
    let debugBuild: Bool
    let inputCount: Int
    let freeBytes: Int64?
    let verifiedModels: Int?
    let damagedModels: Int

    static func otherInstallations(current: URL, registered: [URL]) -> Int {
        let running = current.resolvingSymlinksInPath().standardizedFileURL.path
        return Set(registered.map { $0.resolvingSymlinksInPath().standardizedFileURL.path })
            .subtracting([running]).count
    }

    private static func signingIdentity(bundleID: String?) -> Signature {
        var running: SecCode?
        var code: SecStaticCode?
        var information: CFDictionary?
        guard let bundleID,
              SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCopyStaticCode(running, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let fields = information as? [String: Any],
              let identifier = fields[kSecCodeInfoIdentifier as String] as? String else { return .unavailable }
        guard identifier == bundleID else { return .mismatch }
        return fields[kSecCodeInfoTeamIdentifier as String] == nil ? .local : .team
    }

    static func inspect(bridge: CoreBridge?, dataDirectory: URL, registered: [URL]) -> Self {
        let bundle = Bundle.main
        let url = bundle.bundleURL.resolvingSymlinksInPath()
        let models = bridge?.listModels()
        let repairs = models?.filter { model in
            if case .repairRequired = model.installation { return true }
            return false
        }.count ?? 0
        let capacity = try? dataDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return Self(
            signature: signingIdentity(bundleID: bundle.bundleIdentifier),
            inApplications: url.deletingLastPathComponent().path == "/Applications",
            otherCopies: otherInstallations(current: url, registered: registered),
            debugBuild: bundle.bundleIdentifier == "com.parakatt.app.debug",
            inputCount: AudioCaptureService.listInputDevices().count,
            freeBytes: capacity?.volumeAvailableCapacityForImportantUsage,
            verifiedModels: models?.filter(\.downloaded).count,
            damagedModels: repairs
        )
    }

    static func audioCheck(_ status: MeetingAudioStatus) -> Check {
        let title = "Meeting system audio"
        switch status {
        case .unknown:
            return Check(title, "Untested", "Start a meeting with system audio enabled and play sound to test capture.")
        case .healthy:
            return Check(title, "Signal detected")
        case .permissionDenied:
            return Check(title, "Denied", "Allow Parakatt in Screen & System Audio Recording, then retry capture.")
        case .systemSilent, .bothSilent, .systemEmpty:
            return Check(title, "No signal", "Check audio playback, the selected meeting app and the output device.")
        case .error:
            return Check(title, "Capture failed", "Check the output device and retry meeting capture.")
        }
    }

    @MainActor
    func checks(permissions: PermissionService.Status, audio: MeetingAudioStatus, modelLoaded: Bool) -> [Check] {
        let signingHelp = "Use the official signed build. A change of signing identity can require a new grant."
        let available = freeBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let storageHelp = freeBytes.map { $0 < 1_000_000_000 } == true ? "Free space before recording or downloading models." : nil
        let modelStatus = verifiedModels.map { "\($0) verified · \(damagedModels) need repair" } ?? "Engine unavailable"
        return [
            Check("Microphone", permissions.microphoneTitle,
                  permissions.microphoneGranted ? nil : "Start a recording to request access. If denied, check Microphone in System Settings."),
            Check("Accessibility", permissions.accessibilityTrusted ? "Granted" : "Not granted",
                  permissions.accessibilityTrusted ? nil : "Enable the running copy of Parakatt in Accessibility."),
            Check("Keyboard event posting", permissions.canPostEvents ? "Allowed" : "Blocked",
                  permissions.canPostEvents ? nil : "Check Accessibility and reopen Parakatt. Paste manually until allowed."),
            Self.audioCheck(audio),
            Check("Audio inputs", String(inputCount), inputCount == 0 ? "Connect a microphone and check Sound settings." : nil),
            Check("App identity", debugBuild ? "Debug" : "Release", debugBuild ? "Debug builds have separate permission grants." : nil),
            Check("Signing", signature.rawValue, signature == .team ? nil : signingHelp),
            Check("Location", inApplications ? "Applications" : "Outside /Applications",
                  inApplications ? nil : "Launch the installed copy from /Applications after upgrading."),
            Check("Other registered copies", String(otherCopies),
                  otherCopies > 0 ? "Check which copy is running before changing permissions." : nil),
            Check("Model files", modelStatus, damagedModels > 0 ? "Open Models and repair the affected downloads." : nil),
            Check("Transcription model", modelLoaded ? "Loaded" : "Not loaded",
                  modelLoaded ? nil : "Check the selected model and download status under Models."),
            Check("Available storage", available ?? "Unavailable", storageHelp),
        ]
    }

    static func report(_ checks: [Check]) -> String {
        (["Parakatt system health"] + checks.map { "\($0.title): \($0.value)" }).joined(separator: "\n")
    }
}

import XCTest
import AVFoundation
@testable import ParakattApp

final class SystemHealthTests: XCTestCase {
    func testRegistrationCountIgnoresRunningCopyAndDuplicatePaths() {
        let app = URL(fileURLWithPath: "/Applications/Parakatt.app")
        let other = URL(fileURLWithPath: "/Users/example/Applications/Parakatt.app")
        XCTAssertEqual(SystemHealth.otherInstallations(current: app, registered: [app, app, other, other]), 1)
        XCTAssertEqual(SystemHealth.otherInstallations(current: app, registered: []), 0)
    }

    func testSilenceAndUntestedAudioAreDistinctFromDeniedAccess() {
        XCTAssertEqual(SystemHealth.audioCheck(.unknown).value, "Untested")
        XCTAssertEqual(SystemHealth.audioCheck(.systemSilent(since: Date())).value, "No signal")
        XCTAssertEqual(SystemHealth.audioCheck(.bothSilent).value, "No signal")
        XCTAssertEqual(SystemHealth.audioCheck(.systemEmpty).value, "No signal")
        XCTAssertEqual(SystemHealth.audioCheck(.permissionDenied).value, "Denied")
        XCTAssertNil(SystemHealth.audioCheck(.healthy).guidance)
    }

    @MainActor
    func testPermissionsAreIndependentAndReportsExcludeSensitiveErrors() {
        let health = SystemHealth(signature: .local, inApplications: false, otherCopies: 1,
                                  debugBuild: true, inputCount: 0, freeBytes: 123,
                                  verifiedModels: 1, damagedModels: 2)
        let permissions = PermissionService.Status(accessibilityTrusted: true, canPostEvents: false,
                                                   microphone: .restricted)
        let checks = health.checks(permissions: permissions, audio: .error("/Users/secret/private-meeting.wav"),
                                   modelLoaded: false)
        let report = SystemHealth.report(checks)
        XCTAssertTrue(report.contains("Accessibility: Granted"))
        XCTAssertTrue(report.contains("Keyboard event posting: Blocked"))
        XCTAssertTrue(report.contains("Meeting system audio: Capture failed"))
        XCTAssertTrue(report.contains("Microphone: Restricted"))
        XCTAssertTrue(report.contains("1 verified · 2 need repair"))
        XCTAssertFalse(report.contains("/Users/"))
        XCTAssertFalse(report.contains("private-meeting"))
        XCTAssertFalse(report.contains("System Settings"))
        XCTAssertEqual(Set(checks.map(\.id)).count, checks.count)
        XCTAssertNotNil(checks.first { $0.title == "Available storage" }?.guidance)
    }
}

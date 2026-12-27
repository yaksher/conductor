import Foundation
import ServiceManagement

/// The menu agent is the sole login item. Its connections keep the same two
/// services alive when the last Conductor window goes away.
public enum BackgroundAgent {
    public static var service: SMAppService {
        .agent(plistName: ConductorInstallation.menuPlistName)
    }

    /// launchd can start the process before ServiceManagement reflects the
    /// registration. Never acquire a lease while permission is uncertain.
    @MainActor public static func waitForApproval(
        timeout: Duration = .seconds(5),
        status: () -> SMAppService.Status = { service.status }
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !Task.isCancelled {
            switch status() {
            case .enabled: return true
            case .notFound, .notRegistered:
                guard ContinuousClock.now < deadline else { return false }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
            default: return false
            }
        }
        return false
    }

    // Launch arguments reach a new instance. An existing instance listens for
    // the same request addressed to its process ID. Neither changes the setting.
    public static let settingsArgument = "--background-settings"
    public static let showSettings = Notification.Name("local.conductor.desktop.showBackgroundSettings")
}

import AppKit
import ServiceManagement

/// The menu agent is the sole login item. Its connections keep the same two
/// services alive when the last Conductor window goes away.
public enum BackgroundAgent {
    /// Older accessory builds predate the menu lock. The headless management
    /// server shares the executable but never adopts the accessory policy.
    @MainActor public static var hasMenuApplication: Bool {
        NSWorkspace.shared.runningApplications.contains {
            !$0.isTerminated && $0.processIdentifier != getpid() &&
                isMenu(executable: $0.executableURL, policy: $0.activationPolicy)
        }
    }

    static func isMenu(executable: URL?, policy: NSApplication.ActivationPolicy) -> Bool {
        guard policy == .accessory, let executable,
              executable.lastPathComponent == "ConductorManagement" else { return false }
        let resolved = executable.resolvingSymlinksInPath()
        if ConductorInstallation.family == .metal {
            return resolved == ConductorInstallation.executable("ConductorManagement")
        }
        let directory = resolved.deletingLastPathComponent()
        let app = ConductorInstallation.enclosingApp(of: directory)
        return ConductorInstallation.Family.enclosing(app) == ConductorInstallation.family
    }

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
    public static let showSettings = Notification.Name(
        ConductorInstallation.frontend.rawValue + ".showBackgroundSettings")
}

/// launchd and the approved app fallback can race. Hold this descriptor
/// through the accessory's run loop, including its approval check.
public final class MenuInstance {
    private let descriptor: Int32

    public init?(support: URL = .applicationSupportDirectory) {
        guard let endpoint = try? DaemonEndpoint(.management, support: support) else { return nil }
        let fd = Darwin.open(endpoint.path + ".menu", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            return nil
        }
        descriptor = fd
    }

    deinit { Darwin.close(descriptor) }
}

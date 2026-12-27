import Foundation
import ServiceManagement

/// The menu agent is the sole login item. Its connections keep the same two
/// services alive when the last Conductor window goes away.
public enum BackgroundAgent {
    public static var service: SMAppService {
        .agent(plistName: ConductorInstallation.menuPlistName)
    }

    // Launch arguments reach a new instance. An existing instance listens for
    // the same request addressed to its process ID. Neither changes the setting.
    public static let settingsArgument = "--background-settings"
    public static let showSettings = Notification.Name("local.conductor.desktop.showBackgroundSettings")
}

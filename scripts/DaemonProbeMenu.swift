import ConductorCore
import Foundation

// Linked in place of AppKit and ServiceManagement for the smoke test only.
// The real management entry point still handles normal daemon mode.
@MainActor enum DaemonMenu {
    static func run() {
        let home = URL(filePath: ProcessInfo.processInfo.environment["HOME"]!).resolvingSymlinksInPath()
        guard home.lastPathComponent.hasPrefix("conductor-smoke."),
              URL.applicationSupportDirectory.resolvingSymlinksInPath().path.hasPrefix(home.path + "/") else { exit(1) }
        DaemonRuntime.shared.start()
        let limit = Date().addingTimeInterval(60)
        while Date() < limit && FileManager.default.fileExists(atPath: home.path)
                && !FileManager.default.fileExists(atPath: home.appending(path: "stop-menu").path) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        DaemonRuntime.shared.stop()
    }
}

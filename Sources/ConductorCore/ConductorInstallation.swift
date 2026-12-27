import Foundation
import MachO

/// Resolve tools and resources from the running copy, including a renamed or
/// relocated app. launchd can supply a bare executable name in argv[0].
public enum ConductorInstallation {
    public static let menuPlistName = "local.conductor.desktop.menu.plist"

    private static let directory: URL = {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        let result = _NSGetExecutablePath(&path, &size)
        precondition(result == 0)
        return URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil)
            .resolvingSymlinksInPath().deletingLastPathComponent()
    }()

    public static func executable(_ name: String) -> URL {
        directory.appendingPathComponent(name)
    }

    public static let appURL = enclosingApp(of: directory)

    static func enclosingApp(of directory: URL) -> URL? {
        let contents = directory.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        guard directory.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents",
              app.pathExtension == "app" else { return nil }
        return app
    }

    // Never fall back to SwiftPM's build-tree resource path inside a packaged app.
    static let coreResources: Bundle? = {
        guard let appURL else { return .module }
        return Bundle(url: appURL.appendingPathComponent("Contents/Resources/Conductor_ConductorCore.bundle"))
    }()
}

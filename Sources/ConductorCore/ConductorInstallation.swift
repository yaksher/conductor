import Foundation
import MachO

/// Resolve tools and resources from the running copy, including a renamed or
/// relocated app. launchd can supply a bare executable name in argv[0].
public enum ConductorInstallation {
    // Helpers may have a different Bundle.main. Resolve their enclosing app
    // from the kernel executable path, including for a launchd menu launch.
    enum Family: String {
        case desktop = "local.conductor.desktop"
        case metal = "local.conductor.metal"

        var appName: String { self == .metal ? "ConductorMetal" : "Conductor" }
        var menuPlist: String { rawValue + ".menu.plist" }

        static func enclosing(_ app: URL?) -> Family? {
            guard let app, let bundle = Bundle(url: app), let id = bundle.bundleIdentifier,
                  let family = Family(rawValue: id),
                  bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String == family.appName
            else { return nil }
            return family
        }
    }

    static let family = Family.enclosing(appURL)
    static let unbundledMetal = appURL == nil && runningExecutable.lastPathComponent == Family.metal.appName
    static let frontend: Family = unbundledMetal ? .metal : family ?? .desktop
    package static let displayName = frontend == .metal ? "Conductor Metal" : "Conductor"
    public static let menuPlistName = frontend.menuPlist
    package static let appExecutable = executable(frontend.appName)

    private static let directory = runningExecutable.deletingLastPathComponent()
    private static let runningExecutable: URL = {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        let result = _NSGetExecutablePath(&path, &size)
        precondition(result == 0)
        return URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil)
            .resolvingSymlinksInPath()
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

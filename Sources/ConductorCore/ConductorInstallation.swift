import Foundation
import MachO

/// Resolve tools and resources from the running copy, including a renamed or
/// relocated app. launchd can supply a bare executable name in argv[0].
public enum ConductorInstallation {
    // Helpers may have a different Bundle.main. Resolve their enclosing app
    // from the kernel executable path, including for a launchd menu launch.
    enum Family: String, Sendable {
        var other: Self { self == .desktop ? .metal : .desktop }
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
    package static let displayName = "Conductor"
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

/// Only the two explicit distribution slots form a pair. Relocating the
/// enclosing folder preserves the pairing. Standalone copies stay isolated.
struct DaemonPair: Sendable {
    static let current = DaemonPair(app: ConductorInstallation.appURL, family: ConductorInstallation.family)
    let root: URL

    func bundle(_ family: ConductorInstallation.Family) -> URL {
        root.appending(path: family == .desktop ? "Conductor.app" : "metal/Conductor.app")
    }

    init?(app: URL?, family: ConductorInstallation.Family?) {
        guard let app, let family else { return nil }
        let parent = app.deletingLastPathComponent()
        root = family == .desktop ? parent : parent.deletingLastPathComponent()
        guard bundle(family).path == app.path else { return nil }
        for directory in [root, root.appending(path: "metal")] {
            var metadata = stat()
            guard lstat(directory.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
                  metadata.st_uid == geteuid() || metadata.st_uid == 0,
                  metadata.st_mode & 0o022 == 0 else { return nil }
        }
        for slot in [family, family.other] {
            let url = bundle(slot)
            guard url.resolvingSymlinksInPath().path == url.path,
                  ConductorInstallation.Family.enclosing(url) == slot,
                  Bundle(url: url)?.infoDictionary?["ConductorSharedHostVersion"] as? String == "1"
            else { return nil }
        }
    }

    func resolve(_ executable: URL, identifier: String?, family: ConductorInstallation.Family) -> DaemonPeer? {
        // Security.framework may return /private/tmp or /private/var where
        // Foundation uses /tmp or /var. Still reject symlinks into either slot.
        let expected = bundle(family).appending(path: "Contents/MacOS").appending(path: executable.lastPathComponent)
        guard let peer = DaemonPeer.resolve(name: executable.lastPathComponent, identifier: identifier, family: family),
              executable.standardizedFileURL.path == expected.path,
              executable.resolvingSymlinksInPath().path == expected.path else { return nil }
        return peer
    }
}

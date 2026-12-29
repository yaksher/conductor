import Foundation
import ConductorCore

/// Use the Standard suite directly for compatible keys. The Metal domain
/// retains its own window, reading positions, history and security grants.
enum MetalPreferenceImport {
    static let standardDomain = "local.conductor.desktop"
    static var shared: UserDefaults {
        sharedDefaults(bundleID: Bundle.main.bundleIdentifier, arguments: CommandLine.arguments)
    }

    static func sharedDefaults(bundleID: String?, arguments: [String], domain: String = standardDomain) -> UserDefaults {
        guard bundleID == "local.conductor.metal", !arguments.contains("--demo"),
              !arguments.contains("--benchmark") else { return .standard }
        return UserDefaults(suiteName: domain) ?? .standard
    }

    static let versionKey = "metal.desktopImportVersion"
    static let frameKey = "NSWindow Frame ConductorMetalWindow"

    static func onLaunch(bundleID: String?, arguments: [String], defaults: UserDefaults = .standard,
                         sourceDomain: String = standardDomain) {
        guard bundleID == "local.conductor.metal",
              !arguments.contains("--demo"), !arguments.contains("--benchmark"),
              defaults.integer(forKey: versionKey) < 1 else { return }
        let source = defaults.persistentDomain(forName: sourceDomain) ?? [:]
        func inherit(_ key: String, _ value: Any) {
            if defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
        }

        if let frame = source["NSWindow Frame project"] as? String, validFrame(frame) {
            inherit(frameKey, frame)
        }

        for (key, value) in source {
            if key.hasPrefix("readPosition."), let data = value as? Data,
               let (destination, position) = anchor(key, data: data) {
                inherit(destination, position)
            }
        }
        defaults.set(1, forKey: versionKey)
    }

    static func filtered(project: String, defaults: UserDefaults) -> Bool {
        switch defaults.string(forKey: "conductorStream." + project) {
        case "forYou": true
        case "fullStream": false
        default: !defaults.bool(forKey: "metal.fullStream")
        }
    }

    struct Listing {
        let recent: [String]
        let history: Set<String>
    }

    static func listing(shared: UserDefaults, local: UserDefaults, sessions: [String]) -> Listing {
        let hidden = Set(paths(shared.array(forKey: "hiddenProjects")))
        let live = paths(shared.array(forKey: "recentProjects"))
        // Retire legacy copies once Standard owns a path so a subsequent
        // removal in Standard cannot resurrect it from the old import.
        let owned = hidden.union(live)
        let legacy = paths(local.array(forKey: "metal.recent"))
        let extras = legacy.filter { !owned.contains($0) }
        if extras != legacy { local.set(extras, forKey: "metal.recent") }
        var seen = hidden
        let recent = (live + extras + sessions.sorted()).filter { seen.insert($0).inserted }
        let history = Set(paths(local.array(forKey: "metal.history")))
            .intersection(extras).subtracting(sessions)
        return Listing(recent: recent, history: history)
    }

    private static func validPath(_ path: Substring) -> Bool {
        guard path.first == "/", path.count > 1, !path.contains("\0") else { return false }
        return path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    private static func paths(_ value: Any?) -> [String] {
        (value as? [Any] ?? []).compactMap { $0 as? String }.filter { validPath($0[...]) }
    }

    private static func validFrame(_ frame: String) -> Bool {
        let fields = frame.split(separator: " ")
        let values = fields.compactMap { Int($0) }
        return fields.count == 8 && values.count == 8 && values.allSatisfy { (-100000...100000).contains($0) }
            && values[2] >= 650 && values[3] >= 560 && values[6] > 0 && values[7] > 0
    }

    private struct SavedPosition: Decodable {
        struct Target: Decodable { let id: String; let sequence: Int64; let isForUser: Bool }
        let message: Target
        let offset: Double
    }

    private static func anchor(_ key: String, data: Data) -> (String, Data)? {
        let fields = key.split(separator: ".", maxSplits: 3, omittingEmptySubsequences: false)
        guard fields.count == 4, let filtered = Bool(String(fields[1])), !fields[2].isEmpty,
              !fields[2].contains("/"), !filtered || fields[2] == Agent.mainID,
              validPath(fields[3]), !key.hasSuffix(".latest"),
              let saved = try? JSONDecoder().decode(SavedPosition.self, from: data),
              saved.offset.isFinite, !saved.message.id.isEmpty, saved.message.sequence > 0,
              !filtered || saved.message.isForUser else { return nil }
        let destination = MetalShellPosition.key(project: String(fields[3]), scope: "",
                                                  agent: String(fields[2]), filtered: filtered)
        let position = MetalShellPosition(id: saved.message.id, sequence: saved.message.sequence)
        guard let encoded = try? JSONEncoder().encode(position) else { return nil }
        return (destination, encoded)
    }
}

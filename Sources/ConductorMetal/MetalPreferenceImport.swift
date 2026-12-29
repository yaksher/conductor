import Foundation
import ConductorCore

/// Copy compatible UI preferences once. Never add the other app's domain to the
/// search list: forgotten projects and cleared settings must stay cleared.
enum MetalPreferenceImport {
    static let versionKey = "metal.desktopImportVersion"
    static let frameKey = "NSWindow Frame ConductorMetalWindow"

    static func onLaunch(bundleID: String?, arguments: [String], defaults: UserDefaults = .standard,
                         sourceDomain: String = "local.conductor.desktop") {
        guard bundleID == "local.conductor.metal",
              !arguments.contains("--demo"), !arguments.contains("--benchmark"),
              defaults.integer(forKey: versionKey) < 1 else { return }
        let source = defaults.persistentDomain(forName: sourceDomain) ?? [:]
        func inherit(_ key: String, _ value: Any) {
            if defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
        }

        if let mode = source["appAppearance"] as? String, ["system", "light", "dark"].contains(mode) {
            inherit("appAppearance", mode)
        } else if source["appAppearance"] == nil, source["recentProjects"] is [String] {
            // SwiftUI's implicit default is System. A brand-new install keeps Dark.
            inherit("appAppearance", "system")
        }
        for key in MetalSettingsDefaults.keys {
            if let value = integer(source[key]), ProjectSettings.workerLimitRange.contains(value) { inherit(key, value) }
        }
        if let data = source["newProjectPrompts"] as? Data,
           let library = try? JSONDecoder().decode(PromptLibrary.self, from: data),
           (try? library.validate()) != nil, let validated = try? JSONEncoder().encode(library) {
            inherit("newProjectPrompts", validated)
        }
        if let width = number(source["sidebarWidth"])?.doubleValue, (209...355).contains(width) {
            inherit("metal.sidebarWidth", width)
        }
        if let expanded = source["humanChatExpanded"] as? NSNumber, CFGetTypeID(expanded) == CFBooleanGetTypeID() {
            inherit("humanChatExpanded", expanded.boolValue)
        }
        if let frame = source["NSWindow Frame project"] as? String, validFrame(frame) {
            inherit(frameKey, frame)
        }

        let local = defaults.stringArray(forKey: "metal.recent") ?? []
        let hidden = Set(defaults.stringArray(forKey: "hiddenProjects") ?? [])
        let forgotten = Set(paths(source["hiddenProjects"])).subtracting(local)
        let excluded = hidden.union(forgotten)
        if excluded != hidden { defaults.set(excluded.sorted(), forKey: "hiddenProjects") }
        var seen = excluded
        let recent = (local + paths(source["recentProjects"]).prefix(12)).filter { seen.insert($0).inserted }
        if recent != local { defaults.set(recent, forKey: "metal.recent") }
        // Standard has no history-only mode. Leave Metal's history set intact.
        let hasGlobalStream = defaults.object(forKey: "metal.fullStream") != nil
        for (key, value) in source {
            if key.hasPrefix("widgetRail."), validPath(key.dropFirst("widgetRail.".count)),
               let mode = integer(value), WidgetRail.Mode(rawValue: mode) != nil {
                inherit(key, mode)
            } else if key.hasPrefix("humanChatRead."), validCursor(key),
                      let sequence = integer(value), sequence >= 0 {
                inherit(key, sequence)
            } else if key.hasPrefix("conductorStream."), !hasGlobalStream,
                      validPath(key.dropFirst("conductorStream.".count)),
                      let mode = value as? String, mode == "fullStream" || mode == "forYou" {
                inherit(key, mode)
            } else if key.hasPrefix("readPosition."), let data = value as? Data,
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

    private static func number(_ value: Any?) -> NSNumber? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = number(value) else { return nil }
        return Int(exactly: number)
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

    // Both editions encode project, chat scope, machine and channel as UTF-8
    // length-prefixed strings. Preserve the complete key, including the scope.
    private static func validCursor(_ key: String) -> Bool {
        var bytes = key.dropFirst("humanChatRead.".count).utf8[...]
        for index in 0..<4 {
            guard let colon = bytes.firstIndex(of: 58),
                  let count = Int(String(decoding: bytes[..<colon], as: UTF8.self)), count > 0 else { return false }
            bytes = bytes[bytes.index(after: colon)...]
            guard count <= bytes.count, let part = String(bytes: bytes.prefix(count), encoding: .utf8),
                  index != 0 || validPath(part[...]) else { return false }
            bytes = bytes.dropFirst(count)
        }
        return bytes.isEmpty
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

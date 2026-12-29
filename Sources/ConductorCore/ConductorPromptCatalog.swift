import Foundation
import os

enum ConductorPromptCatalog {
    private static let cache = Cache()

    static func base(model: String?, role: AgentRole) -> String? {
        cache.read(at: location()).base(model: model, role: role)
    }

    static func frontend(model: String?) -> String {
        cache.read(at: location()).frontend(model: model)
    }

    static func location(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let home: URL
        if let path = environment["CODEX_HOME"], !path.isEmpty {
            // A project directory must never become a source of base instructions by accident.
            guard path.hasPrefix("/") else { return nil }
            home = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        }
        return home.appendingPathComponent("models_cache.json")
    }

    struct Cache: Sendable {
        private struct Stamp: Equatable {
            let url: URL
            let device: dev_t
            let inode: ino_t
            let size: off_t
            let seconds: Int
            let nanos: Int

            init?(_ file: FileHandle, at url: URL) {
                var info = stat()
                guard fstat(file.fileDescriptor, &info) == 0,
                      info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                      info.st_mode & 0o022 == 0, (1...8_388_608).contains(info.st_size) else { return nil }
                self.url = url
                device = info.st_dev
                inode = info.st_ino
                size = info.st_size
                seconds = info.st_ctimespec.tv_sec
                nanos = info.st_ctimespec.tv_nsec
            }
        }

        private let last = OSAllocatedUnfairLock<(Stamp, Snapshot)?>(initialState: nil)

        func read(at url: URL?, now: Date = Date()) -> Snapshot {
            guard let url else { return .empty }
            let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { return .empty }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? file.close() }
            guard let stamp = Stamp(file, at: url) else { return .empty }
            let snapshot = last.withLock { entry -> Snapshot in
                if let entry, entry.0 == stamp { return entry.1 }
                guard let data = try? file.read(upToCount: Int(stamp.size) + 1),
                      data.count == stamp.size, Stamp(file, at: url) == stamp else { return .empty }
                let parsed = Snapshot(data: data) ?? .empty
                entry = (stamp, parsed)
                return parsed
            }
            // Allow five minutes of clock skew. Compatible instructions remain
            // available offline even when Codex would refresh its model list.
            return snapshot.fetched.timeIntervalSince(now) <= 300 ? snapshot : .empty
        }
    }

    struct Snapshot: Sendable {
        fileprivate static let empty = Snapshot()
        fileprivate var fetched = Date.distantPast
        private var templates = [String: String]()
        private var sections = [String: String]()
        private var firstSection: String?

        private init() {}

        fileprivate init?(data: Data) {
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let timestamp = root["fetched_at"] as? String,
                  let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(timestamp))
                    ?? (try? Date.ISO8601FormatStyle().parse(timestamp)),
                  let models = root["models"] as? [[String: Any]] else { return nil }
            // Match Native/CodexBridge/ENGINE.md. The model API exposes no
            // active account identity to compare to the cache's opaque identity.
            guard root["client_version"] as? String == "0.178.0", date > Date(timeIntervalSince1970: 0)
            else { return nil }
            fetched = date
            var seen = Set<String>()
            for model in models {
                guard let slug = model["slug"] as? String, !slug.isEmpty else { continue }
                guard seen.insert(slug).inserted else { return nil }
                guard let messages = model["model_messages"] as? [String: Any],
                      let template = messages["instructions_template"] as? String else { continue }
                var text = template
                if text.contains("{{personality}}") {
                    guard text.components(separatedBy: "{{personality}}").count == 2,
                          let variables = messages["instructions_variables"] as? [String: Any],
                          let personality = variables["personality_default"] as? String else { continue }
                    text = text.replacingOccurrences(of: "{{personality}}", with: personality)
                }
                // These two are literal examples of plugin and connector mentions.
                let checked = text.replacingOccurrences(of: "{{plugin_id}}", with: "")
                    .replacingOccurrences(of: "{{connector_id}}", with: "")
                guard !checked.contains("{{") else { continue }
                if text.hasPrefix("You are Codex") { templates[slug] = text }
                if let section = ConductorPromptTemplate.frontend(in: template), !section.contains("{{personality}}") {
                    sections[slug] = section
                    if firstSection == nil, model["visibility"] as? String != "hide" { firstSection = section }
                }
            }
        }

        func base(model: String?, role: AgentRole) -> String? {
            guard let model, let template = templates[model] else { return nil }
            let result = ConductorPromptTemplate.transform(template, role: role)
            return result.hasPrefix("You are Codex") ? nil : result
        }

        func frontend(model: String?) -> String {
            model.flatMap { sections[$0] } ?? firstSection ?? """
            # Frontend Design Guidance
            Follow the project's design system. Give the primary task visual priority through clear typography,
            spacing and contrast. Make layouts responsive and controls keyboard accessible with visible focus.
            Test the main interaction, loading, empty and error states at narrow and wide viewport sizes.
            """
        }
    }
}

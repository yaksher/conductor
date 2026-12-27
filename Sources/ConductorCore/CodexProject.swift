import Foundation
import CryptoKit

/// Each connection may use a different account. Do not cache project IDs across accounts.
enum CodexProject {
    static func resolve(_ root: URL, transport: CodexTransport) async throws -> String {
        try await resolve(root) { method, params in
            try await transport.call(method, params: params)
        }
    }

    static func resolve(_ root: URL, call: (String, JSONValue) async throws -> JSONValue) async throws -> String {
        let folder = root.standardizedFileURL.resolvingSymlinksInPath()
        let invalid = ConductorError("Codex could not confirm the project for this folder. Check your Codex version.")
        func matches(_ row: JSONValue) throws -> Bool {
            guard let roots = row["roots"].array else { throw invalid }
            return try roots.contains { value in
                guard let path = value["path"].string, path.hasPrefix("/") else { throw invalid }
                return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path == folder.path
            }
        }
        var params: JSONValue = ["limit": 100]
        var cursors = Set<String>()
        while true {
            try Task.checkCancellation()
            let page = try await call("project/list", params)
            guard let rows = page["data"].array else { throw invalid }
            for row in rows where try matches(row) {
                guard let id = row["id"].string, !id.isEmpty else { throw invalid }
                return id
            }
            if page["nextCursor"] == .null { break }
            guard let cursor = page["nextCursor"].string, !cursor.isEmpty,
                  cursors.insert(cursor).inserted else { throw invalid }
            params["cursor"] = .string(cursor)
        }
        try Task.checkCancellation()
        // Concurrent local and management providers use the same creation key.
        let digest = SHA256.hash(data: Data(folder.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let created = try await call("project/create", [
            "name": .string(folder.lastPathComponent), "roots": [["path": .string(folder.path)]],
            "idempotencyKey": .string("conductor-" + digest)
        ])["project"]
        guard try matches(created), let id = created["id"].string, !id.isEmpty else { throw invalid }
        return id
    }
}

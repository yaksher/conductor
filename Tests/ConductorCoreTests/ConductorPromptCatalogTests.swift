import XCTest
@testable import ConductorCore

final class ConductorPromptCatalogTests: XCTestCase {
    private let cache = ConductorPromptCatalog.Cache()
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    private func model(_ slug: String, _ section: String = "", suffix: String = "") -> [String: Any] {
        let template = """
        You are Codex, an agent based on GPT-6.

        # Personality
        {{personality}}

        ## Writing style
        Private \(slug) text. plugin://{{plugin_id}} app://{{connector_id}} {"nested":{}}
        \(section)
        # Other
        Private tail. \(suffix)
        """
        return ["slug": slug, "model_messages": ["instructions_template": template,
                "instructions_variables": ["personality_default": "Old personality."]]]
    }

    private func write(_ models: [[String: Any]], version: String? = "0.178.0") throws {
        var root: [String: Any] = ["models": models, "fetched_at": now.ISO8601Format(.init(includingFractionalSeconds: true))]
        root["client_version"] = version
        try JSONSerialization.data(withJSONObject: root).write(to: url, options: .atomic)
    }

    func testExactSelectionAndSectionBoundaries() throws {
        let first = "# Frontend Design Guidance\nFirst."
        let second = "# Frontend Design Guidance\nSecond."
        try write([model("a", first), model("b", second), model("c")])
        let snapshot = cache.read(at: url, now: now)
        XCTAssertNil(snapshot.base(model: nil, role: .worker))
        XCTAssertNil(snapshot.base(model: "b-extra", role: .worker))
        for role in AgentRole.allCases {
            let base = try XCTUnwrap(snapshot.base(model: "b", role: role))
            XCTAssertTrue(base.contains(role.title))
            XCTAssertTrue(base.contains("Private b text. plugin://{{plugin_id}} app://{{connector_id}}"))
            XCTAssertFalse(base.contains("Second."))
            XCTAssertFalse(base.contains("{{personality}}"))
        }
        XCTAssertEqual(snapshot.frontend(model: "b"), second)
        XCTAssertEqual(snapshot.frontend(model: "c"), first)
        XCTAssertEqual(snapshot.frontend(model: nil), first)
    }

    func testRefreshClockSkewOfflineUseAndFallback() throws {
        let fallback = cache.read(at: url, now: now).frontend(model: "a")
        XCTAssertFalse(fallback.isEmpty)
        try write([model("a")], version: nil)
        XCTAssertNil(cache.read(at: url, now: now).base(model: "a", role: .worker))
        try write([model("a")])
        XCTAssertNotNil(cache.read(at: url, now: now).base(model: "a", role: .worker))
        let later = now.addingTimeInterval(100_000)
        XCTAssertNil(cache.read(at: url, now: now.addingTimeInterval(-301)).base(model: "a", role: .worker))
        try write([model("b")])
        let replaced = cache.read(at: url, now: later)
        XCTAssertNotNil(replaced.base(model: "b", role: .worker))
        XCTAssertNil(replaced.base(model: "a", role: .worker))
        XCTAssertEqual(replaced.frontend(model: "b"), fallback)
        try write([model("a")], version: "different")
        XCTAssertNil(cache.read(at: url, now: now).base(model: "a", role: .worker))
        try Data("{".utf8).write(to: url)
        XCTAssertEqual(cache.read(at: url, now: now).frontend(model: "a"), fallback)
    }

    func testUnsupportedAndAmbiguousModels() throws {
        try write([model("a", suffix: "{{unknown}}"), model("b", suffix: "{{missing")])
        let snapshot = cache.read(at: url, now: now)
        XCTAssertNil(snapshot.base(model: "a", role: .worker))
        XCTAssertNil(snapshot.base(model: "b", role: .worker))
        try write([model("a"), model("a")])
        XCTAssertNil(cache.read(at: url, now: now).base(model: "a", role: .worker))
    }

    func testTrustedLocationAndFileLimits() throws {
        XCTAssertNil(ConductorPromptCatalog.location(environment: ["CODEX_HOME": "project"]))
        XCTAssertEqual(ConductorPromptCatalog.location(environment: ["CODEX_HOME": "/tmp/custom"])?.path,
                       "/tmp/custom/models_cache.json")
        XCTAssertEqual(ConductorPromptCatalog.location(environment: [:])?.deletingLastPathComponent().lastPathComponent, ".codex")
        try write([model("a")])
        let link = url.appendingPathExtension("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        defer { try? FileManager.default.removeItem(at: link) }
        XCTAssertNil(cache.read(at: link, now: now).base(model: "a", role: .worker))
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        try file.write(contentsOf: Data(repeating: 32, count: 8_388_608))
        try file.close()
        XCTAssertNil(cache.read(at: url, now: now).base(model: "a", role: .worker))
    }
}

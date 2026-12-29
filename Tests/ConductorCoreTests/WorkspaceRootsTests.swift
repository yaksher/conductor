import Foundation
import XCTest
@testable import ConductorCore

private func workspaceConfiguration() -> ThreadConfiguration {
    ThreadConfiguration(agent: Agent(id: "w", name: "Worker", path: "/main/w", role: .worker),
                        directory: URL(fileURLWithPath: "/tmp"), instructions: "Test",
                        permissions: .init(), tools: [], environment: [:])
}

final class WorkspaceRootsTests: XCTestCase {
    func testOnlyEmbeddedWorkspacePinsBothStarts() {
        var config = workspaceConfiguration()
        func check(embedded: Bool, pinned: Bool, policy: JSONValue) {
            let open = CodexProvider.openParams(config, embedded: embedded)
            let turn = CodexProvider.turnParams(thread: "t", message: .init("go", origin: .user), prompt: "go",
                                                config: config, embedded: embedded)
            let expected: JSONValue? = pinned ? ["/private/tmp"] : nil
            XCTAssertEqual(open.object?["runtimeWorkspaceRoots"], expected)
            XCTAssertEqual(turn.object?["runtimeWorkspaceRoots"], expected)
            XCTAssertEqual(open["config"].object?["sandbox_workspace_write"], pinned ? ["writable_roots": []] : nil)
            XCTAssertEqual(turn["sandboxPolicy"]["type"], policy)
        }
        check(embedded: false, pinned: false, policy: "workspaceWrite")
        check(embedded: true, pinned: true, policy: "workspaceWrite")
        config.permissions.sandbox = .full
        check(embedded: true, pinned: false, policy: "dangerFullAccess")
        config.permissions.sandbox = .readOnly
        check(embedded: true, pinned: false, policy: "readOnly")
        config.permissions.sandbox = .workspace
        config.agent = .main
        check(embedded: true, pinned: false, policy: "readOnly")
    }

    func testResponseRequiresExactlyOneCanonicalRuntimeRootAndNoOtherGrants() {
        let expected = URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath().path
        var response: JSONValue = ["cwd": "/tmp", "runtimeWorkspaceRoots": ["/tmp"],
                                   "sandbox": ["type": "workspaceWrite", "writableRoots": []]]
        func valid() -> Bool { CodexProvider.confirmsWorkspace(response, expected: expected) }
        XCTAssertTrue(valid())
        for roots: JSONValue in [nil, [], ["/"], ["/tmp", "/"], ["/tmp", nil], ["tmp"], ["/tmp\u{0}/x"]] {
            response["runtimeWorkspaceRoots"] = roots
            XCTAssertFalse(valid(), roots.compact)
        }
        response["runtimeWorkspaceRoots"] = [.string(expected)]
        response["sandbox"]["writableRoots"] = ["/"]
        XCTAssertFalse(valid())
        response["sandbox"] = ["type": "dangerFullAccess"]
        XCTAssertFalse(valid())
        response["sandbox"] = ["type": "readOnly"]
        XCTAssertTrue(valid())
        response["cwd"] = "/"
        XCTAssertFalse(valid())
    }
}

extension NativeCodexTests {
    func testUnexpectedNativeRootsUnsubscribeBeforeThreadReuse() async throws {
        let library = try NativeCodexLibrary(executable: fixture(), environment: [:])
        let transport = CodexTransport(nativeLibrary: { library })
        let provider = CodexProvider(transport: transport)
        try await provider.connect()
        addTeardownBlock { await provider.stop() }
        _ = try await transport.call("mode", params: "extraRoot")
        do {
            _ = try await provider.open(workspaceConfiguration())
            XCTFail("Unexpected root accepted")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("workspace roots"), error.localizedDescription)
        }
        let mode = try await transport.call("lastMode", params: [:])
        XCTAssertEqual(mode, "unsubscribed")
        let session = try await provider.open(workspaceConfiguration())
        XCTAssertEqual(session.id, "thread")
    }
}

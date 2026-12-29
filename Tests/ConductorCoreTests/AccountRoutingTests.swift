import Foundation
import XCTest
@testable import ConductorCore

final class AccountRoutingTests: XCTestCase {
    func testLateRoutingDiscoveryPreservesDelegationAndSubsequentAccountChanges() async throws {
        let script = #"""
        import json, select, sys
        def reply(request, result):
            print(json.dumps({"id": request["id"], "result": result}), flush=True)
        def notify(method, params):
            print(json.dumps({"method": method, "params": params}), flush=True)
        reply(json.loads(input()), {"userAgent": "test/1.0"})
        assert json.loads(input())["method"] == "initialized"
        request = json.loads(input())
        assert request["method"] == "account/read"
        reply(request, {"account": {"type": "chatgpt"}, "userId": "owner"})
        notify("account/updated", {"authMode": "chatgpt", "reason": "workspaceRoutingReady"})
        notify("thread/closed", {"threadId": "after-routing"})
        notify("account/updated", {"authMode": None, "planType": None, "reason": None})
        notify("account/updated", {"reason": "futureReason"})
        notify("account/updated", {})
        notify("thread/closed", {"threadId": "done"})
        select.select([sys.stdin], [], [], 10)
        """#
        let transport = CodexTransport(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-I", "-u", "-c", script], validatingInitialAccount: true)
        let provider = CodexProvider(transport: transport)
        try await provider.connect()
        let account = try await provider.account()
        XCTAssertEqual(account?.userID, "owner")

        // Thread notifications delimit the two groups in wire order without sleeps.
        var observed = [String]()
        for await event in provider.events {
            switch event {
            case .accountChanged: observed.append("changed")
            case .threadClosed(let id):
                observed.append(id)
            default: XCTFail("Unexpected provider event")
            }
            if observed.last == "done" { break }
        }
        await provider.stop()
        XCTAssertEqual(observed, ["after-routing", "changed", "changed", "changed", "done"])
    }
}

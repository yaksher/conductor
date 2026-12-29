import XCTest
@testable import ConductorMetal

final class MetalMultiplayerTests: XCTestCase {
    func testHostDefaultsToLoopbackWithAutomaticPort() {
        var form = MetalMultiplayerForm()
        func route(_ port: String, name: String = "Mac") -> MetalMultiplayerForm.Route? {
            form.route(name: name, port: port, destination: "", invite: "", remote: false)
        }
        XCTAssertEqual(route("  "), .host(port: 0, loopback: true))
        XCTAssertEqual(route(" 65535 "), .host(port: 65535, loopback: true))
        XCTAssertNil(route("65536"))
        XCTAssertNil(route("-1"))
        XCTAssertNil(route("auto"))
        XCTAssertNil(route("8123", name: " \n"))
        form.loopback = false
        XCTAssertEqual(route("8123"), .host(port: 8123, loopback: false))
    }

    func testReconnectAlwaysRequiresJoinCredentialsAndIgnoresHostPort() {
        var form = MetalMultiplayerForm()
        func route(_ destination: String, invite: String = "fixture", remote: Bool = true) -> MetalMultiplayerForm.Route? {
            form.route(name: "Mac", port: "invalid", destination: destination, invite: invite, remote: remote)
        }
        XCTAssertNil(route("host.invalid", invite: " \n"))
        XCTAssertNil(route("   "))
        XCTAssertEqual(route(" host.invalid\n"), .direct("host.invalid"))
        form.ssh = true
        XCTAssertEqual(route(" user@host.invalid "), .ssh("user@host.invalid"))
        form.joining = true
        XCTAssertNil(route("", remote: false))
        XCTAssertNil(route("user@host.invalid", invite: "", remote: false))
        XCTAssertEqual(route("user@host.invalid", remote: false), .ssh("user@host.invalid"))
        form.ssh = false
        XCTAssertEqual(route("host.invalid", remote: false), .direct("host.invalid"))
    }
}

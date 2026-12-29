import Foundation
import XCTest
@testable import ConductorCore

final class MetalDaemonIdentityTests: XCTestCase {
    func testSignedPeerMustMatchItsRoleAndFamily() {
        for family in [ConductorInstallation.Family.metal, .desktop] {
            let other: ConductorInstallation.Family = family == .metal ? .desktop : .metal
            for (name, suffix, role) in [(family.appName, "", DaemonPeer.app),
                                         ("ConductorHost", ".host", .host),
                                         ("ConductorManagement", ".management", .management)] {
                let id = family.rawValue + suffix
                XCTAssertEqual(DaemonPeer.resolve(name: name, identifier: id, family: family), role)
                XCTAssertNil(DaemonPeer.resolve(name: name, identifier: nil, family: family))
                XCTAssertNil(DaemonPeer.resolve(name: name, identifier: other.rawValue + suffix, family: family))
                XCTAssertNil(DaemonPeer.resolve(name: name, identifier: id, family: other))
            }
            XCTAssertNil(DaemonPeer.resolve(name: other.appName, identifier: family.rawValue, family: family))
            XCTAssertNil(DaemonPeer.resolve(name: "ConductorHost", identifier: family.rawValue, family: family))
        }
    }

    func testRenamingTheBundleDoesNotChangeFamilyAndMismatchedInfoFailsClosed() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for (index, name) in ["ConductorMetal", "Conductor"].enumerated() {
            let app = root.appending(path: "Another Copy \(index).app")
            let contents = app.appending(path: "Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": "local.conductor.metal", "CFBundleExecutable": name,
                        "CFBundlePackageType": "APPL"]
            try PropertyListEncoder().encode(info).write(to: contents.appending(path: "Info.plist"))
            XCTAssertEqual(ConductorInstallation.Family.enclosing(app), index == 0 ? .metal : nil)
            if index == 0 { XCTAssertEqual(try MobileListenerLock.family(enclosing: app), .metal) }
            else { XCTAssertThrowsError(try MobileListenerLock.family(enclosing: app)) }
        }
    }

    func testMetalSocketsArePrivateToEachInstallationAndHome() {
        let home = URL(filePath: "/tmp/example/home")
        let app = URL(filePath: "/tmp/example/Renamed.app")
        let desktop = DaemonEndpoint.socketDirectory(support: home, metalApp: nil)
        let metal = DaemonEndpoint.socketDirectory(support: home, metalApp: app)
        XCTAssertNotEqual(desktop, metal)
        XCTAssertNotEqual(metal, DaemonEndpoint.socketDirectory(support: home, metalApp: URL(filePath: "/tmp/other.app")))
        XCTAssertNotEqual(metal, DaemonEndpoint.socketDirectory(support: home.appending(path: "other"), metalApp: app))
        XCTAssertLessThan((metal + "/management.sock").utf8.count, 104)
    }

    func testMenuRegistrationIsSeparateAndUsesOnlyManagement() throws {
        let family = ConductorInstallation.Family.metal
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let agent = root.appending(path: "Resources/LaunchAgents").appending(path: family.menuPlist)
        let data = try PropertyListSerialization.propertyList(from: Data(contentsOf: agent), format: nil)
        let plist = try XCTUnwrap(data as? [String: Any])
        XCTAssertEqual(plist["Label"] as? String, "local.conductor.metal.menu")
        XCTAssertEqual(plist["BundleProgram"] as? String, "Contents/MacOS/ConductorManagement")
        XCTAssertEqual(plist["ProgramArguments"] as? [String], ["ConductorManagement", "--menu"])
        XCTAssertEqual(plist["AbandonProcessGroup"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? [String: Bool], ["SuccessfulExit": false])
    }
}

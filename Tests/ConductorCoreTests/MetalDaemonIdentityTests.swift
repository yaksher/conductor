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

    func testPairedLayoutAndNamespaces() throws {
        let root = URL.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let desktop = root.appending(path: "Conductor.app")
        let metal = root.appending(path: "metal/Conductor.app")
        func install(_ app: URL, family: ConductorInstallation.Family) throws {
            let contents = app.appending(path: "Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": family.rawValue, "CFBundleExecutable": family.appName,
                        "CFBundlePackageType": "APPL", "ConductorSharedHostVersion": "1"]
            try PropertyListEncoder().encode(info).write(to: contents.appending(path: "Info.plist"))
        }
        try install(desktop, family: .desktop)
        XCTAssertNil(DaemonPair(app: desktop, family: .desktop))
        try install(metal, family: .metal)
        let first = try XCTUnwrap(DaemonPair(app: desktop, family: .desktop))
        let second = try XCTUnwrap(DaemonPair(app: metal, family: .metal))
        let host = DaemonEndpoint.pairedDirectory(first, support: root, role: .host, target: .desktop)
        XCTAssertEqual(host, DaemonEndpoint.pairedDirectory(second, support: root, role: .host, target: .metal))
        XCTAssertNotEqual(host, DaemonEndpoint.socketDirectory(support: root, metalApp: nil))
        XCTAssertNotEqual(host, DaemonEndpoint.pairedDirectory(second, support: metal, role: .host, target: .metal))
        XCTAssertNotEqual(DaemonEndpoint.pairedDirectory(first, support: root, role: .management, target: .desktop),
                          DaemonEndpoint.pairedDirectory(second, support: root, role: .management, target: .metal))
        let executable = metal.appending(path: "Contents/MacOS/ConductorMetal")
        XCTAssertEqual(first.resolve(executable, identifier: "local.conductor.metal", family: .metal), .app)
        let mac = executable.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
        try Data().write(to: executable)
        let physical = try XCTUnwrap(realpath(executable.path, nil))
        defer { free(physical) }
        let peerURL = URL(fileURLWithFileSystemRepresentation: physical, isDirectory: false, relativeTo: nil)
        XCTAssertEqual(first.resolve(peerURL, identifier: "local.conductor.metal", family: .metal), .app)
        let alias = root.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: mac)
        XCTAssertNil(first.resolve(alias.appending(path: "ConductorMetal"), identifier: "local.conductor.metal", family: .metal))
        XCTAssertNil(first.resolve(executable, identifier: "local.conductor.desktop", family: .metal))
        XCTAssertNil(first.resolve(root.appending(path: "ConductorMetal"), identifier: "local.conductor.metal", family: .metal))
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: root.path)
        XCTAssertNil(DaemonPair(app: metal, family: .metal))
    }

    func testStandaloneMetalSocketsArePrivateToEachInstallationAndHome() {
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

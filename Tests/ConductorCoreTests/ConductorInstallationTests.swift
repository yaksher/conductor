import Foundation
import XCTest
@testable import ConductorCore

final class ConductorInstallationTests: XCTestCase {
    func testEnclosingAppUsesTheRunningCopy() {
        let app = URL(fileURLWithPath: "/Applications/Other Copy.app", isDirectory: true)
        let directory = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        XCTAssertEqual(ConductorInstallation.enclosingApp(of: directory), app)
        XCTAssertNil(ConductorInstallation.enclosingApp(of: app.appendingPathComponent("Contents/Resources")))
        XCTAssertNil(ConductorInstallation.enclosingApp(of: URL(fileURLWithPath: "/repo/.build/debug")))
    }

    func testShellUsesSiblingCLI() throws {
        let mailbox = try ShellMailbox()
        let location = ProjectLocation(root: mailbox.directory, storage: mailbox.directory)
        let environment = mailbox.environment(location: location, agentID: "worker")
        let running = try XCTUnwrap(Bundle.main.executableURL).resolvingSymlinksInPath()
        let expected = running.deletingLastPathComponent().appendingPathComponent("conductorctl")
        XCTAssertEqual(environment["CONDUCTOR_CTL"], expected.path)
    }

    func testLaunchAgentOnlyStartsTheMenuClient() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("Resources/LaunchAgents")
            .appendingPathComponent(ConductorInstallation.menuPlistName)
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        let agent = try XCTUnwrap(plist as? [String: Any])
        XCTAssertEqual(agent["Label"] as? String, url.deletingPathExtension().lastPathComponent)
        XCTAssertEqual(agent["BundleProgram"] as? String, "Contents/MacOS/ConductorManagement")
        XCTAssertEqual(agent["ProgramArguments"] as? [String], ["ConductorManagement", "--menu"])
        XCTAssertEqual(agent["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(agent["KeepAlive"] as? [String: Bool], ["SuccessfulExit": false])
        XCTAssertEqual(agent["AbandonProcessGroup"] as? Bool, true)
    }
}

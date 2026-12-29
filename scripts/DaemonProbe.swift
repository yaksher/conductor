import ConductorCore
import Darwin
import Foundation

/// A temporary app client. Each phase runs in a different process.
@main @MainActor struct DaemonProbe {
    static let offline = ProcessInfo.processInfo.environment["CONDUCTOR_PROBE_MODE"] == "--offline"
    static let home = URL(filePath: ProcessInfo.processInfo.environment["HOME"]!).resolvingSymlinksInPath()
    static let project = ProjectLocation(root: home.appending(path: "project"))
    static let pidFile = home.appending(path: "services.json")

    static func require(_ condition: Bool, _ failure: String) throws {
        if !condition { throw ConductorError(failure) }
    }

    static func wait(_ failure: String, until condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        repeat {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline
        throw ConductorError(failure)
    }

    static func checkWriter(held: Bool) throws {
        let fd = open(project.storage.appending(path: "writer.lock").path, O_RDWR | O_NOFOLLOW)
        try require(fd >= 0, "Missing project writer lock")
        defer { close(fd) }
        let result = flock(fd, LOCK_EX | LOCK_NB)
        try require(held ? result == -1 && errno == EWOULDBLOCK : result == 0, "Wrong writer lock state")
    }

    static func services(menu: Bool) async throws -> [Int32] {
        var pids: [Int32] = []
        try await wait("Expected app and menu leases did not converge") {
            let host = try await DaemonRuntime.status(.host)
            let management = try await DaemonRuntime.status(.management)
            let embedded = ProcessInfo.processInfo.environment["CONDUCTOR_CODEX_BACKEND"] == "embedded"
            try require(host.embeddedCodex == embedded && management.embeddedCodex == embedded,
                        "Unexpected Codex backend in host or management")
            pids = [host.pid, management.pid]
            return host.hasApp && management.hasApp && host.hasMenu == menu && management.hasMenu == menu
        }
        try require(Set(pids + [getpid()]).count == 3 && pids.allSatisfy { $0 > 1 }, "Expected two separate helpers")
        return pids
    }

    static func receive(_ post: BoardPost, in client: ProjectClient) async throws {
        for await event in client.events {
            if case .post(let received) = event, received.id == post.id { return }
        }
        throw ConductorError("Client event stream ended before the board post arrived")
    }

    // Proxy mode binds only to IPv4 loopback. No phone, proxy or TLS identity is needed.
    static func startMobile() async throws {
        let mobile = MobileClient(projectID: project.id)
        try require(try await !mobile.status().running, "Unexpected mobile listener before setup")
        for attempt in 1...3 {
            do {
                let status = try await mobile.start(origin: "https://smoke.example.invalid",
                    port: .random(in: 49152...65535), identity: nil, approvals: false)
                try require(status.running, "Mobile listener failed to start")
                return
            } catch where attempt < 3 { continue } // Another local app may have the port.
        }
    }

    static func host(_ pids: [Int32]) async throws {
        let first = try await ProjectClient.open(project)
        let second = try await ProjectClient.open(project)
        defer { first.detach(); second.detach() }
        if !offline { try await first.hostMultiplayer(name: "Smoke", port: 0, loopbackOnly: true) }
        let post = try await first.post("Before detach")
        try await receive(post, in: first)
        try await receive(post, in: second)
        if !offline {
            try await startMobile()
            // Simulate leaving with the pairing sheet open. Never display or use its code.
            let mobile = MobileClient(projectID: project.id)
            _ = try await mobile.issuePairing()
            try require(try await mobile.status().pairingExpiresAt != nil, "No pending pairing before app exit")
        }
        try checkWriter(held: true)
        let menu = Process()
        menu.executableURL = ConductorInstallation.executable("ConductorManagement")
        menu.arguments = ["--menu"]
        try menu.run()
        try require(try await services(menu: true) == pids, "Menu replaced running services")
        try require(await DaemonRuntime.menuConnected(), "Menu readiness check failed before app quit")
        try JSONEncoder().encode(pids).write(to: pidFile)
    }

    static func verify(reconnecting: Bool, pids: [Int32]) async throws {
        let previous = try JSONDecoder().decode([Int32].self, from: Data(contentsOf: pidFile))
        let live = try await DaemonRuntime.openProjects()
        if reconnecting {
            try require(pids == previous && live == [project.id], "Lost running project on app exit")
        } else {
            try require(live.isEmpty, "Cold start unexpectedly opened a project")
        }
        let client = try await ProjectClient.open(project)
        defer { client.detach() }
        let state = try await client.snapshot()
        let posts = try await client.posts()
        let mobile = MobileClient(projectID: project.id)
        let status = try await mobile.status()
        if offline {
            try require(!status.running && state.multiplayer.mode == .solo, "Offline fixture started a listener")
        }
        try require(posts.map(\.text) == ["Before detach"], "Missing or duplicated board post")
        if reconnecting {
            if !offline {
                try require(status.running && !status.allowsApprovals && status.origin == "https://smoke.example.invalid",
                            "Mobile listener did not survive app exit")
                try require(status.pairingExpiresAt == nil && status.devices.isEmpty,
                            "Pending pairing outlived the last app client")
                try require(state.multiplayer.mode == .hosting && state.multiplayer.invite != nil,
                            "Zero-peer multiplayer session ended on detach")
            }
            try Data().write(to: home.appending(path: "stop-menu"))
            try require(try await services(menu: false) == pids, "Menu exit restarted a service")
            try await Task.sleep(for: .seconds(7))
            try require(try await services(menu: false) == pids, "App lease lost after menu exit")
            try require(await !DaemonRuntime.menuConnected(), "Stale menu readiness after menu exit")
            if !offline {
                try require(try await mobile.status().running, "Removing the menu stopped mobile control")
                try await mobile.stop()
                try require(try await !mobile.status().running, "Mobile listener stayed active after stop")
                try require(try await client.snapshot().multiplayer.invite == state.multiplayer.invite,
                            "Hosting changed when the menu closed")
            }
        } else {
            try require(!status.running, "Cold start restored a stale mobile listener")
            try require(state.multiplayer.mode == .solo, "Cold start restored a stale session")
        }
        try checkWriter(held: true)
    }

    static func exercise(_ phase: String) async throws -> [Int32] {
        try require(home.lastPathComponent.hasPrefix("conductor-smoke.") &&
                    project.storage.resolvingSymlinksInPath().path.hasPrefix(home.path + "/"),
                    "Application Support was not isolated")
        DaemonRuntime.shared.start()
        defer { DaemonRuntime.shared.stop() }
        let pids = try await services(menu: phase == "reconnect")
        if phase == "host" {
            try await host(pids)
        } else {
            try await verify(reconnecting: phase == "reconnect", pids: pids)
        }
        return pids
    }

    static func checkShutdown(_ pids: [Int32]) async throws {
        try await wait("Services still running after last client left") {
            pids.allSatisfy { kill($0, 0) == -1 && errno == ESRCH }
        }
        try checkWriter(held: false)
    }

    static func main() async {
        let phase = CommandLine.arguments[1]
        DispatchQueue.global().asyncAfter(deadline: .now() + 45) {
            FileHandle.standardError.write(Data("Timeout during \(phase)\n".utf8))
            exit(1)
        }
        do {
            let pids = try await exercise(phase)
            if phase != "host" { try await checkShutdown(pids) }
            print("Passed \(phase)")
        } catch {
            FileHandle.standardError.write(Data("Failed \(phase): \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}

import ConductorCore
import Foundation

extension DaemonProbe {
    /// Both processes use one disposable home. Only the first gets a test
    /// menu. Both use independent loopback listeners. Neither GUI nor a system login item is launched.
    static func pair(_ phase: String, pids: [Int32]) async throws {
        let mobile = MobileClient()
        if phase == "join" {
            let first = try JSONDecoder().decode([Int32].self, from: Data(contentsOf: pidFile))
            try require(pids[0] == first[0] && pids[1] != first[1], "Wrong shared host or management PID")
            try require(await !DaemonRuntime.menuConnected(), "Foreign menu was reported as connected")
            try require(try await DaemonRuntime.openProjects().isEmpty, "Foreign projects were restored")
            let active: Bool = try await DaemonRPC.call(.host, "runtime.activity", DaemonEmpty())
            try require(active, "Second edition missed activity before opening a project")
            let client = try await ProjectClient.open(project)
            defer { client.detach() }
            try await startMobile(origin: "https://joining.example.invalid")
            try require(try await client.posts().map(\.text) == ["First"], "Missing initial board post")
            let post = try await client.post("Joined")
            try await receive(post, in: client)
            try await wait("First edition did not release its leases") {
                FileManager.default.fileExists(atPath: home.appending(path: "detached").path)
            }
            try require(try await services(menu: false) == pids, "Shared host restarted")
            try require(try await mobile.status().running, "The first edition stopped the second listener")
            try await mobile.stop()
            try checkWriter(held: true)
            try require(try await client.posts().map(\.text) == ["First", "Joined"], "Board diverged")
            print("Shared host \(pids[0]), independent management \(first[1]) and \(pids[1])")
            return
        }

        let client = try await ProjectClient.open(project)
        defer { client.detach() }
        try await client.post("First")
        try await startMobile()
        let menu = Process()
        menu.executableURL = ConductorInstallation.executable("ConductorManagement")
        menu.arguments = ["--menu"]
        try menu.run()
        try require(try await services(menu: true) == pids, "Menu replaced a helper")
        try JSONEncoder().encode(pids).write(to: pidFile)
        let other = Process()
        other.executableURL = URL(filePath: CommandLine.arguments[2])
        other.arguments = ["join"]
        other.terminationHandler = { _ in client.detach() }
        try other.run()
        var received = false
        for await event in client.events {
            if case .post(let post) = event, post.text == "Joined" {
                received = true
                break
            }
        }
        try require(received, "Client event stream ended before the second post arrived")
        try require(try await mobile.status().running, "First listener stopped when the other app joined")
        try Data().write(to: home.appending(path: "stop-menu"))
        try require(try await services(menu: false) == pids, "Unexpected menu after detach")
        client.detach()
        DaemonRuntime.shared.stop()
        try await wait("First edition listener survived its last lease") { try await !mobile.status().running }
        try checkWriter(held: true)
        try Data().write(to: home.appending(path: "detached"))
        try await wait("Second edition did not exit") { !other.isRunning }
        try require(other.terminationStatus == 0, "Second edition failed")
    }
}

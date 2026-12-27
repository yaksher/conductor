import Foundation

extension ProjectEngine {
    /// A sync moves only committed history into the recipient's isolated refs.
    /// A worker always gets a new clean tree. Existing checkouts stay untouched.
    public func syncMultiplayer(machineID: String? = nil) async throws {
        try writable()
        let targets = multiplayer.status.peers.filter { $0.connected && (machineID == nil || $0.id == machineID) }
        guard multiplayer.status.mode == .hosting, !targets.isEmpty else {
            throw ConductorError("Select a connected machine on the host.")
        }
        do {
            for peer in targets {
                _ = try await pushBase(to: peer.id)
                _ = try await request(.sync, from: peer.id)
            }
            multiplayer.status.syncStatus = "Committed history is up to date."
            multiplayer.status.error = nil
            publish()
        } catch {
            multiplayer.status.error = error.localizedDescription
            publish()
            throw error
        }
    }

    func pushBase(to machine: String) async throws -> String {
        guard let channel = multiplayer.channels[machine], multiplayer.status.mode == .hosting else {
            throw ConductorError("The selected machine is offline.")
        }
        // Multiple parallel project_dispatch calls can share a single transport.
        // Take the previous advertised commit only after the preceding send.
        while channel.sendingBase {
            try await Task.sleep(for: .milliseconds(25))
            guard multiplayer.channels[machine] === channel else { throw CancellationError() }
        }
        channel.sendingBase = true
        defer { channel.sendingBase = false }
        let previous = channel.base
        let bundle = try await Task.detached(priority: .utility) { [root = location.root] in
            try MultiplayerGit(root: root).export(at: root, since: previous)
        }.value
        guard multiplayer.channels[machine] === channel else { throw CancellationError() }
        if !bundle.data.isEmpty {
            try send(.git(workspace: "base", commit: bundle.commit, bytes: bundle.data.count), data: bundle.data, to: machine)
        }
        channel.base = bundle.commit
        multiplayer.status.base = bundle.commit
        multiplayer.status.syncStatus = "Shared host commit " + bundle.commit.prefix(12)
        publish()
        return bundle.commit
    }

    func pushWorkspaces(agentID: String? = nil, link: UUID) async throws {
        guard let session = state.participation else { throw CancellationError() }
        let ids = Set(state.agents.values.filter {
            $0.multiplayerSession == session.key && $0.role == .worker && (agentID == nil || $0.id == agentID)
        }.compactMap(\.workspaceID))
        for workspace in state.workspaces where ids.contains(workspace.id) {
            guard let channel = multiplayer.channels["host"], channel.id == link else { throw CancellationError() }
            let since = channel.workspaceTips[workspace.id] ?? workspace.git.base
            let bundle = try await Task.detached(priority: .utility) { [root = location.root] in
                try MultiplayerGit(root: root).export(at: workspace.git.path, since: since)
            }.value
            guard multiplayer.channels["host"]?.id == link else { throw CancellationError() }
            if bundle.data.isEmpty { continue }
            try send(.git(workspace: workspace.id, commit: bundle.commit, bytes: bundle.data.count),
                     data: bundle.data, to: "host")
            channel.workspaceTips[workspace.id] = bundle.commit
        }
    }

    func importGit(_ bundle: MultiplayerBundle, workspace: String, machine: String, link: UUID) async throws {
        let peer = machine == "host" ? MultiplayerRuntime.machineID(state.participation?.key ?? "") : machine
        let ref = try await Task.detached(priority: .utility) { [root = location.root] in
            try MultiplayerGit(root: root).importBundle(bundle, peer: peer, workspace: workspace)
        }.value
        guard let channel = multiplayer.channels[machine], channel.id == link else { throw CancellationError() }
        multiplayer.status.syncStatus = "Received " + bundle.commit.prefix(12) + " at " + ref
        if machine == "host" {
            channel.base = bundle.commit
            multiplayer.status.base = bundle.commit
            if multiplayer.status.mode == .joining {
                multiplayer.status.mode = .joined
                channel.timeout?.cancel()
                reconcileTicketQueues()
                publish()
                multiplayer.joining?.resume()
                multiplayer.joining = nil
                sendPendingResults()
                pump()
            }
        } else {
            for index in multiplayer.status.agents.indices where multiplayer.status.agents[index].machineID == machine &&
                multiplayer.status.agents[index].workspaceID == workspace {
                multiplayer.status.agents[index].ref = ref
            }
        }
        publish()
    }
}

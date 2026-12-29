import AppKit
import ConductorCore

extension Desktop {
    func workspaceMenu(_ action: Action? = nil, choose: @MainActor ([String]) -> Int? = MetalMenu.choose) {
        guard !view.loading else { return }
        let menu = Menu()
        switch action {
        case .recent(let path):
            menu.add("Open") { [self] in handle(.recent(path)) }
            menu.add("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
            menu.add("Remove from Recent") { [self] in
                view.recent.removeAll { $0 == path }
                historyPaths.remove(path)
                var hidden = Set(preferences.stringArray(forKey: "hiddenProjects") ?? [])
                hidden.insert(path)
                preferences.set(hidden.sorted(), forKey: "hiddenProjects")
                preferences.set(view.recent, forKey: "metal.recent")
                preferences.set(Array(historyPaths), forKey: "metal.history")
                view.refresh()
            }
        case .thread(let id):
            guard let agent = view.snapshot.state.agents[id], view.snapshot.permitsSearch(in: id) else { return }
            if view.page == .human, let chat = view.human.primary {
                menu.add("Open Alongside Chat") { [self] in
                    showThread(id)
                    handleHuman(.beside(chat))
                }
            }
            menu.add("Open Thread") { [self] in showThread(id) }
            menu.add("Copy Agent Path") { [self] in handlePage(.copy(agent.path)) }
            if let thread = agent.threadID {
                menu.add("Copy Codex Thread ID") { [self] in handlePage(.copy(thread)) }
            }
            if let engine, view.canPost, !agent.retired, activeAgents.contains(where: { $0.id == id }) {
                if agent.canStartFreshSession {
                    menu.add("New Codex Session…") { [self] in freshSession(agent) }
                }
                menu.add("Send Direct Message…") { [self] in handlePage(.post(id)) }
                func control(_ command: AgentControl) {
                    guard self.engine === engine, self.activeAgents.contains(where: { $0.id == id }) else { return }
                    self.run { try await engine.control(id, command) }
                }
                menu.add(agent.paused ? "Resume Thread" : "Pause Thread") { control(agent.paused ? .resume : .pause) }
                if agent.run != nil { menu.add("Stop Turn") { control(.stop) } }
                if agent.role.canSpawnSubagents {
                    menu.add("Spawn Subagent…") { [self] in
                        createAgent(.subagent, parent: agent, ticket: nil, engine: engine, workspaceID: agent.workspaceID)
                    }
                }
            }
        case .tree(let id):
            guard view.snapshot.localWorkspaceAccess,
                  let tree = view.snapshot.state.workspaces.first(where: { $0.id == id }) else { return }
            menu.add("Show Changes") { [self] in inspectChanges(workspaceID: id) }
            menu.add("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([tree.git.path]) }
            menu.add("Copy Branch") { [self] in handlePage(.copy(tree.git.branch)) }
            menu.add("Copy Path") { [self] in handlePage(.copy(tree.git.path.path)) }
            if view.canManagePages, let client = engine {
                menu.add("Add Worker…") { [self] in handle(.worker(id)) }
                menu.add("Remove Worktree…") { [self, session] in
                    let dialog = Dialog("Remove \(tree.name)?", tree.git.path.path, icon: "trash")
                    dialog.label("This removes the clean checkout and ends its threads. The Git branch \(tree.git.branch) and local message history will remain available. Local changes or untracked files will prevent removal.")
                    guard dialog.confirm("Remove worktree"), self.session === session,
                          view.canManagePages, view.snapshot.localWorkspaceAccess,
                          view.snapshot.state.workspaces.contains(where: {
                              $0.id == id && $0.git.path == tree.git.path && $0.git.branch == tree.git.branch
                          }) else { return }
                    run(creatingAgent: true) { [self] in
                        try await client.removeWorkspace(id)
                        if self.session === session { showThread(Agent.mainID) }
                    }
                }
            }
        default:
            guard view.snapshot.localWorkspaceAccess else { return }
            if view.canManagePages { menu.add("New Worktree and Worker…") { [self] in handle(.worker(nil)) } }
            for tree in view.snapshot.state.workspaces {
                menu.add(tree.name + " · " + tree.git.branch) { [self] in workspaceMenu(.tree(tree.id)) }
            }
        }
        menu.show(choose: choose)
    }
}

extension ProjectSnapshot {
    var localWorkspaceAccess: Bool { !multiplayer.isRemote && multiplayer.mode != .joining }
}

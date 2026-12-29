import AppKit
import ConductorCore

extension MetalSettings {
    func project() {
        let state = snapshot.state
        form.heading("Main checkout")
        form.note(engine.location.root.path)
        let leads = state.orderedAgents.filter { $0.role == .coordinator && !$0.retired && state.isCurrentMember($0) }
        var paths = ["Conductor"] + leads.map(\.path)
        var ids: [String?] = [nil] + leads.map(\.id)
        if let old = draft.settings.workerStopRecipient, !ids.contains(old) {
            paths.append("Conductor (coordinator unavailable)")
            ids.append(old)
        }
        form.choice("Worker stop messages", paths, ids.firstIndex(of: draft.settings.workerStopRecipient) ?? 0) { [self] i in
            draft.settings.workerStopRecipient = ids[i]
            update()
        }
        form.note("Conductor receives the message if the selected coordinator is paused or unavailable.")
        form.heading("Concurrent turns")
        form.limit("Workers", draft.workerLimitText) { [self] in draft.workerLimitText = $0; update() }
        form.limit("Coordinators", draft.coordinatorLimitText) { [self] in draft.coordinatorLimitText = $0; update() }
        form.limit("One-shot subagents", draft.subagentLimitText) { [self] in draft.subagentLimitText = $0; update() }
        form.note("Each active side chat reply uses one subagent slot. The conductor has its own slot. Lowering a limit lets running turns finish.")
        let catalog = snapshot.allModels
        let enabled = draft.settings.enabledModels(from: catalog)
        form.heading("Available models")
        form.button("Reset to automatic", enabled: !draft.settings.modelOverrides.isEmpty) { [self] in
            draft.resetModels(catalog: catalog)
            render()
        }
        if catalog.isEmpty {
            form.note(snapshot.connection == .ready ? "Codex returned no models for this account." :
                      "Models will appear when Codex connects and loads your account’s catalog.")
        } else {
            form.note("Choose the models available in this project. Keep at least one enabled.")
        }
        for model in catalog {
            let on = enabled.contains { $0.id == model.id }
            let name = model.id == model.name ? model.name : model.name + " · " + model.id
            let suffix = draft.settings.modelOverrides[model.id] == nil ? " · Automatic" : ""
            form.check(name + suffix, on: on, enabled: !on || enabled.count > 1) { [self] value in
                draft.setModel(model.id, enabled: value, catalog: catalog)
                render()
            }
        }
        let automatic = ModelOption.automatic(in: enabled).map { "Automatic · " + $0.name } ?? "Automatic"
        model("New workers and coordinators", \.defaultWorker, enabled, automatic)
        let inherit = enabled.contains { $0.id == draft.settings.defaultWorker.model }
        model("One-shot subagents", \.defaultSubagent, enabled, inherit ? "Use worker default" : "Automatic")
        form.note("Automatic prefers a lightweight model from your account. Explicit choices in the composer or a dispatch take priority.")
        form.heading("Local projects")
        form.note("Workers start on separate Git branches from the current commit. Ticket edits are committed automatically to .conductor/tasks in your main checkout. Messages and worktrees stay on this Mac.")
        form.button("Show local project data") { [self] in NSWorkspace.shared.activateFileViewerSelecting([engine.location.storage]) }
    }

    private func model(_ title: String, _ key: WritableKeyPath<ProjectSettings, ModelSelection>,
                       _ models: [ModelOption], _ fallback: String) {
        form.heading(title)
        let value = draft.settings[keyPath: key]
        let index = models.firstIndex { $0.id == value.model }
        form.choice("Model", [fallback] + models.map(\.name), (index ?? -1) + 1, enabled: !models.isEmpty) { [self] i in
            draft.settings[keyPath: key] = ModelSelection(model: i == 0 ? nil : models[i - 1].id)
            render()
        }
        let efforts = index.map { models[$0].efforts } ?? []
        let effort = efforts.firstIndex { $0 == value.effort }
        form.choice("Effort", ["Default"] + efforts.map(\.capitalized), (effort ?? -1) + 1, enabled: !efforts.isEmpty) { [self] i in
            draft.settings[keyPath: key].effort = i == 0 ? nil : efforts[i - 1]
            update()
        }
    }

    func context() {
        form.editor("Standing instructions for all roles", draft.settings.instructions) { [self] in
            draft.settings.instructions = $0
            update()
        }
        form.note("These follow each role’s system prompt.")
        let roles = AgentRole.allCases
        form.choice("Move to role…", ["Choose a role"] + roles.map(\.title), 0) { [self] i in
            guard i > 0 else { return }
            guard let id = draft.settings.moveStandingInstructions(to: roles[i - 1]) else {
                render()
                dialog.problem("Enter standing instructions before moving them to a role.")
                return
            }
            role = roles[i - 1]
            promptID = id
            selectPrompts()
        }
        form.editor("Project memory", draft.settings.memory) { [self] in draft.settings.memory = $0; update() }
        form.note("Included with new turns. Agents can append notes to memory. Avoid sharing secrets.")
        form.heading("Shared files and folders")
        form.button("Add…") { [self] in addFiles() }
        for file in draft.settings.sharedFiles {
            form.note(file)
            form.button("Remove") { [self] in draft.settings.sharedFiles.removeAll { $0 == file }; render() }
        }
        form.note("Shared paths point to the main checkout. Codex also reads the repository’s AGENTS.md instructions.")
    }

    private func addFiles() {
        let panel = NSOpenPanel()
        let root = engine.location.root
        panel.directoryURL = root
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.beginSheetModal(for: dialog.panel) { [self] response in
            guard response == .OK else { return }
            let paths = panel.urls.compactMap { MetalSettingsDefaults.relativePath($0, root: root) }
            for path in paths where !draft.settings.sharedFiles.contains(path) { draft.settings.sharedFiles.append(path) }
            render()
            if paths.count != panel.urls.count { dialog.problem("Choose files or folders inside the main checkout.") }
        }
    }

    func permissions() {
        let p = draft.settings.permissions
        let boxes = Sandbox.allCases
        form.segments("Codex worker sandbox", boxes.map(\.title), boxes.firstIndex(of: p.sandbox)!) { [self] i in
            draft.settings.permissions.sandbox = boxes[i]
            render()
        }
        switch p.sandbox {
        case .readOnly: form.note("Commands can inspect files. Edits and network access require additional permission.")
        case .workspace: form.note("Codex can edit files inside the assigned checkout and temporary directories. Network access is off by default.")
        case .full: form.note("Full access removes the Codex sandbox for workers and subagents, including filesystem and network limits.", warning: true)
        }
        let modes = ApprovalMode.allCases
        form.segments("Approval policy", modes.map(\.title), modes.firstIndex(of: p.mode)!) { [self] i in
            draft.settings.permissions.mode = modes[i]
            render()
        }
        switch p.mode {
        case .ask: form.note("Codex sends requests here for you to review.")
        case .autoReview: form.note("Codex reviews eligible actions automatically. Requests that need a person still appear here.")
        case .never: form.note("Codex rejects actions that would require approval. Existing sandbox limits still apply.")
        case .granular:
            form.note("Choose which requests can be reviewed. Unchecked categories are denied.")
            let flags: [(String, WritableKeyPath<PermissionSettings, Bool>)] = [
                ("Sandbox escalation", \.sandboxApproval), ("Command rules", \.rules), ("Skills", \.skills),
                ("Additional permissions", \.requestPermissions), ("MCP requests", \.mcpElicitations),
                ("Use automatic review for eligible requests", \.autoReviewCustom)
            ]
            for (name, key) in flags {
                form.check(name, on: p[keyPath: key]) { [self] in draft.settings.permissions[keyPath: key] = $0; update() }
            }
        }
        form.note("Coordinators always start with a read-only shell. Project tools can still dispatch workers, commit tickets and post messages. Changes apply to future turns. Managed Codex rules may further restrict available permissions.")
    }

    func schedules() {
        form.heading("Local schedules")
        form.button("Add schedule…") { [self] in desktop.handlePage(.schedule(nil)) }
        for schedule in snapshot.state.schedules {
            form.button(schedule.title) { [self] in desktop.handlePage(.schedule(schedule)) }
            form.note((schedule.enabled ? schedule.nextRun.formatted() : "Off") +
                      (schedule.intervalMinutes.map { " · Every \($0) min" } ?? ""))
            form.check("Enabled", on: schedule.enabled) { [self] enabled in
                perform {
                    var edited = schedule
                    edited.enabled = enabled
                    try await self.engine.schedule(edited)
                }
            }
        }
        form.note("Schedules run while this project is open and the Mac is awake. Enable background activity in Global Settings to keep schedules running after you quit. Missed runs are combined when work resumes. Schedule changes are saved immediately.")
    }

    func account() {
        if let account = snapshot.account {
            form.heading("Signed in with ChatGPT")
            form.note([account.email, account.plan?.capitalized, account.workspace].compactMap { $0 }.joined(separator: " · "))
            if !account.windows.isEmpty { form.heading("Codex usage") }
            let now = Date()
            for window in account.windows {
                let period = window.duration.map { minutes in
                    if minutes.isMultiple(of: 1440) { return "\(minutes / 1440)d" }
                    if minutes.isMultiple(of: 60) { return "\(minutes / 60)h" }
                    return "\(minutes)m"
                } ?? window.id.slot.capitalized
                let expired = window.expired(at: now)
                let name = window.name ?? (window.id.bucket == "codex" ? "Codex" : window.id.bucket)
                form.heading(name + " · " + period + (expired ? " · —" : " · \(window.remaining)% left"))
                form.progress(expired ? 0 : window.remaining)
                form.note(expired ? "Reset time passed · awaiting update" :
                          window.resets.map { "Resets " + $0.formatted() } ?? "Reset time unavailable")
            }
        }
        switch snapshot.connection {
        case .signedOut:
            form.button("Sign in with ChatGPT") { [self] in
                perform {
                    let url = try await self.engine.beginLogin()
                    guard NSWorkspace.shared.open(url) else {
                        try await self.engine.cancelLogin()
                        throw ConductorError("Unable to open the ChatGPT sign-in page.")
                    }
                }
            }
        case .signingIn:
            form.note("Complete sign-in in your browser.")
            form.button("Cancel sign-in") { [self] in perform { try await self.engine.cancelLogin() } }
        case .failed(let reason):
            form.note(reason, warning: true)
            form.button("Retry") { [self] in perform { await self.engine.connect() } }
        case .offline, .connecting: form.note("Connecting to local Codex…")
        case .ready: form.button("Refresh account") { [self] in perform { try await self.engine.refreshAccount() } }
        }
        form.note("Conductor uses your existing local Codex sign-in. Only ChatGPT sessions can start turns. Account credentials are managed by Codex.")
        if let binary = CodexTransport.findExecutable() { form.note(binary.path) }
    }
}

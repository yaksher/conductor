import AppKit
import ConductorCore

@MainActor final class ActionPickerChange: NSObject {
    private let update: () -> Void

    init(_ picker: NSPopUpButton?, update: @escaping () -> Void) {
        self.update = update
        super.init()
        picker?.target = self
        picker?.action = #selector(changed)
        update()
    }

    @objc private func changed() { update() }
}

@MainActor final class ActionModelFields: NSObject {
    let models: [ModelOption]
    let model, effort, speed: NSPopUpButton
    let automatic: ModelOption?
    var enabled = true { didSet { updateEnabled() } }

    init(_ dialog: Dialog, models: [ModelOption], current: ModelSelection = .init(),
         fallback: String, useAutomatic: Bool = true) {
        self.models = models
        automatic = useAutomatic ? ModelOption.automatic(in: models) : nil
        dialog.label("Model")
        model = dialog.picker([fallback] + models.map(\.name),
                              selected: (models.firstIndex { $0.id == current.model } ?? -1) + 1)
        dialog.label("Reasoning effort")
        effort = dialog.picker(["Default"])
        dialog.label("Speed")
        speed = dialog.picker(["Default", "Standard", "Fast"])
        super.init()
        model.target = self
        model.action = #selector(changed)
        changed()
        if let index = option?.efforts.firstIndex(where: { $0 == current.effort }) {
            effort.selectItem(at: index + 1)
        }
        if speed.isEnabled { speed.selectItem(at: current.fastMode.map { $0 ? 2 : 1 } ?? 0) }
    }

    private var explicit: ModelOption? {
        let i = model.indexOfSelectedItem - 1
        return models.indices.contains(i) ? models[i] : nil
    }

    private var option: ModelOption? { explicit ?? automatic }

    @objc private func changed() {
        effort.removeAllItems()
        effort.addItems(withTitles: ["Default"] + (option?.efforts ?? []).map { $0.capitalized })
        effort.selectItem(at: 0)
        speed.selectItem(at: 0)
        updateEnabled()
    }

    private func updateEnabled() {
        model.isEnabled = enabled && !models.isEmpty
        effort.isEnabled = enabled && effort.numberOfItems > 1
        speed.isEnabled = enabled && option?.supportsFast == true
    }

    var selection: ModelSelection {
        let efforts = option?.efforts ?? []
        let index = effort.indexOfSelectedItem - 1
        let fast = speed.isEnabled ? speed.indexOfSelectedItem : 0
        return ModelSelection(model: explicit?.id, effort: efforts.indices.contains(index) ? efforts[index] : nil,
                              fastMode: fast == 0 ? nil : fast == 2)
    }
}

enum ActionDestination: Equatable {
    case local, worker(String), machine(String)

    func problem(role: AgentRole, name: String, prompt: String, ticket: Ticket?) -> String? {
        if let ticket, ticket.status.terminal { return "Choose an open ticket." }
        if case .worker = self { return ticket == nil ? "Choose a ticket." : nil }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if ticket == nil && title.isEmpty { return "Enter a name." }
        if title.count > 100 || title.contains(where: \.isNewline) { return "Use a single line of up to 100 characters." }
        if prompt.utf8.count > 256 * 1024 { return "Shorten the assignment to 256 KiB or less." }
        let remote = self != .local
        if (role == .subagent || (remote && ticket == nil)) && prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter a task."
        }
        return nil
    }
}

extension Desktop {
    func createAgent(_ role: AgentRole, parent: Agent, ticket: Ticket?, engine: ProjectEngine, workspaceID: String? = nil) {
        func available() -> Bool {
            guard self.engine === engine, activeAgents.contains(where: { $0.id == parent.id }) else { return false }
            if role == .subagent { return view.canPost && parent.role.canSpawnSubagents && ticket == nil }
            return view.canManagePages && parent.role.isCoordinator
        }
        guard available() else { return }
        let dialog = Dialog(ticket == nil ? "New " + role.title : "Assign ticket",
                            "Reports to " + parent.path, icon: "person.badge.plus")
        var destinations: [ActionDestination] = [.local]
        var labels = ["New " + role.rawValue + " · This Mac"]
        if let ticket {
            dialog.label(ticket.id + " · " + ticket.title)
            for worker in activeAgents where worker.role == .worker {
                destinations.append(.worker(worker.id))
                labels.append(worker.name + " · " + worker.path)
            }
        }
        let session = view.snapshot.multiplayer
        if role == .worker, workspaceID == nil, session.mode == .hosting {
            for peer in session.peers where peer.connected && peer.id != session.machineID {
                destinations.append(.machine(peer.id))
                labels.append("New worker · " + peer.name)
            }
        }
        var picker: NSPopUpButton?
        if destinations.count > 1 {
            dialog.label(ticket == nil ? "Machine" : "Assign to")
            picker = dialog.picker(labels)
        }
        let name = dialog.field("Name")
        name.placeholderString = ticket?.title ?? role.title + " name"
        let trees = view.snapshot.state.workspaces
        var tree: NSPopUpButton?
        if role == .worker || (role == .subagent && parent.id == Agent.mainID) {
            dialog.label(role == .worker ? "Worktree" : "Inspect")
            let fallback = role == .worker ? "New isolated branch from HEAD" : "Main checkout"
            tree = dialog.picker([fallback] + trees.map { $0.name + " · " + $0.id },
                                 selected: (trees.firstIndex { $0.id == workspaceID } ?? -1) + 1)
        }
        if role == .worker {
            dialog.label("Workers start from committed files. Assignments create or update a Git ticket in the main checkout.")
            if destinations.contains(where: { if case .machine = $0 { return true }; return false }) {
                dialog.label("Another Mac starts from the shared base and uses its own model, account and permissions.")
            }
        } else if role == .subagent {
            dialog.label(parent.id == Agent.mainID ? "Read-only task. The result appears in the main chat with its model name." :
                            "One task in " + parent.name + "’s worktree. The result returns to " + parent.name + ".")
        } else {
            dialog.label("Read-only Codex shell with access to all project threads.")
        }
        let models = view.snapshot.models
        let preferred = view.snapshot.state.settings.selection(for: role, models: view.snapshot.allModels)
        let option = models.first { $0.id == preferred.model } ?? ModelOption.automatic(in: models)
        let fields = ActionModelFields(dialog, models: models, fallback: option.map { "Default · " + $0.name } ?? "Project default",
                                       useAutomatic: false)
        let initial = destinations.count > 1 ? "Initial task (required on another Mac)" : "Initial task (optional)"
        dialog.label(ticket != nil ? "Additional instructions (optional)" : role == .subagent ? "Task" : initial)
        let prompt = dialog.text("", edit: true, height: 106)
        func destination() -> ActionDestination { destinations[picker?.indexOfSelectedItem ?? 0] }
        let handler = ActionPickerChange(picker) {
            fields.enabled = destination() == .local
            tree?.isEnabled = fields.enabled
            if case .worker = destination() { name.isEnabled = false } else { name.isEnabled = true }
        }
        dialog.validate = { [self] _ in
            guard available() else { return "The project changed." }
            if let ticket, !view.snapshot.tickets.contains(ticket) { return "The ticket changed. Reopen it to continue." }
            switch destination() {
            case .machine(let id):
                let now = view.snapshot.multiplayer
                guard now.mode == .hosting, now.peers.contains(where: { $0.id == id && $0.connected }) else {
                    return "Selected machine disconnected."
                }
            case .worker(let id):
                guard activeAgents.contains(where: { $0.id == id }) else { return "Worker unavailable." }
            case .local: break
            }
            return destination().problem(role: role, name: name.stringValue, prompt: prompt.string, ticket: ticket)
        }
        let actions = [ticket == nil ? "Create " + role.rawValue : "Assign"]
        presentActionForm(dialog, actions: actions, engine: engine, creatingAgent: true) { [self, handler] _ in
            // AppKit does not retain the target of the machine picker.
            _ = handler
            guard available() else { throw ConductorError("The project is read-only.") }
            let index = (tree?.indexOfSelectedItem ?? 0) - 1
            let selected = view.selected
            let target = destination()
            let text = prompt.string
            let title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let assignment = Assignment(name: title.isEmpty ? String((ticket?.title ?? "").prefix(100)) : title,
                                        prompt: text, role: role, parentID: parent.id,
                                        workspaceID: target == .local && trees.indices.contains(index) ? trees[index].id : nil,
                                        ticketID: ticket?.id, model: target == .local ? fields.selection : .init())
            let id: String
            switch target {
            case .worker(let worker):
                guard let ticket else { return }
                try await engine.assign(ticketID: ticket.id, to: worker, prompt: text, from: parent.id)
                id = worker
            case .machine(let machine):
                guard let client = engine.client else { throw ConductorError("Connect to the project host to dispatch.") }
                let remote = try await client.delegate(assignment, machineID: machine)
                if self.engine === engine { notify("Dispatched " + remote.name) }
                return
            case .local:
                let agent = try await engine.delegate(assignment)
                guard self.engine === engine else { return }
                if role == .subagent && parent.id == Agent.mainID {
                    id = parent.id
                    notify("Dispatched " + agent.name)
                } else { id = agent.id }
            }
            if self.engine === engine, view.selected == selected { showThread(id) }
        }
    }
}

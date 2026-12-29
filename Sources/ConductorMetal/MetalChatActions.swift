import AppKit
import ConductorCore

enum MetalChatAction {
    case rich(MetalRichAction), review(PendingApproval), fresh, resume, cancelReply
    case approval(MetalApprovalCard, MetalApprovalAction)
    case moveMention(MetalMentionPicker, Int)
    case context, mention, choose(MetalMentionPicker, Int), remove(URL), toggleQueue, queuePage(Int)
    case editQueued(String), removeQueued(String)
    case importImage(@Sendable (URL) async throws -> URL), error(String)
    case starter(String), enqueue, copy(TranscriptItem), edit(TranscriptItem), reply(TranscriptItem)
    case jump(String), fast(ModelOption), effort(ModelOption), tools, operation(TranscriptItem)
}

extension Desktop {
    func handleChat(_ action: MetalChatAction) {
        switch action {
        case .rich(let action): handleRich(action)
        case .approval(let card, let choice):
            guard let engine, view.chatState.approvalCard === card, view.editable,
                  view.snapshot.approvals.first(where: { $0.agentID == view.selected }) == card.pending,
                  card.actions.contains(choice) else { return }
            review(card.pending, engine: engine, inline: choice)
        case .review(let request):
            guard request.agentID == view.selected,
                  view.snapshot.approvals.contains(where: { $0.lifetimeID == request.lifetimeID }) else { return }
            reviewSelected(request)
        case .fresh: freshSession(view.current)
        case .resume:
            guard let engine, view.editable, !view.snapshot.state.paused, view.snapshot.connection == .ready else { return }
            let id = view.selected
            run { try await engine.control(id, .resume) }
        case .cancelReply:
            view.chatState.reply = nil
            window.makeFirstResponder(view.input)
            view.refresh()
        case .context: showProjectSettings(.context)
        case .mention:
            guard view.editable, !view.input.hasMarkedText() else { return }
            let range = view.input.selectedRange()
            let before = (view.input.string as NSString).substring(to: range.location)
            window.makeFirstResponder(view.input)
            view.input.insertText(before.last?.isWhitespace == false ? " @" : "@", replacementRange: range)
        case .moveMention(let picker, let index):
            guard picker.rows.indices.contains(index) else { return }
            picker.selected = index
            view.refresh()
        case .choose(let picker, let index):
            guard !view.snapshot.multiplayer.isRemote, view.snapshot.multiplayer.mode != .joining else { return }
            picker.choose(index)
            view.refresh()
        case .remove(let url):
            view.files.removeAll { $0 == url }
            view.refresh()
        case .toggleQueue:
            view.chatState.expanded = view.chatState.expanded == view.selected ? nil : view.selected
            view.chatState.offset = 0
            view.refresh()
        case .queuePage(let offset):
            view.chatState.offset = max(0, offset)
            view.refresh()
        case .editQueued(let id):
            guard view.editable, let engine else { return }
            let agent = view.selected
            run { [self] in
                let row = try await engine.replySource(id, in: agent)
                guard self.engine === engine, view.selected == agent,
                      view.current.queue.contains(where: { $0.id == id && $0.origin == .user }) else { return }
                edit(row, queued: true, engine: engine)
            }
        case .removeQueued(let id):
            guard view.editable, let engine else { return }
            let agent = view.selected
            run { try await engine.removeQueued(id, from: agent) }
        case .error(let message): notify(message)
        case .importImage(let save):
            guard view.editable, let location else { return }
            importComposerImage(in: location, save: save)
        case .tools:
            guard view.editable else { return }
            let menu = Menu()
            func add(_ title: String, _ action: Action) {
                menu.add(title) { [self] in view.action?(action) }
            }
            if !view.snapshot.multiplayer.isRemote && view.snapshot.multiplayer.mode != .joining {
                add("Mention Resource (@)",.chat(.mention))
            }
            add("Attach File or Folder…",.attach)
            add("Preview HTML…",.inspect(.html))
            if view.current.role.canSpawnSubagents { add("Spawn Subagent…",.inspect(.spawn)) }
            if view.current.role.isCoordinator {
                add("Add Worker…",.worker(nil))
                add("New Ticket…",.page(.newTicket))
            }
            add("Project Context…",.chat(.context))
            add("Role Prompts…",.inspect(.prompts))
            menu.show()
        case .effort(let model):
            guard let engine, view.editable else { return }
            let agent = view.current
            let menu = Menu()
            for effort in model.efforts {
                menu.add(effort.capitalized) { [self] in
                    var choice = agent.model
                    choice.model = model.id
                    choice.effort = effort
                    run { try await engine.selectModel(choice, for: agent.id) }
                }
            }
            menu.show()
        case .operation(let row):
            let dialog = Dialog(row.kind.rawValue.capitalized,row.timestamp.formatted())
            dialog.text([row.text,row.detail ?? ""].filter { !$0.isEmpty }.joined(separator:"\n\n"),height:300)
            if dialog.show(["Message Actions…"],close:"Close") == 0 { view.action?(.message(row)) }
        case .copy(let row):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(row.text.isEmpty ? row.detail ?? "" : row.text, forType: .string)
        case .jump(let id):
            jumpToMessage(id, in: view.selected)
        case .starter(let text):
            guard view.editable else { return }
            window.makeFirstResponder(view.input)
            view.input.insertText(text, replacementRange: view.input.selectedRange())
        case .enqueue: view.send?(false)
        case .fast(let model):
            guard let engine, view.editable, model.supportsFast == true else { return }
            let agent = view.current
            var selection = agent.model
            selection.model = model.id
            selection.fastMode = selection.fastMode != true
            run { try await engine.selectModel(selection, for: agent.id) }
        case .edit(let row):
            guard let engine, view.editable, row.agentID == view.selected, row.canReply else { return }
            let queued = view.current.queue.contains { $0.id == row.id && $0.origin == .user }
            edit(row, queued: queued, engine: engine)
        case .reply(let row):
            guard view.editable, row.agentID == view.selected, row.canReply else { return }
            view.chatState.reply = ReplyReference(row, in: view.current)
            window.makeFirstResponder(view.input)
            view.refresh()
        }
    }

    @discardableResult
    func importComposerImage(in location: ProjectLocation, save: @escaping @Sendable (URL) async throws -> URL) -> Task<Void, Never> {
        let agent = view.selected
        let state = view.chatState
        state.owner = view
        state.imports[agent, default: 0] += 1
        view.refresh()
        return Task {
            defer {
                state.imports[agent, default: 0] -= 1
                if view.chatState === state { view.refresh() }
            }
            do {
                let url = try await save(location.storage)
                // Thread navigation retains this state. Project and multiplayer scope changes replace it.
                guard view.chatState === state else { return }
                addImportedFile(url, project: location.id, agent: agent)
            } catch {
                guard view.chatState === state else { return }
                if let failure = error as? InspectorMedia.Failure {
                    notify(failure == .tooLarge ? "Pasted image is too large. Attach the file instead." :
                           "Couldn’t read the image. Attach the file instead.")
                } else { notify(error.localizedDescription) }
            }
        }
    }
}

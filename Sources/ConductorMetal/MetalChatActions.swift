import AppKit
import ConductorCore

enum MetalChatAction {
    case starter(String), enqueue, copy(TranscriptItem), edit(TranscriptItem), reply(TranscriptItem)
    case jump(String), fast(ModelOption), effort(ModelOption), tools, operation(TranscriptItem)
}

extension Desktop {
    func handleChat(_ action: MetalChatAction) {
        switch action {
        case .tools:
            guard view.editable else { return }
            let menu = Menu()
            func add(_ title: String, _ action: Action) {
                menu.add(title) { [self] in view.action?(action) }
            }
            add("Attach File…",.attach)
            add("Preview HTML…",.inspect(.html))
            if view.current.role.canSpawnSubagents { add("Spawn Subagent…",.inspect(.spawn)) }
            if view.current.role.isCoordinator {
                add("Add Worker…",.worker(nil))
                add("New Ticket…",.page(.newTicket))
            }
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
            if view.items.jump(to: id) { view.refresh() }
            else { notify("Original message is outside the loaded history.") }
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
            guard let engine, view.editable, row.agentID == view.selected, row.canReply else { return }
            let dialog = Dialog("Reply in this chat")
            dialog.text(row.text, height: 90)
            let answer = dialog.text("", edit: true)
            guard dialog.show(["Send Reply"]) == 0 else { return }
            let body = answer.string
            run { try await engine.submit(body, to: row.agentID, replyingTo: row.id) }
        }
    }
}

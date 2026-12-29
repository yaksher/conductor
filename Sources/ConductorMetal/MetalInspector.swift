import AppKit
import ConductorCore

enum MetalInspectorAction {
    case expand, older, choosePin, pin(ProjectArtifact, Bool), open(ProjectArtifact), menu(ProjectArtifact)
    case command(String, String?), askForWidget
    case spawn, prompts, permissions, changes, finder, html, copy(String)
}

extension Surface {
    func inspectorTip(at point: CGPoint) -> String? {
        guard let index = target(point) else { return nil }
        switch hits[index].1 {
        case .inspector: return "Close inspector"
        case .page(.newTicket): return "Create a ticket"
        case .page(.ticket(let id)):
            return snapshot.tickets.first { $0.id == id }.map { $0.status.title + " · " + $0.title }
        case .inspect(.choosePin): return "Pin a file, folder or app…"
        case .inspect(.open(let file)): return file.url.path
        case .inspect(.pin(let file, let pin)): return (pin ? "Pin " : "Unpin ") + file.name
        case .inspect(.menu(let file)): return "Actions for " + file.name
        case .inspect(.copy(let text)): return "Copy " + text
        case .inspect(.spawn): return "Spawn a subagent"
        case .thread(let id): return snapshot.state.agents[id]?.path
        default: return nil
        }
    }

    func dragURL(_ file: ProjectArtifact) -> URL? {
        guard !snapshot.multiplayer.isRemote, snapshot.multiplayer.mode != .joining else { return nil }
        if let id = file.agentID {
            guard threads.contains(where: { $0.id == id }),
                  !filtered || id != Agent.mainID || file.sourceIsForUser == true else { return nil }
        }
        return file.availableURL
    }

    func drawInspector(_ rect: Rect) {
        let x = rect.minX + 18, end = rect.maxX - 18, width = end - x
        var y = rect.minY + 10 - inspectorScroll
        let agent = current, state = snapshot.state, data = inspectorState
        let writable = !preview && !sample && !loading && data.files != nil && !snapshot.multiplayer.isRemote
            && snapshot.multiplayer.mode != .joining
        func row(_ height: CGFloat, _ inset: CGFloat = 0, _ trailing: CGFloat = 0) -> Rect {
            Rect(x: x + inset, y: y, width: width - inset - trailing, height: height)
        }
        func hit(_ frame: Rect, _ action: Action) {
            let visible = frame.intersection(canvas.clip)
            guard !visible.isEmpty else { return }
            hits.append((visible, action))
            if visible.contains(hover) { canvas.box(frame, backplate, 5) }
        }
        func heading(_ title: String) {
            canvas.label(title, x, y, width, 12, muted, bold: true)
            y += 30
        }
        func separator() {
            canvas.box(row(1), line)
            y += 15
        }
        func link(_ label: String, _ action: MetalInspectorAction, _ icon: String = "") {
            hit(row(23).offsetBy(dx: 0, dy: -3), .inspect(action))
            if !icon.isEmpty { badge(icon, x, y+2, 13, muted) }
            let dx: CGFloat = icon.isEmpty ? 0 : 21
            canvas.label(label, x+dx, y, width-dx, 13, icon.isEmpty ? accent : ink)
            y += 31
        }
        func wrapped(_ value: String, _ left: CGFloat, _ size: CGFloat, _ color: MetalColor, _ maxHeight: CGFloat,
                     bold: Bool = false, trailing: Bool = false) -> CGFloat {
            let text = String(value.prefix(300))
            let bounds = canvas.label(text, left, y, end-left, size, color, bold: bold, wrap: true, measure: true)
            let clip = canvas.clip
            canvas.clip = clip.intersection(row(maxHeight))
            canvas.label(text, trailing ? max(left, end-bounds.width) : left, y, end-left, size, color, bold: bold, wrap: true)
            canvas.clip = clip
            return min(maxHeight, bounds.height)
        }
        func fact(_ title: String, _ value: String) {
            let key = canvas.label(title, x, y, 94, 12, muted)
            y += max(16, wrapped(value, x+key.width+12, 12, ink, 33, trailing: true)) + 14
        }
        func rightButton(_ offset: CGFloat, _ action: Action, _ icon: String, tint: MetalColor = muted) {
            button(Rect(x: end-offset-23, y: y, width: 23, height: 24), action, "", icon, tint: tint)
        }
        func rightLink(_ title: String, _ offset: CGFloat, _ action: Action) {
            let frame = Rect(x: end-offset-65, y: y, width: 65, height: 24)
            hit(frame, action)
            let size = canvas.label(title, 0, 0, 65, 12, measure: true)
            canvas.label(title, frame.maxX-size.width-2, y+4, 65, 12, accent)
        }

        let local = !snapshot.multiplayer.isRemote && snapshot.multiplayer.mode != .joining
        if local {
            let sections = data.sections(self)
            canvas.label(data.expanded ? "All artifacts" : "Artifacts", x, y+3, 115, 13, ink, bold: true)
            rightButton(0, .inspector, "xmark")
            if writable { rightButton(29, .inspect(.choosePin), "plus") }
            if sections.hasMore || data.expanded {
                rightLink(data.expanded ? "See less" : "See all", writable ? 58 : 29, .inspect(.expand))
            }
            y += 30
            func artifacts(_ files: [ProjectArtifact], pinned: Bool) {
                guard !files.isEmpty else { return }
                canvas.label(pinned ? "Pinned" : "Recent in chat", x, y, width, 12, muted, bold: true)
                y += 22
                for file in files {
                    defer { y += 40 }
                    guard row(34).intersects(rect) else { continue }
                    let main = row(34, 0, writable ? 50 : 25)
                    hit(main, .inspect(.open(file)))
                    let imageRect = Rect(x: x, y: y+2, width: 30, height: 30)
                    canvas.box(imageRect, backplate, 6)
                    if let texture = data.thumbnail(file, view: self) {
                        let scale = 30 / CGFloat(max(texture.width, texture.height))
                        canvas.box(imageRect.insetBy(dx: (30-CGFloat(texture.width)*scale)/2,
                                                     dy: (30-CGFloat(texture.height)*scale)/2), MetalColor.white, image: texture)
                    } else { badge(file.kind.inspectorSymbol, x+7, y+9, 15, muted) }
                    canvas.label(file.name, x+38, y+1, main.width-38, 12, ink, bold: true)
                    let missing = data.missing.contains(file)
                    let detail = file.senderName.map { $0 + " · " + file.timestamp.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)) }
                    canvas.label(missing ? "Unavailable" : detail ?? file.url.deletingLastPathComponent().path,
                                 x+38, y+18, main.width-38, 10, missing ? MetalColor.warn : muted)
                    y += 5
                    if writable && (pinned || !missing) {
                        rightButton(25, .inspect(.pin(file, !pinned)), pinned ? "pin.fill" : "pin", tint: pinned ? accent : muted)
                    }
                    rightButton(0, .inspect(.menu(file)), "ellipsis")
                    y -= 5
                }
            }
            artifacts(sections.pins, pinned: true)
            artifacts(sections.recent, pinned: false)
            if let problem = data.problem {
                canvas.label(problem, x, y, width, 11, MetalColor.warn)
                y += 22
            }
            if data.files?.isLoading == true {
                canvas.label("Loading artifacts…", x, y, width, 12, muted)
                y += 22
            } else {
                if sections.pins.isEmpty && sections.recent.isEmpty {
                    canvas.label("Files shared in chat appear here.", x, y, width, 12, muted)
                    y += 22
                    if writable { link("Pin a file or app…", .choosePin); y -= 9 }
                }
                if data.expanded && data.files?.hasEarlier == true { link("Load older artifacts", .older); y -= 9 }
            }
            y += 8
            separator()
        } else {
            canvas.label("Inspector", x, y+3, 115, 13, ink, bold: true)
            rightButton(0, .inspector, "xmark")
            y += 32
        }

        let main = agent.role == .conductor
        canvas.label(main ? "Open tickets" : "Assigned tickets", x, y+4, 140, 12, muted, bold: true)
        rightLink("All tickets", writable ? 30 : 0, .tickets)
        if writable { rightButton(0, .page(.newTicket), "plus") }
        y += 33
        let tickets = snapshot.tickets.lazy.filter { main ? !$0.status.terminal : $0.assignee == agent.id }.prefix(10)
        if tickets.isEmpty {
            canvas.label("No tickets", x, y, width, 12, faint)
            y += 25
        } else {
            let links = data.ticketIndex ?? TicketAgents(snapshot)
            data.ticketIndex = links
            for ticket in tickets {
                badge(ticket.status.icon, x, y+2, 12, ticket.status.tint)
                let height = max(17, wrapped(ticket.title, x+19, 13, ink, 35))
                if row(height).intersects(rect) { hits.append((row(height).intersection(rect), .page(.ticket(ticket.id)))) }
                y += height + 3
                let people = links[ticket]
                if let id = ticket.assignee, !people.contains(where: { $0.id == id }) {
                    canvas.label("Unavailable · " + id, x+16, y, width-16, 11, muted)
                    y += 17
                }
                for person in people {
                    defer { y += 36 }
                    guard row(34).intersects(rect) else { continue }
                    hit(row(34, 16), person.remote == nil ? .thread(person.id) : .network)
                    badge(person.agent.role.inspectorSymbol, x+21, y+4, 11)
                    let size = canvas.label(person.activity, 0, 0, 100, 11, measure: true)
                    canvas.label(person.agent.name, x+38, y+2, width-48-size.width, 12)
                    canvas.label(person.activity, end-size.width-4, y+3, 100, 11, person.tint)
                    canvas.label(person.detail, x+38, y+18, width-42, 10, muted)
                }
                y += 6
            }
        }
        y += 5
        let children = threads.filter { $0.parentID == agent.id }
        if !children.isEmpty || agent.role.canSpawnSubagents {
            separator()
            let spawn = writable && agent.role.canSpawnSubagents && !agent.retired
            canvas.label(agent.role == .worker ? "Subagents" : "Delegated threads", x, y+4, 130, 12, muted, bold: true)
            if spawn { rightButton(0, .inspect(.spawn), "plus") }
            if agent.role.isCoordinator {
                let count = state.paused ? 0 : threads.count {
                    $0.role == .worker && !$0.retired && !$0.paused && $0.run?.interrupting == false
                }
                let text = "\(count) running"
                let size = canvas.label(text, 0, 0, 90, 11, measure: true)
                canvas.label(text, end-size.width-(spawn ? 28 : 0), y+5, 90, 11, muted)
            }
            y += 38
            for child in children {
                defer { y += 31 }
                guard row(20).intersects(rect) else { continue }
                hit(row(23).offsetBy(dx: 0, dy: -3), .thread(child.id))
                badge(child.role.inspectorSymbol, x, y+2, 12)
                canvas.label(child.name, x+18, y, width-38, 13, ink)
                let mark = child.inspectorMark(approval: snapshot.approvals.contains { $0.agentID == child.id })
                if let mark { badge(mark.0, end-12, y+2, 12, mark.1) }
            }
        }
        separator()
        canvas.label("Thread details", x, y, width, 13, ink, bold: true)
        y += 31
        y += wrapped(agent.name, x, 17, ink, 44, bold: true) + 4
        let pathHeight = wrapped(agent.path, x, 11, muted, 47)
        if row(pathHeight).intersects(rect) { hits.append((row(pathHeight).intersection(rect), .inspect(.copy(agent.path)))) }
        y += pathHeight + 14
        fact("Status", agent.status)
        fact("Role", agent.role.title)
        if writable { link("Edit " + agent.role.rawValue + " prompts…", .prompts) }
        let model = snapshot.models.first { $0.id == agent.model.model } ?? ModelOption.automatic(in: snapshot.models)
        let effort = agent.model.effort.flatMap {
            (agent.model.model == nil || agent.model.model == model?.id) && model?.supports($0) == true ? $0 : nil
        } ?? model?.validDefaultEffort
        fact("Model", model?.name ?? "Codex default")
        fact("Effort", effort == "xhigh" ? "Extra high" : effort?.capitalized ?? "Default")
        if let tokens = agent.run?.tokenCount ?? agent.lastTokenCount { fact("Total tokens", tokens.formatted()) }
        separator()
        heading("Permissions")
        let permissions = state.settings.permissions
        fact("Sandbox", permissions.sandbox(for: agent).title)
        fact("Approval", permissions.mode.title)
        if writable { link("Edit permissions…", .permissions) }
        separator()
        heading("Checkout")
        let tree = state.workspace(for: agent)
        let branch = tree?.git.branch ?? (local ? data.branch : "")
        let height = wrapped(branch.isEmpty ? "Main checkout" : branch, x, 12, ink, 68)
        if !branch.isEmpty && row(height).intersects(rect) { hits.append((row(height).intersection(rect), .inspect(.copy(branch)))) }
        y += height + 14
        if let tree { fact("Files cloned", tree.git.clonedFiles.formatted()) }
        if data.files != nil && !sample && local {
            link("Review changes", .changes, "doc.text.magnifyingglass")
            link("Show in Finder", .finder, "folder")
            link("Preview HTML…", .html, "doc.richtext")
        }
        if localWidgets {
            separator()
            heading("Project widgets")
            link("Ask Conductor to create a widget…", .askForWidget, "plus.square")
        }
        inspectorLimit = max(0, y + inspectorScroll + 10 - rect.maxY)
        if inspectorScroll > inspectorLimit { inspectorScroll = inspectorLimit; refresh() }
        if inspectorLimit > 0 && rect.contains(hover) {
            let size = max(24, rect.height * rect.height / (rect.height + inspectorLimit))
            let top = (rect.height-size) * inspectorScroll / inspectorLimit
            canvas.box(Rect(x: rect.maxX-6, y: rect.minY+top, width: 4, height: size), faint, 2)
        }
    }
}

private extension Agent {
    func inspectorMark(approval: Bool) -> (String, MetalColor)? {
        if approval { return ("exclamationmark.circle.fill", MetalColor.warn) }
        if run != nil { return ("circle.dotted", accent) }
        if failure != nil { return ("exclamationmark.triangle", MetalColor.trouble) }
        if paused { return ("pause.fill", muted) }
        if automaticPause != nil { return ("pause.circle", hasUnread ? accent : muted) }
        if waitingForResults { return ("hourglass", muted) }
        if retired { return ("checkmark.circle", MetalColor.success) }
        if !queue.isEmpty { return ("clock", MetalColor.warn) }
        return hasUnread ? ("circle.fill", accent) : nil
    }
}

private extension ProjectArtifact.Kind {
    var inspectorSymbol: String {
        switch self {
        case .image: "photo"
        case .audio: "waveform"
        case .video: "film"
        case .app: "app"
        case .folder: "folder"
        case .file: "doc"
        case .pdf: "doc.richtext"
        }
    }
}
private extension AgentRole {
    var inspectorSymbol: String {
        switch self {
        case .conductor: "waveform"
        case .coordinator: "point.3.connected.trianglepath.dotted"
        case .worker: "bubble.left"
        case .subagent: "arrow.turn.down.right"
        }
    }
}
private extension TicketAgents.Link {
    var activity: String {
        if let remote { return remote.connected ? remote.status : "Disconnected" }
        if needsInput { return "Needs input" }
        switch work {
        case .assigned:
            if agent.run != nil || agent.waitingForResults { return "Assigned" }
            if agent.automaticPause == .idle { return "Auto-paused" }
            if agent.failure != nil || agent.retired || agent.paused { return agent.status }
            return "Idle"
        case .queued:
            if agent.paused { return "Paused" }
            if agent.automaticPause == .blocked { return "Waiting" }
            return "Queued"
        case .active:
            if agent.waitingForResults { return "Waiting" }
            return agent.status
        }
    }

    var detail: String {
        if let remote {
            let location = agent.role.title + " · " + remote.machine
            return remote.connected ? location : location + " · " + remote.status
        }
        if needsInput { return "Waiting for your response" }
        if work == .assigned, agent.run != nil || agent.waitingForResults { return "Busy on other work" }
        if work == .active, agent.waitingForResults { return "Waiting for results" }
        if work == .queued, agent.automaticPause == .blocked { return "Waiting for a ready ticket" }
        if let prompt {
            let summary = prompt.prefix(200).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !summary.isEmpty { return summary }
        }
        return agent.role.title
    }

    var tint: MetalColor {
        if needsInput { return MetalColor.warn }
        if agent.failure != nil && work != .queued { return MetalColor.trouble }
        if work == .active && agent.run != nil && agent.run?.interrupting != true { return MetalColor.success }
        return muted
    }
}

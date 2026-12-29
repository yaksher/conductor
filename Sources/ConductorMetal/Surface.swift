import AppKit
import MetalKit
import ConductorCore

enum MetalPage { case thread, overview, tickets, board, human }

enum Action {
    case human(MetalHumanAction), setup, worktrees, mobile, globalSettings
    case overview, inspector, page(MetalPageAction), inspect(MetalInspectorAction), chat(MetalChatAction)
    case tree(String), history, coordinator, worker(String?), projectSearch, network, sideChat(MetalSideChatAction), settings, ignore
    case open, browse, recent(String), sample, projects, thread(String), stream, pause, stop, control, latest
    case model, send, attach, search, message(TranscriptItem), addAgent, review, usage, retry, tickets, board, more
    case queue, removeFile, sidebar, widget(ProjectWidget, URL?)
}

final class Input: NSTextView {
    var send: ((Bool) -> Void)?
    var mentionKey: ((UInt16) -> Bool)?
    var pasteFiles: ((NSPasteboard) -> Bool)?
    override func paste(_ sender: Any?) {
        if pasteFiles?(.general) != true { super.paste(sender) }
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if sender.draggingPasteboard.availableType(from: [.fileURL]) != nil,
           pasteFiles?(sender.draggingPasteboard) == true { return true }
        return super.performDragOperation(sender)
    }
    var edit: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if !hasMarkedText() {
            let mods = event.modifierFlags.intersection([.shift,.command,.control,.option])
            if mods.isEmpty && mentionKey?(event.keyCode) == true { return }
            if event.keyCode == 126 && string.isEmpty && mods.isEmpty { edit?(); return }
            if [36,76].contains(event.keyCode) && (mods.isEmpty || mods == .command) {
                send?(mods.isEmpty)
                return
            }
        }
        super.keyDown(with: event)
    }
}

@MainActor final class Surface: MTKView, MTKViewDelegate, NSTextViewDelegate {
    let canvas: Canvas
    let input = Input()
    let scroll = NSScrollView()
    let usageState = MetalUsageState()
    weak var mobileControl: MetalMobileControl?
    var human = MetalHumanChat()
    var reconnecting = false
    var workspaceContext: ((Action) -> Void)?
    var items = Transcript()
    var snapshot = ProjectSnapshot() { didSet { inspectorState.ticketIndex = nil } }
    var projectName = ""
    var recent = [String]()
    var selected = Agent.mainID
    var filtered = true
    var sample = false
    var preview = false
    var loading = false
    var sidebar = true
    weak var projectPicker: MetalProjectPicker?
    var sidebarWidth: CGFloat = 244
    private var pendingDrag: (ProjectArtifact, CGPoint)?
    var sidebarDrag: CGFloat?
    var sidebarDivider: Rect { sideWidth > 0 ? Rect(x: sideWidth-3, y: 0, width: 7, height: bounds.height) : .zero }
    var collapsedTrees = Set<String>()
    var historyExpanded = false
    var page = MetalPage.thread
    var pages = MetalPages()
    var inspectorState = MetalInspector()
    var chatState = MetalChat()
    var sideChat = MetalSideChat()
    var sideChatVisible = false
    var sideChatFrame = Rect.zero
    var sideChatScroll: CGFloat = 0
    var sideChatLimit: CGFloat = 0
    var pageScroll: CGFloat = 0
    var pageLimit: CGFloat = 0
    var pageOffsets = [MetalPage: CGFloat]()
    var inspectorVisible = true
    var inspectorScroll: CGFloat = 0
    var inspectorLimit: CGFloat = 0
    var inspectorFrame = Rect.zero
    var inspectorOverlay = false
    var chatFrame = Rect.zero
    var files = [URL]()
    var status = ""
    var action: ((Action) -> Void)?
    var didDraw: (() -> Void)?
    var widgetMenu: ((ProjectWidget) -> Void)?
    var widgetProjectID: String? {
        didSet {
            guard oldValue != widgetProjectID else { return }
            rail = WidgetRail(projectID: widgetProjectID)
            refresh()
        }
    }
    var rail = WidgetRail(projectID: nil)
    var earlier: (() -> Void)?
    var send: ((Bool) -> Void)?
    var hover = CGPoint(x:-10,y:-10)
    var sideScroll: CGFloat = 0
    var sideLimit: CGFloat = 0
    var sideWidth: CGFloat = 0
    var hits = [(Rect,Action)]()
    var area: NSTrackingArea?
    var threads = [Agent]()
    var current: Agent { snapshot.state.agents[selected] ?? snapshot.state.conductor }
    var remoteMode: Bool { snapshot.multiplayer.isRemote || snapshot.multiplayer.mode == .joining }
    var canControl: Bool { !reconnecting && (!remoteMode || snapshot.multiplayer.mode == .joined) }
    var validThread: Bool {
        if selected == Agent.mainID { return !remoteMode }
        if snapshot.multiplayer.mode == .joining && !snapshot.multiplayer.isRemote { return false }
        return snapshot.state.agents[selected].map(snapshot.state.isCurrentMember) == true
    }
    var editable: Bool {
        page == .thread && !preview && !sample && !projectName.isEmpty && !current.retired &&
            !loading && validThread && canControl
    }
    var canMarkRead: Bool {
        validThread && canControl && page == .thread && !inspectorOverlay && !loading && items.following && current.hasUnread
    }
    var showEditor = false
    var inputRect = Rect.zero
    var live = false
    var redrawQueued = false
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    var windowButtonInset: CGFloat {
        guard let window, window.styleMask.contains(.fullSizeContentView),
              let zoom = window.standardWindowButton(.zoomButton), !zoom.isHiddenOrHasHiddenAncestor else { return 0 }
        return max(86, ceil(convert(zoom.bounds, from: zoom).maxX) + 10)
    }

    init(canvas: Canvas) {
        self.canvas = canvas
        super.init(frame: Rect(x:0,y:0,width:1160,height:770),device:canvas.device)
        isPaused = true
        enableSetNeedsDisplay = true
        colorPixelFormat = .bgra8Unorm
        delegate = self
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.isHidden = true
        input.isRichText = false
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.allowsUndo = true
        input.drawsBackground = false
        input.insertionPointColor = ink.native
        input.textColor = ink.native
        input.font = .systemFont(ofSize: 15)
        input.textContainer?.widthTracksTextView = true
        input.isHorizontallyResizable = false
        input.isVerticallyResizable = true
        input.autoresizingMask = [.width]
        input.maxSize = NSSize(width: 10000,height: CGFloat.greatestFiniteMagnitude)
        input.delegate = self
        input.send = { [weak self] steer in self?.send?(steer) }
        scroll.documentView = input
        addSubview(scroll)
        registerForDraggedTypes([.fileURL])
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }
    required init(coder: NSCoder) { fatalError() }
    func refresh() { needsDisplay = true }
    func textDidChange(_ notification: Notification) { MetalComposerMarkdown.refresh(input); updateMainMentions(); refresh() }
    func textViewDidChangeSelection(_ notification: Notification) { updateMainMentions() }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { refresh() }
    func draw(in view: MTKView) {
        guard let drawable = currentDrawable, bounds.width > 0 else { return }
        canvas.render(drawable.texture, scale: CGFloat(drawable.texture.width)/bounds.width, drawable: drawable, appearance: effectiveAppearance) { paint() }
        layoutEditor()
        projectPicker?.coverEditors()
        if page == .thread && items.needsEarlier { earlier?() }
        didDraw?()
    }

    func layoutEditor() {
        if !showEditor && window?.firstResponder === input { window?.makeFirstResponder(nil) }
        scroll.isHidden = !showEditor
        if showEditor && scroll.frame != inputRect {
            if scroll.frame.width != inputRect.width { refresh() }
            scroll.frame = inputRect
            input.frame.size = CGSize(width: inputRect.width, height: max(input.frame.height, inputRect.height))
            input.minSize = inputRect.size
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let next = NSTrackingArea(rect:.zero, options:[.mouseMoved,.mouseEnteredAndExited,.activeInKeyWindow,.inVisibleRect],
                                  owner:self,userInfo:nil)
        addTrackingArea(next)
        area = next
    }
    func target(_ p: CGPoint) -> Int? { hits.lastIndex { $0.0.contains(p) } }
    override func resetCursorRects() {
        super.resetCursorRects()
        if sideWidth > 0 { addCursorRect(sidebarDivider, cursor: .resizeLeftRight) }
        if !inspectorOverlay && !rail.frame.isEmpty { addCursorRect(rail.divider,cursor:.resizeLeftRight) }
    }
    private func actionTip(at point: CGPoint) -> String? {
        guard let i = target(point) else { return nil }
        switch hits[i].1 {
        case .sidebar: return sideWidth == 0 ? "Show sidebar (⌃⌘S)" : "Hide sidebar (⌃⌘S)"
        case .inspector: return "Toggle inspector (⌥⌘I)"
        case .sideChat(let action): return action.tip
        case .mobile: return "Mobile control"
        case .worktrees: return "Manage worktrees"
        case .projects: return "Switch projects"
        case .pause: return snapshot.state.paused ? "Resume project" : "Pause project"
        case .worker(let id):
            if let tree = snapshot.state.workspaces.first(where: { $0.id == id }) {
                return "Add a worker in " + tree.name
            }
            return "New worktree and worker (⌘N)"
        case .thread(let id):
            guard let agent = snapshot.state.agents[id] else { return nil }
            return agent.path + " · " + displayed(agent).status
        case .settings: return "Project settings and tools (⌘,)"
        case .network: return "Multiplayer · " + snapshot.multiplayer.displayMode
        case .more: return "Thread actions"
        case .inspect(.changes): return "Review changes"
        case .page(.refresh): return "Refresh"
        case .stream: return "Full Stream includes internal messages and tools."
        case .usage: return usageDetail
        default: return nil
        }
    }
    override func mouseMoved(with event: NSEvent) {
        let old = target(hover), previous = hover
        hover = convert(event.locationInWindow, from:nil)
        if old != target(hover) || sidebarDivider.contains(hover) != sidebarDivider.contains(previous) || rail.control(at: previous) != rail.control(at: hover) {
            if inspectorFrame.contains(hover) { toolTip = inspectorTip(at: hover); refresh(); return }
            switch rail.control(at: hover) {
            case .divider: toolTip = "Drag to resize widgets"
            case .layout: toolTip = "Widget layout"
            case .toggle: toolTip = rail.mode == .closed ? "Show widgets" : "Change widget width"
            case nil: toolTip = widget(at: hover).map { $0.name + " · Click to run or drop a file" } ?? actionTip(at: hover)
            }
            refresh()
        }
    }
    override func mouseExited(with event: NSEvent) { hover = .init(x:-1,y:-1); refresh() }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from:nil)
        pendingDrag = nil
        if let i = target(p), case .inspect(.open(let file)) = hits[i].1 {
            pendingDrag = (file, p)
            return
        }
        if sidebarDivider.contains(p) { sidebarDrag = sideWidth-p.x; return }
        if inspectorOverlay && chatFrame.contains(p) && !inspectorFrame.contains(p) {
            action?(.inspector)
            return
        }
        if !inspectorFrame.contains(p), railMouseDown(p, event: event) { return }
        if !inspectorFrame.contains(p), beginRichSelection(at: p) { return }
        if let i = target(p) { action?(hits[i].1) }
        else if p.y < 49 {
            if event.clickCount == 2 { window?.performZoom(nil) }
            else { window?.performDrag(with: event) }
        }
        else if editable && showEditor && chatFrame.contains(p) { window?.makeFirstResponder(input) }
    }
    override func mouseDragged(with event: NSEvent) {
        hover = convert(event.locationInWindow,from:nil)
        if dragRichSelection(to: hover) { return }
        if let (file, origin) = pendingDrag {
            guard hypot(origin.x-hover.x, origin.y-hover.y) > 4 else { return }
            pendingDrag = nil
            guard let url = dragURL(file) else { return }
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(Rect(x: hover.x-16, y: hover.y-16, width: 32, height: 32),
                                  contents: NSWorkspace.shared.icon(forFile: url.path))
            beginDraggingSession(with: [item], event: event, source: self)
            return
        }
        if let sidebarDrag {
            sidebarWidth = min(355, max(209, hover.x + sidebarDrag))
            refresh()
            return
        }
        guard let start = rail.dragStart else { return }
        rail.requested = .snap(start-hover.x)
        refresh()
    }
    override func mouseUp(with event: NSEvent) {
        if finishRichSelection() { return }
        if let (file, _) = pendingDrag {
            pendingDrag = nil
            action?(.inspect(.open(file)))
            return
        }
        if sidebarDrag != nil {
            sidebarDrag = nil
            MetalPreferenceImport.shared.set(sidebarWidth, forKey: "sidebarWidth")
            refresh()
            return
        }
        guard rail.dragStart != nil else { return }
        rail.dragStart = nil
        rail.choose(rail.requested)
        refresh()
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let widget = widgetDrop(sender)?.0
        if rail.drop != widget { rail.drop = widget; refresh() }
        return widget != nil || composerDrop(sender) ? .copy : []
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { rail.drop = nil; refresh() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { rail.drop = nil; refresh() }
        if composerDrop(sender) { return receivePaste(sender.draggingPasteboard) }
        guard let (widget,url) = widgetDrop(sender), let action else { return false }
        action(.widget(widget,url))
        return true
    }
    override func rightMouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from:nil)
        if let i = target(p) {
            switch hits[i].1 {
            case .tree, .thread, .recent: workspaceContext?(hits[i].1); return
            case .inspect(.open(let file)): action?(.inspect(.menu(file))); return
            case .page(.ticket(let id)): action?(.page(.ticketMenu(id))); return
            default: break
            }
        }
        guard !inspectorFrame.contains(p) else { return }
        if let widget = widget(at: p) { widgetMenu?(widget); return }
        if rail.frame.contains(p) { widgetLayoutMenu(event); return }
        if let i = target(p), case .message = hits[i].1 { action?(hits[i].1) }
    }
    override func scrollWheel(with event: NSEvent) {
        let d = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 30)
        let point = convert(event.locationInWindow,from:nil)
        if !inspectorFrame.contains(point), !rail.frame.contains(point), scrollRich(at: point, event: event) { return }
        if human.scroll(point, delta: d) { refresh(); return }
        if sideChatFrame.contains(point) {
            scrollSideChat(at: point, delta: d)
        } else if inspectorFrame.contains(point) {
            inspectorScroll = min(inspectorLimit, max(0, inspectorScroll-d))
        } else if rail.frame.contains(point) {
            rail.offset = min(rail.limit,max(0,rail.offset-d))
        } else if point.x < sideWidth {
            sideScroll = min(sideLimit,max(0,sideScroll-d))
        } else if page != .thread {
            pageScroll = min(pageLimit, max(0, pageScroll-d))
        } else if chatFrame.contains(point) { items.scroll(d) }
        refresh()
    }
}

extension Surface: NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}

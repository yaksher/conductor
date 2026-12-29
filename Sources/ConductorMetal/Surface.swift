import AppKit
import MetalKit
import ConductorCore

enum Action {
    case open, browse, recent(String), sample, projects, thread(String), stream, pause, stop, control, latest
    case model, send, attach, search, message(TranscriptItem), addAgent, review, usage, retry, tickets, board, more
    case queue, removeFile, sidebar, widget(ProjectWidget, URL?)
}

final class Input: NSTextView {
    var send: ((Bool) -> Void)?
    var edit: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if !hasMarkedText() {
            let mods = event.modifierFlags.intersection([.shift,.command,.control,.option])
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
    var items = Transcript()
    var snapshot = ProjectSnapshot()
    var projectName = ""
    var recent = [String]()
    var selected = Agent.mainID
    var filtered = true
    var sample = false
    var preview = false
    var loading = false
    var sidebar = true
    var files = [URL]()
    var status = ""
    var action: ((Action) -> Void)?
    var didDraw: (() -> Void)?
    var widgetMenu: ((ProjectWidget) -> Void)?
    var cancelWidget: (() -> Void)?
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
    var editable: Bool { !preview && !sample && !projectName.isEmpty && !current.retired && !loading }
    var showEditor = false
    var inputRect = Rect.zero
    var live = false
    var redrawQueued = false
    override var isFlipped: Bool { true }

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
        input.insertionPointColor = .white
        input.textColor = .white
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
        appearance = NSAppearance(named: .darkAqua)
    }
    required init(coder: NSCoder) { fatalError() }
    func refresh() { needsDisplay = true }
    func textDidChange(_ notification: Notification) { refresh() }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { refresh() }
    func draw(in view: MTKView) {
        guard let drawable = currentDrawable, bounds.width > 0 else { return }
        canvas.render(drawable.texture, scale: CGFloat(drawable.texture.width)/bounds.width, drawable: drawable) { paint() }
        scroll.isHidden = !showEditor
        if showEditor && scroll.frame != inputRect {
            scroll.frame = inputRect
            input.frame.size = CGSize(width: inputRect.width, height: max(input.frame.height, inputRect.height))
            input.minSize = inputRect.size
        }
        if items.needsEarlier { earlier?() }
        didDraw?()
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
        if !rail.frame.isEmpty { addCursorRect(rail.divider,cursor:.resizeLeftRight) }
    }
    override func mouseMoved(with event: NSEvent) {
        let old = target(hover), previous = hover
        hover = convert(event.locationInWindow, from:nil)
        if old != target(hover) || rail.control(at: previous) != rail.control(at: hover) {
            switch rail.control(at: hover) {
            case .divider: toolTip = "Drag to resize widgets"
            case .layout: toolTip = "Widget layout"
            case .toggle: toolTip = rail.mode == .closed ? "Show widgets" : "Change widget width"
            case nil: toolTip = widget(at: hover).map { $0.name + " · Click to run or drop a file" }
            }
            refresh()
        }
    }
    override func mouseExited(with event: NSEvent) { hover = .init(x:-1,y:-1); refresh() }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from:nil)
        if railMouseDown(p, event: event) { return }
        if let i = target(p) { action?(hits[i].1) }
        else if editable { window?.makeFirstResponder(input) }
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start = rail.dragStart else { return }
        hover = convert(event.locationInWindow,from:nil)
        rail.requested = .snap(start-hover.x)
        refresh()
    }
    override func mouseUp(with event: NSEvent) {
        guard rail.dragStart != nil else { return }
        rail.dragStart = nil
        rail.choose(rail.requested)
        refresh()
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let widget = widgetDrop(sender)?.0
        if rail.drop != widget { rail.drop = widget; refresh() }
        return widget == nil ? [] : .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { rail.drop = nil; refresh() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { rail.drop = nil; refresh() }
        guard let (widget,url) = widgetDrop(sender), let action else { return false }
        action(.widget(widget,url))
        return true
    }
    override func rightMouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from:nil)
        if let widget = widget(at: p) { widgetMenu?(widget); return }
        if rail.frame.contains(p) { widgetLayoutMenu(event); return }
        if let i = target(p), case .message = hits[i].1 { action?(hits[i].1) }
    }
    override func scrollWheel(with event: NSEvent) {
        let d = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 30)
        let point = convert(event.locationInWindow,from:nil)
        if rail.frame.contains(point) {
            rail.offset = min(rail.limit,max(0,rail.offset-d))
        } else if point.x < sideWidth {
            sideScroll = min(sideLimit,max(0,sideScroll-d))
        } else { items.scroll(d) }
        refresh()
    }
}

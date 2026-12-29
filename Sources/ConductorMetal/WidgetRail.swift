import AppKit
import ConductorCore

struct WidgetRail {
    enum Mode: Int {
        case closed, icons, labels
        var width: CGFloat { [18, 50, 170][rawValue] }

        static func fitted(_ available: CGFloat, requested: Mode?) -> Mode {
            if available < 385 { return .closed }
            let mode = requested ?? (available >= 760 ? .labels : available >= 510 ? .icons : .closed)
            return mode == .labels && available < 525 ? .icons : mode
        }

        static func snap(_ width: CGFloat) -> Mode {
            width < 34 ? .closed : width < 110 ? .icons : .labels
        }
    }

    enum Control { case divider, layout, toggle }
    private let key: String?
    var requested: Mode?
    var mode = Mode.closed
    var frame = Rect.zero
    var offset: CGFloat = 0
    var limit: CGFloat = 0
    var dragStart: CGFloat?
    var drop: ProjectWidget?
    var divider: Rect { Rect(x:frame.minX-2,y:frame.minY,width:8,height:frame.height) }
    var layout: Rect { Rect(x:frame.maxX-39,y:frame.minY+12,width:32,height:32) }
    var toggle: Rect { Rect(x:frame.minX+10,y:frame.maxY-45,width:32,height:32) }

    init(projectID: String?) {
        key = projectID.map { "widgetRail." + $0 }
        if let key, let value = MetalPreferenceImport.shared.object(forKey: key) as? Int {
            requested = Mode(rawValue: value)
        }
    }

    mutating func choose(_ value: Mode?) {
        requested = value
        if let key { MetalPreferenceImport.shared.set(value?.rawValue, forKey: key) }
    }

    func control(at point: CGPoint) -> Control? {
        guard !frame.isEmpty else { return nil }
        if divider.contains(point) { return .divider }
        if mode == .closed { return frame.contains(point) ? .toggle : nil }
        if layout.contains(point) { return .layout }
        if toggle.contains(point) { return .toggle }
        return nil
    }

    static func input(from pasteboard: NSPasteboard) -> URL? {
        guard pasteboard.pasteboardItems?.count == 1,
              let urls = pasteboard.readObjects(forClasses:[NSURL.self],
                  options:[.urlReadingFileURLsOnly:true]) as? [URL],
              urls.count == 1, let url = urls.first, url.isFileURL else { return nil }
        return url
    }
}

@MainActor final class WidgetMenuItem: NSMenuItem {
    private let performAction: () -> Void
    init(_ title: String, action: @escaping () -> Void) {
        performAction = action
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func invoke() { performAction() }
}

extension Surface {
    var localWidgets: Bool {
        !projectName.isEmpty && !sample && !preview && !snapshot.multiplayer.isRemote &&
        [.solo, .hosting].contains(snapshot.multiplayer.mode)
    }

    func drawWidgetRail(in body: Rect) -> CGFloat {
        let old = rail.frame
        defer { if old != rail.frame { window?.invalidateCursorRects(for: self) } }
        guard page == .thread, localWidgets, let widgets = snapshot.state.widgets, !widgets.isEmpty else {
            rail.frame = .zero
            rail.drop = nil
            rail.dragStart = nil
            return 0
        }
        rail.mode = .fitted(body.width, requested: rail.requested)
        let width = rail.mode.width, left = body.maxX-width
        rail.frame = Rect(x:left,y:body.minY,width:width,height:body.height)
        canvas.box(rail.frame,MetalColor.panel)
        let control = rail.control(at: hover)
        let active = control == .divider || rail.dragStart != nil
        canvas.box(Rect(x:left+2,y:body.minY,width:active ? 2 : 1,height:body.height),active ? accent : line)
        if rail.mode == .closed {
            canvas.label("chevron.left",left+6,body.midY-6,11,11,control == .toggle ? accent : muted,icon:true)
            return width
        }
        let labels = rail.mode == .labels
        if labels { canvas.label("Widgets",left+17,body.minY+19,width-60,14,ink,bold:true) }
        for (rect, icon, kind) in [(rail.layout, "slider.horizontal.3", WidgetRail.Control.layout),
                                   (rail.toggle, labels ? "chevron.right" : "chevron.left", .toggle)] {
            if control == kind { canvas.box(rect,MetalColor.selection,8) }
            canvas.label(icon,rect.midX-7,rect.midY-7,14,14,muted,icon:true)
        }
        let clip = Rect(x:left+7,y:body.minY+56,width:width-12,height:max(1,body.height-109))
        rail.limit = max(0,CGFloat(widgets.count)*42-4-clip.height)
        rail.offset = min(rail.offset,rail.limit)
        let previous = canvas.clip
        canvas.clip = clip
        for (index, widget) in widgets.enumerated() {
            let rect = Rect(x:clip.minX,y:clip.minY+CGFloat(index)*42-rail.offset,width:clip.width,height:38)
            guard rect.intersects(clip) else { continue }
            let hit = rect.intersection(clip)
            hits.append((hit,.widget(widget,nil)))
            if rail.drop == widget { canvas.box(rect,MetalColor.brandSurface,8) }
            else if hit.contains(hover) { canvas.box(rect,MetalColor.selection,8) }
            let icon = NSImage(systemSymbolName:widget.icon,accessibilityDescription:nil) == nil ? "terminal" : widget.icon
            canvas.label(icon,rect.minX+10,rect.midY-9,18,18,accent,icon:true)
            if labels { canvas.label(widget.name,rect.minX+37,rect.midY-8,rect.width-44,13) }
        }
        canvas.clip = previous
        if rail.limit > 0 {
            let track = clip.height
            let length = max(12,track*track/(track+rail.limit))
            let y = clip.minY+(track-length)*rail.offset/rail.limit
            canvas.box(Rect(x:body.maxX-4,y:y,width:3,height:length),MetalColor.disabled,1.5)
        }
        return width
    }

    func widget(at point: CGPoint) -> ProjectWidget? {
        guard page == .thread, localWidgets, let index = target(point), case .widget(let widget, _) = hits[index].1,
              snapshot.state.widgets?.contains(widget) == true else { return nil }
        return widget
    }

    func railMouseDown(_ point: CGPoint, event: NSEvent) -> Bool {
        switch rail.control(at: point) {
        case .divider: rail.dragStart = point.x + rail.mode.width
        case .layout: widgetLayoutMenu(event)
        case .toggle:
            let available = rail.frame.maxX-sideWidth
            if rail.mode == .icons && available < 525 { rail.choose(.closed) }
            else { rail.choose(rail.mode == .labels || available < 525 ? .icons : .labels) }
            refresh()
        case nil: return false
        }
        return true
    }

    func widgetLayoutMenu(_ event: NSEvent) {
        let menu = NSMenu()
        let choices: [(String, WidgetRail.Mode?)] = [("Automatic width",nil), ("Icons and names",.labels),
                                                     ("Icons only",.icons), ("Collapse",.closed)]
        for (title, mode) in choices {
            let item = WidgetMenuItem(title) { [weak self] in
                self?.rail.choose(mode)
                self?.refresh()
            }
            item.state = mode == rail.requested ? .on : .off
            menu.addItem(item)
        }
        if localWidgets {
            menu.addItem(.separator())
            menu.addItem(WidgetMenuItem("Ask Conductor to Create a Widget…") { [weak self] in
                self?.action?(.inspect(.askForWidget))
            })
        }
        MetalMenu.popUp(menu, at: convert(event.locationInWindow, from: nil), in: self)
    }

    func widgetDrop(_ sender: NSDraggingInfo) -> (ProjectWidget, URL)? {
        guard window?.attachedSheet == nil, sender.draggingSourceOperationMask.contains(.copy),
              let widget = widget(at: convert(sender.draggingLocation,from:nil)),
              let url = WidgetRail.input(from: sender.draggingPasteboard) else { return nil }
        return (widget,url)
    }
}

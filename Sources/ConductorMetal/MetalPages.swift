import AppKit
import ConductorCore

enum MetalPageAction {
    case ticket(String), ticketMenu(String), status(String), fold(String), assign(String)
    case newTicket, filters, selectAll, folder, query(String)
    case post(String?), tag(String), older, refresh, copy(String)
    case schedule(ProjectSchedule?), agentMenu(String)
}

extension TicketStatus {
    var title: String {
        switch self {
        case .todo: "To do"
        case .inProgress: "In progress"
        case .blocked: "Blocked"
        case .review: "In review"
        case .done: "Done"
        case .cancelled: "Cancelled"
        }
    }
    var icon: String {
        switch self {
        case .todo: "circle"
        case .inProgress: "circle.lefthalf.filled"
        case .blocked: "exclamationmark.circle"
        case .review: "circle.dotted"
        case .done: "checkmark.circle.fill"
        case .cancelled: "xmark.circle"
        }
    }
    var terminal: Bool { self == .done || self == .cancelled }
    var tint: MetalColor {
        switch self {
        case .todo, .cancelled: faint
        case .inProgress: accent
        case .done: MetalColor.success
        case .blocked: MetalColor.trouble
        case .review: MetalColor.warn
        }
    }
}

/// Build the outline away from SwiftUI's rendering path. Keep ancestors for
/// context without counting them as matches. Avoid recursion for deep trees.
struct MetalOutline: Sendable {
    static let defaultStatuses = Set(TicketStatus.allCases.filter { !$0.terminal })

    struct Row: Identifiable, Sendable {
        var ticket: Ticket
        var depth: Int
        var hasChildren: Bool
        var id: String { ticket.id }
    }
    var rows = [Row]()
    var matching = 0

    init(tickets: [Ticket], query: String, statuses: Set<TicketStatus>, collapsed: Set<String>) {
        guard !statuses.isEmpty else { return }
        let filtered = !query.isEmpty || statuses.count != TicketStatus.allCases.count
        var parents = [String: String]()
        var children: [String: [Ticket]] = [:]
        var included = Set<String>()
        for ticket in tickets {
            if Task.isCancelled { return }
            if let parent = ticket.parentID { parents[ticket.id] = parent }
            children[ticket.parentID ?? "", default: []].append(ticket)
            if filtered {
                guard statuses.contains(ticket.status) else { continue }
                if !query.isEmpty {
                    let fields = [ticket.title, ticket.id, ticket.details, ticket.assignee ?? ""] + ticket.labels
                    guard fields.contains(where: { $0.localizedCaseInsensitiveContains(query) }) else { continue }
                }
                included.insert(ticket.id)
            }
        }
        matching = filtered ? included.count : tickets.count
        if filtered {
            for id in included {
                var current = id
                while let parent = parents[current], included.insert(parent).inserted { current = parent }
            }
        }
        let hideClosed = statuses == Self.defaultStatuses
        var stack = (children[""] ?? []).reversed().map { ($0, 0) }
        while let (ticket, depth) = stack.popLast() {
            if Task.isCancelled { return }
            if filtered && !included.contains(ticket.id) { continue }
            let descendants = children[ticket.id] ?? []
            // In the default view, walk through closed parents in place,
            // even if folded. Other status subsets retain the full ancestry.
            let hidden = hideClosed && ticket.status.terminal
            if !hidden {
                let visibleChildren = !filtered ? !descendants.isEmpty : descendants.contains { included.contains($0.id) }
                rows.append(Row(ticket: ticket, depth: depth, hasChildren: visibleChildren))
                if collapsed.contains(ticket.id) { continue }
            }
            let childDepth = hidden ? depth : depth + 1
            for child in descendants.reversed() { stack.append((child, childDepth)) }
        }
    }
}

@MainActor final class MetalPages: NSObject, NSSearchFieldDelegate {
    var root: URL?
    weak var surface: Surface?
    let ticketsField = NSSearchField()
    let boardField = NSSearchField()
    var statuses = MetalOutline.defaultStatuses { didSet { outline = nil } }
    var collapsed = Set<String>() { didSet { outline = nil } }
    private var source = [Ticket]()
    private var outline: MetalOutline?
    var posts = [BoardPost]()
    var hasOlder = false
    var loading = false
    var failed = false
    var request = UUID()

    override init() {
        super.init()
        ticketsField.placeholderString = "Filter tickets"
        boardField.placeholderString = "Search messages, #tags or agent paths"
        for field in [ticketsField, boardField] {
            field.delegate = self
            field.controlSize = .large
            field.setAccessibilityLabel(field.placeholderString)
            // Keep AppKit's text editor, cancel action and accessible button cells.
            // The surface paints their chrome at the same hit-test coordinates.
            field.focusRingType = .none
            field.isBordered = false
            field.isBezeled = false
            field.drawsBackground = false
            field.textColor = ink.native
            if let cell = field.cell as? NSSearchFieldCell {
                for button in [cell.searchButtonCell, cell.cancelButtonCell].compactMap({ $0 }) {
                    let blank = NSImage(size: button.image?.size ?? NSSize(width: 15, height: 15))
                    button.image = blank
                    button.alternateImage = blank
                }
            }
        }
    }

    func controlTextDidBeginEditing(_ obj: Notification) { surface?.refresh() }
    func controlTextDidEndEditing(_ obj: Notification) { surface?.refresh() }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSSearchField, field.superview != nil else { return }
        surface?.action?(.page(.query(field.stringValue)))
    }

    // The journal returns ascending sequences. Keep the extra oldest row
    // only as a pagination signal. A live post may arrive during the read.
    func acceptPosts(_ rows: [BoardPost], older: Bool, previousSequence: Int64 = 0) {
        let retained = older ? posts : posts.filter { $0.sequence > (rows.last?.sequence ?? previousSequence) }
        posts = Array(rows.suffix(100)) + retained
        hasOlder = rows.count > 100
    }

    func rows(_ tickets: [Ticket]) -> MetalOutline {
        if let outline, source == tickets { return outline }
        source = tickets
        let result = MetalOutline(tickets: tickets, query: ticketsField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                                  statuses: statuses, collapsed: collapsed)
        outline = result
        return result
    }
}

extension Surface {
    var canPost: Bool {
        live && !preview && !loading && !sample && canControl
    }

    var canManagePages: Bool { live && !preview && !loading && !sample && !reconnecting && !remoteMode }

    func hidePageControls() {
        pages.ticketsField.removeFromSuperview()
        pages.boardField.removeFromSuperview()
    }

    func drawPage(_ rect: Rect) {
        let old = canvas.clip
        defer { canvas.clip = old }
        guard rect.width > 0, rect.height > 0 else { hidePageControls(); return }
        guard page != .human, page != .thread else { hidePageControls(); return }
        if snapshot.multiplayer.mode == .joining && !snapshot.multiplayer.isRemote {
            hidePageControls()
            pageEmpty(rect, "Joining project", "Waiting for the host…", "network")
            return
        }
        pages.surface = self
        let x = rect.minX + 24, right = rect.maxX - 24
        var y = rect.minY + 10
        if page == .overview {
            hidePageControls()
        } else {
            let tickets = page == .tickets
            let field = tickets ? pages.ticketsField : pages.boardField
            (tickets ? pages.boardField : pages.ticketsField).removeFromSuperview()
            let compact = rect.width < 470
            var edge = right
            if tickets ? canManagePages : canPost {
                let w: CGFloat = compact ? 32 : (tickets ? 110 : 135)
                edge -= w
                button(Rect(x:edge,y:y,width:w,height:32), .page(tickets ? .newTicket : .post(nil)),
                       compact ? "" : (tickets ? "New ticket" : "Post message"),
                       tickets ? "plus" : "square.and.pencil", fill:accent,tint:dark,weight:true)
                edge -= 8
            }
            if tickets {
                let w: CGFloat = compact ? 32 : 135
                edge -= w
                let s = pages.statuses
                let label = s == MetalOutline.defaultStatuses ? "Open tickets" :
                    s.count == TicketStatus.allCases.count ? "All statuses" :
                    s.count == 1 ? s.first!.title : "\(s.count) statuses"
                button(Rect(x:edge,y:y,width:w,height:32),.page(.filters),compact ? "" : label,
                       "line.3.horizontal.decrease",fill:backplate)
                edge -= 8
            }
            if field.superview == nil { addSubview(field) }
            field.frame = Rect(x:x,y:y,width:max(0,edge-x),height:32)
            field.isEnabled = !loading
            let focused = field.currentEditor() != nil
            canvas.box(field.frame, focused ? accent : line, 8)
            canvas.box(field.frame.insetBy(dx: 1, dy: 1), MetalColor.raised, 7)
            func searchIcon(_ name: String, _ bounds: Rect) {
                guard !bounds.isEmpty, field.bounds.contains(bounds) else { return }
                let box = field.convert(bounds, to: self)
                canvas.label(name, box.midX - 7, box.midY - 7, 14, 14,
                             loading ? MetalColor.disabled : muted, icon: true)
            }
            searchIcon("magnifyingglass", field.searchButtonBounds)
            if !field.stringValue.isEmpty { searchIcon("xmark.circle.fill", field.cancelButtonBounds) }
            y += 47
            if tickets {
                let n = pages.rows(snapshot.tickets).matching
                canvas.label(n == 1 ? "1 ticket" : "\(n) tickets",x,y,right-x,12,ink,bold:true)
                if remoteMode {
                    canvas.label("Host tickets",right-82,y,82,12,faint)
                } else {
                    if right-x > 285 { canvas.label("Tracked in .conductor/tasks",right-196,y,170,12,faint) }
                    button(Rect(x:right-28,y:y-5,width:28,height:24),.page(.folder),"","folder",tint:muted)
                }
                y += 22
            } else {
                badge("person.2",x,y,15)
                let w: CGFloat = compact ? 30 : 132
                let size = canvas.label("Everyone in this project can read direct messages.",x+23,y,right-x-w-25,12,muted,wrap:true)
                button(Rect(x:right-w,y:y-6,width:w,height:28),.page(.copy("\"$CONDUCTOR_CTL\" board --limit 200 | grep '#build'")),
                       compact ? "" : "Shell example","terminal",tint:muted)
                y += size.height + 12
            }
            canvas.box(Rect(x:rect.minX,y:y,width:rect.width,height:1),line)
            y += 1
        }
        let body = Rect(x:rect.minX,y:y,width:rect.width,height:max(0,rect.maxY-y))
        canvas.clip = old.intersection(body)
        let top = y - pageScroll
        let bottom: CGFloat
        switch page {
        case .tickets: bottom = drawTickets(body, top)
        case .board: bottom = drawBoard(body, top)
        case .overview: bottom = drawOverview(body, top)
        case .thread, .human: return
        }
        pageLimit = max(0,bottom-top-body.height)
        if pageScroll > pageLimit { pageScroll = pageLimit; refresh() }
        if pageLimit > 0 {
            let h = max(22,body.height * body.height / (body.height + pageLimit))
            canvas.box(Rect(x:body.maxX-6,y:y+(body.height-h)*pageScroll/pageLimit,width:4,height:h),faint,2)
        }
    }

    func pageEmpty(_ body: Rect, _ title: String, _ detail: String, _ icon: String,
                   action: Action? = nil, label: String = "") {
        let y = body.midY - 64
        badge(icon,body.midX-18,y,36)
        let w = max(0,body.width-40)
        let size = canvas.label(title,0,0,w,19,ink,bold:true,measure:true)
        canvas.label(title,body.midX-size.width/2,y+47,w,19,ink,bold:true)
        let description = canvas.label(detail,0,0,w,13,muted,wrap:true,measure:true)
        canvas.label(detail,body.midX-description.width/2,y+77,w,13,muted,wrap:true)
        if let action {
            let width = canvas.label(label,0,0,w,13,measure:true).width + 22
            button(Rect(x:body.midX-width/2,y:y+85+description.height,width:width,height:30),action,label,tint:accent)
        }
    }
}

import AppKit
import ConductorCore
import SwiftUI

struct TranscriptScrollView: NSViewRepresentable {
    let project: ProjectWindow
    let conversation: Conversation
    let revision: Int

    func makeNSView(context: Context) -> TranscriptScroller { TranscriptScroller(frame: .zero) }
    func updateNSView(_ view: TranscriptScroller, context: Context) {
        view.update(project: project, conversation: conversation)
    }
}

private final class TranscriptDocument: NSView {
    override var isFlipped: Bool { true }
}

private struct TranscriptCell: View {
    let project: ProjectWindow
    let conversation: Conversation
    let message: TranscriptItem?
    let width: CGFloat
    let measured: (CGFloat) -> Void

    var body: some View {
        Group {
            if let message {
                MessageRow(project: project, row: message)
                    .background {
                        if message.id == conversation.historyTarget {
                            RoundedRectangle(cornerRadius: 12).fill(Color.brandSurface).padding(-5)
                        }
                    }
            } else if !conversation.hasLater {
                footer
            }
        }
        .foregroundStyle(Color.ink)
        .tint(Color.brand)
        .frame(width: width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { measured($0) }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var footer: some View {
        let agent = project.agent
        return VStack(alignment: .leading, spacing: TranscriptLayout.spacing) {
            if let run = agent.run, !conversation.forUserOnly || run.isForUser, project.pending.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text(agent.status)
                    Text(run.startedAt, style: .timer).monospacedDigit()
                }.font(.system(size: 12)).foregroundStyle(Color.faintInk)
            }
            if agent.role == .worker && project.children.contains(where: { $0.role == .subagent }) {
                SubagentsRow(project: project)
            }
        }
    }
}

/// A flipped document keeps user scrolling native. Only the visible strip plus
/// overscan owns SwiftUI views, text storage, image previews and layout managers.
@MainActor
final class TranscriptScroller: NSScrollView {
    private let document = TranscriptDocument()
    private var project: ProjectWindow?
    private var conversation: Conversation?
    private var hosts = [String: NSHostingView<TranscriptCell>]()
    private var footer: NSHostingView<TranscriptCell>?
    private var measurements = [String: CGFloat]()
    private var footerMeasurement: CGFloat?
    private(set) var geometry = TranscriptLayout()
    private var structure = -1
    private var appliedSize: CGSize = .zero
    private var contentWidth: CGFloat = 0
    private var buffered: CGRect = .zero
    private var pending = false
    private var applying = false
    private var lastY: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        autohidesScrollers = true
        automaticallyAdjustsContentInsets = false
        documentView = document
        contentView.postsBoundsChangedNotifications = true
        contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                               name: NSView.boundsDidChangeNotification, object: contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(scheduleLayout),
                                               name: NSView.frameDidChangeNotification, object: contentView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

    func update(project: ProjectWindow, conversation: Conversation) {
        if self.conversation !== conversation {
            for host in hosts.values { host.removeFromSuperview() }
            footer?.removeFromSuperview()
            footer = nil
            hosts.removeAll()
            measurements.removeAll()
            footerMeasurement = nil
            geometry = TranscriptLayout()
            structure = -1
            appliedSize = .zero
            self.project = project
            self.conversation = conversation
        }
        scheduleLayout()
    }

    @objc private func scrolled() {
        guard !applying, let conversation else { return }
        let clip = contentView.bounds
        guard clip.size == appliedSize else { scheduleLayout(); return }
        guard abs(lastY - clip.minY) > 0.01 else { return }
        lastY = clip.minY
        let follows = !conversation.hasLater && document.frame.height - clip.maxY < 38
        conversation.track(geometry.position(at: clip.minY), following: follows)
        // Most wheel ticks only change the clip origin. The buffered strip
        // absorbs small movements without recreating rows or updating SwiftUI.
        if !buffered.contains(clip) { scheduleLayout() }
    }

    @objc private func scheduleLayout() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pending = false
            self.applyLayout()
        }
    }

    private func applyLayout() {
        guard let project, let conversation, project.conversation === conversation else { return }
        let clip = contentView.bounds
        guard clip.width > 0, clip.height > 0 else { return }
        applying = true
        defer { applying = false }

        let width = min(770, max(1, clip.width - 52))
        if contentWidth != width {
            contentWidth = width
            measurements.removeAll()
            footerMeasurement = nil
        }
        if structure != conversation.structureRevision {
            structure = conversation.structureRevision
            geometry.replace(with: conversation.rows, width: width)
        }
        geometry.measure(measurements, footer: conversation.hasLater ? 0 : footerMeasurement)
        measurements.removeAll(keepingCapacity: true)
        footerMeasurement = nil
        let end = max(0, geometry.height - clip.height)
        let origin: CGFloat
        if conversation.following {
            origin = end
        } else if let position = conversation.position {
            origin = geometry.origin(for: position) ?? clip.minY
        } else if let focus = conversation.target {
            // Keep the jump centered through asynchronous Markdown and image
            // measurement. The first user movement replaces this with an anchor.
            origin = geometry.centered(on: focus, height: clip.height) ?? clip.minY
        } else {
            origin = clip.minY
        }
        appliedSize = clip.size
        let size = CGSize(width: clip.width, height: max(clip.height, geometry.height))
        if document.frame.size != size { document.setFrameSize(size) }
        let y = min(end, max(0, origin))
        if abs(contentView.bounds.minY - y) > 0.5 {
            contentView.scroll(to: CGPoint(x: 0, y: y))
            reflectScrolledClipView(contentView)
        }
        let visible = contentView.bounds
        lastY = visible.minY
        let margin = min(720, max(220, visible.height * 0.65))
        buffered = visible.insetBy(dx: 0, dy: -margin * 0.5)
        let range = geometry.range(from: visible.minY - margin, to: visible.maxY + margin)
        let rows = conversation.rows
        let wanted = Set(rows[range].map(\.id))
        for id in hosts.keys where !wanted.contains(id) {
            hosts.removeValue(forKey: id)?.removeFromSuperview()
        }
        let x = floor((visible.width - width) / 2)
        for i in range {
            let item = rows[i]
            let frame = geometry.frame(at: i, width: width).offsetBy(dx: x, dy: 0)
            let host = cell(hosts[item.id], for: item, project: project, conversation: conversation, frame: frame)
            hosts[item.id] = host
        }
        let footerFrame = CGRect(x: x, y: geometry.footerOrigin, width: width, height: max(1, geometry.footerHeight))
        footer = cell(footer, for: nil, project: project, conversation: conversation, frame: footerFrame)
        if appliedSize != visible.size { scheduleLayout() }
        prefetch(visible, project: project, conversation: conversation)
    }

    private func cell(_ existing: NSHostingView<TranscriptCell>?, for item: TranscriptItem?, project: ProjectWindow,
                      conversation: Conversation, frame: CGRect) -> NSHostingView<TranscriptCell> {
        let host: NSHostingView<TranscriptCell>
        if let existing, existing.rootView.width == frame.width, existing.rootView.message == item {
            host = existing
        } else {
            let content = TranscriptCell(project: project, conversation: conversation, message: item,
                                         width: frame.width) { [weak self, weak conversation, id = item?.id] height in
                guard let self, self.conversation === conversation, self.contentWidth == frame.width else { return }
                if let id { self.measurements[id] = max(1, height) }
                else { self.footerMeasurement = height }
                self.scheduleLayout()
            }
            if let existing {
                existing.rootView = content
                host = existing
            } else {
                host = NSHostingView(rootView: content)
                host.sizingOptions = []
                host.frame = frame
                document.addSubview(host)
            }
        }
        if host.frame != frame { host.frame = frame }
        return host
    }

    private func prefetch(_ visible: CGRect, project: ProjectWindow, conversation: Conversation) {
        guard conversation.loaded, !conversation.isLoading else { return }
        let range = geometry.range(from: visible.minY, to: visible.maxY)
        let before = range.lowerBound, after = conversation.rows.count - range.upperBound
        let threshold = Conversation.pageSize / 4
        // On an unusually tall clip both edges may be visible at capacity.
        // Avoid alternately fetching and discarding the same two pages.
        if conversation.rows.count == Conversation.windowLimit && before <= threshold && after <= threshold { return }
        if conversation.hasEarlier && before <= threshold && (!conversation.hasLater || before <= after) {
            project.loadHistory(.earlier, in: conversation)
        } else if conversation.hasLater && after <= threshold {
            project.loadHistory(.later, in: conversation)
        }
    }
}

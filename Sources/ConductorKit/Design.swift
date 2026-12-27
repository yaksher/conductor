import AppKit
import SwiftUI
import ConductorCore

enum AppAppearance: String, CaseIterable {
    case system, light, dark

    static let preferenceKey = "appAppearance"

    var title: String { rawValue.capitalized }

    var nativeAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

extension Color {
    private static func adaptive(_ day: Int, _ night: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let code = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? night : day
            return NSColor(srgbRed: CGFloat(code >> 16) / 255, green: CGFloat((code >> 8) & 255) / 255,
                           blue: CGFloat(code & 255) / 255, alpha: 1)
        })
    }

    static let canvas = adaptive(0xffffff, 0x232325)
    static let panel = adaptive(0xf5f5f6, 0x1c1c1e)
    static let tintPanel = adaptive(0xf8f8fa, 0x2a2a2d)
    static let messageSurface = adaptive(0xeaf3ff, 0x26364a)
    static let ink = adaptive(0x202124, 0xeeeef0)
    static let mutedInk = adaptive(0x6b6d74, 0xbabac1)
    static let faintInk = adaptive(0x81838a, 0x9d9da5)
    static let stroke = adaptive(0xe4e4e7, 0x38383c)
    static let strongStroke = adaptive(0xd6d6dc, 0x47474d)
    static let selection = adaptive(0xe5e6e9, 0x343438)
    static let brand = adaptive(0x455de5, 0xacb5fa)
    static let brandSurface = adaptive(0xeef0ff, 0x33374c)
    static let success = adaptive(0x178657, 0x6ad3a1)
    static let warn = adaptive(0xb86a08, 0xeeb767)
    static let trouble = adaptive(0xc13a34, 0xff9489)
    static let raised = adaptive(0xffffff, 0x2b2b2e)
}

/// A family of three offset strokes, shared by the app icon and conductor rows.
struct ConductorMark: View {
    var size: CGFloat = 21
    var colored = false
    var body: some View {
        Canvas { context, dimension in
            let unit = dimension.width / 40
            for i in 0..<3 {
                let x = CGFloat(i) * 10.6 + 4.8
                var path = Path()
                let top: CGFloat = [16.0, 5.7, 9.8][i]
                let bottom: CGFloat = [30.2, 34.3, 24.0][i]
                let tint = colored ? [Color.brand, .brand, .ink][i] : .ink
                path.move(to: CGPoint(x: x * unit, y: bottom * unit))
                path.addLine(to: CGPoint(x: (x + (bottom - top) * 0.30) * unit, y: top * unit))
                context.stroke(path, with: .color(tint), style: StrokeStyle(lineWidth: 6.4 * unit, lineCap: .round))
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct Symbol: View {
    let name: String
    let size: CGFloat
    var weight: Font.Weight
    init(_ name: String, size: CGFloat = 14, weight: Font.Weight = .regular) {
        self.name = name
        self.size = size
        self.weight = weight
    }
    var body: some View {
        Image(systemName: name).font(.system(size: size, weight: weight))
            .frame(width: size + 3, height: size + 3)
            .accessibilityHidden(true)
    }
}

struct IconButton: View {
    var icon: String
    var help: String
    var action: () -> Void
    var size: CGFloat
    init(_ icon: String, _ help: String, size: CGFloat = 14, action: @escaping () -> Void) {
        self.icon = icon
        self.help = help
        self.size = size
        self.action = action
    }
    var body: some View {
        Button(action: action) { Symbol(icon, size: size).frame(width: 25, height: 25) }
            .buttonStyle(HoverStyle()).help(help).accessibilityLabel(help)
    }
}

struct HoverStyle: ButtonStyle {
    var selected = false
    var radius: CGFloat = 7

    func makeBody(configuration: Configuration) -> some View {
        StyledContent(config: configuration, selected: selected, radius: radius)
    }

    private struct StyledContent: View {
        var config: ButtonStyle.Configuration
        var selected: Bool
        var radius: CGFloat
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            config.label
                .contentShape(Rectangle())
                .background {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(selected ? Color.selection : Color.primary.opacity(!enabled ? 0 : config.isPressed ? 0.10 : hovering ? 0.055 : 0))
                }
                .opacity(enabled ? 1 : 0.45)
                .onHover { hovering = $0 }
        }
    }
}

struct FilledStyle: ButtonStyle {
    var prominent = true
    var danger = false
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(prominent ? Color.canvas : Color.ink)
            .padding(.horizontal, 14).frame(height: 32)
            .background(prominent ? (danger ? Color.trouble : .ink) : .panel, in: RoundedRectangle(cornerRadius: 9))
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.42)
            .contentShape(Rectangle())
    }
}

struct Line: View {
    var vertical = false
    @Environment(\.displayScale) private var scale
    var body: some View {
        Color.stroke.frame(width: vertical ? 1 / scale : nil, height: vertical ? nil : 1 / scale)
    }
}

struct GroupHeading: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.mutedInk)
    }
}

struct StateMark: View {
    let agent: Agent
    let approval: Bool
    var body: some View {
        Group {
            if approval {
                Symbol("exclamationmark.circle.fill", size: 12).foregroundStyle(Color.warn)
            } else if agent.run != nil {
                ProgressView().controlSize(.mini)
            } else if agent.failure != nil {
                Symbol("exclamationmark.triangle", size: 11).foregroundStyle(Color.trouble)
            } else if agent.paused {
                Symbol("pause.fill", size: 10).foregroundStyle(Color.mutedInk)
            } else if agent.automaticPause != nil {
                Symbol("pause.circle", size: 12).foregroundStyle(agent.hasUnread ? Color.brand : Color.mutedInk)
                    .help("\(agent.status). Resumes automatically when work arrives.")
            } else if agent.waitingForResults {
                Symbol("hourglass", size: 11).foregroundStyle(Color.mutedInk)
            } else if agent.retired {
                Symbol("checkmark.circle", size: 11).foregroundStyle(Color.success)
            } else if !agent.queue.isEmpty {
                Symbol("clock", size: 11).foregroundStyle(Color.warn)
            } else if agent.hasUnread {
                Circle().fill(Color.brand).frame(width: 7, height: 7)
            }
        }
        .accessibilityLabel(approval ? "Waiting for approval" : agent.status)
    }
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
    var color: Color {
        switch self {
        case .todo, .cancelled: .faintInk
        case .inProgress: .brand
        case .blocked: .trouble
        case .review: .warn
        case .done: .success
        }
    }
    var terminal: Bool { self == .done || self == .cancelled }
}

extension AgentRole {
    var symbol: String {
        switch self {
        case .conductor: "waveform"
        case .coordinator: "point.3.connected.trianglepath.dotted"
        case .worker: "bubble.left"
        case .subagent: "arrow.turn.down.right"
        }
    }
}

extension View {
    func discreetMenu() -> some View {
        self.menuStyle(.button).buttonStyle(HoverStyle()).menuIndicator(.hidden).fixedSize()
    }
}

extension String {
    var clean: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var readableEffort: String {
        switch self { case "xhigh": "Extra high"; default: capitalized }
    }
}

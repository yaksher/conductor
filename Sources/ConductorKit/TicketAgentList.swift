import ConductorCore
import SwiftUI

extension TicketAgents.Link {
    var activity: String {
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

    var tint: Color {
        if needsInput { return .warn }
        if agent.failure != nil && work != .queued { return .trouble }
        if work == .active && agent.run != nil && agent.run?.interrupting != true { return .success }
        return .mutedInk
    }
}

struct TicketAgentList: View {
    let project: ProjectWindow
    let ticket: Ticket
    let links: [TicketAgents.Link]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let id = ticket.assignee, !links.contains(where: { $0.id == id }) {
                Label("Unavailable · \(id)", systemImage: "person.crop.circle.badge.questionmark")
                    .font(.caption).foregroundStyle(Color.mutedInk).lineLimit(1).help(id)
            }
            ForEach(links) { link in
                Button { project.show(link.id) } label: {
                    HStack(alignment: .top, spacing: 6) {
                        Symbol(link.agent.role.symbol, size: 11).foregroundStyle(Color.mutedInk)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                Text(link.agent.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                Spacer(minLength: 0)
                                Text(link.activity).font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(link.tint).fixedSize()
                            }
                            Text(verbatim: link.detail).font(.caption).foregroundStyle(Color.mutedInk).lineLimit(1)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 5).padding(.vertical, 3)
                }
                .buttonStyle(HoverStyle())
                .help("Open \(link.agent.role.rawValue) · \(link.agent.path)\n\(link.activity) · \(link.detail)")
                .accessibilityLabel("Open \(link.agent.role.rawValue) \(link.agent.name), \(link.activity), \(link.detail)")
            }
        }
    }
}

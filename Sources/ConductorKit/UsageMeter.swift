import ConductorCore
import SwiftUI

extension AccountSummary.UsageWindow {
    var period: String {
        guard let duration else { return id.slot.capitalized }
        if duration.isMultiple(of: 1440) { return "\(duration / 1440)d" }
        if duration.isMultiple(of: 60) { return "\(duration / 60)h" }
        return "\(duration)m"
    }

    var title: String {
        let bucket = name ?? (id.bucket == "codex" ? "Codex" : id.bucket)
        return "\(bucket) · \(period)"
    }

    var tint: Color { remaining == 0 ? .trouble : remaining <= 10 ? .warn : .brand }

    func resetText(at now: Date) -> String {
        guard let resets else { return "Reset time unavailable" }
        if expired(at: now) { return "Reset time passed · awaiting update" }
        return "Resets \(resets.formatted(date: .abbreviated, time: .shortened))"
    }
}

struct UsageMeter: View {
    let project: ProjectWindow
    @State private var expanded = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { tick in
            let account = project.snapshot.account
            Button {
                if account == nil { project.sheet = .settings(.account) }
                else { expanded.toggle() }
            } label: {
                UsageGauge(account: account, now: tick.date)
            }
            .buttonStyle(HoverStyle(selected: expanded))
            .accessibilityHint("Show Codex limits and usage history")
            .popover(isPresented: $expanded, arrowEdge: .top) {
                if let account = project.snapshot.account {
                    UsagePanel(account: account, now: tick.date) {
                        project.run {
                            try await project.client.refreshUsage(force: true)
                            try await project.client.refreshDailyUsage()
                        }
                    } settings: {
                        expanded = false
                        project.sheet = .settings(.account)
                    }
                    .onChange(of: account.loadingLimits, initial: true) { _, loading in
                        if !loading { Task { try? await project.client.refreshDailyUsage() } }
                    }
                } else {
                    Text("Checking account…").padding()
                }
            }
            .onChange(of: tick.date, initial: true) { _, _ in
                if phase == .active { Task { try? await project.client.refreshUsage() } }
            }
        }
    }
}

struct UsageGauge: View {
    let account: AccountSummary?
    let now: Date
    var body: some View {
        let window = account?.limitingWindow(at: now)
        let pending = account?.loadingLimits == true
        let detail = window.map { "\($0.title) · \($0.remaining)% left\n\($0.resetText(at: now))" }
            ?? (pending ? "Checking Codex usage" : "Codex limits unavailable")
        HStack(spacing: 7) {
            if let window {
                ZStack {
                    Circle().stroke(Color.strongStroke, lineWidth: 2.5)
                    Circle().trim(from: 0, to: CGFloat(window.remaining) / 100)
                        .stroke(window.tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }.frame(width: 15, height: 15)
                Text("\(window.remaining)% left").monospacedDigit().foregroundStyle(Color.ink)
                Text(window.period).foregroundStyle(Color.mutedInk)
            } else {
                Symbol("gauge.with.dots.needle.50percent")
                Text(pending ? "Checking…" : "No limit data")
            }
            Spacer(minLength: 0)
            Symbol("chevron.up", size: 9)
        }.font(.system(size: 12, weight: .medium)).lineLimit(1).padding(.horizontal, 8).frame(height: 30)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Codex usage").accessibilityValue(detail).help(detail)
    }
}

struct UsageRow: View {
    let window: AccountSummary.UsageWindow
    let now: Date
    var body: some View {
        let expired = window.expired(at: now)
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(window.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(expired ? "—" : "\(window.remaining)% left")
                    .monospacedDigit().fontWeight(.semibold).foregroundStyle(expired ? Color.mutedInk : window.tint)
            }
            GeometryReader { proxy in
                Capsule().fill(Color.strongStroke.opacity(0.55))
                    .overlay(alignment: .leading) {
                        if !expired {
                            Capsule().fill(window.tint).frame(width: proxy.size.width * CGFloat(window.remaining) / 100)
                        }
                    }
            }.frame(height: 5)
            Text(window.resetText(at: now)).font(.caption).foregroundStyle(Color.mutedInk)
        }.accessibilityElement(children: .combine)
    }
}

struct UsagePanel: View {
    let account: AccountSummary
    let now: Date
    var refresh: () -> Void
    var settings: () -> Void
    @State private var selectedID: AccountSummary.UsageWindow.ID?
    @State private var showTokens: Bool?

    private var selected: AccountSummary.UsageWindow? {
        account.windows.first { $0.id == selectedID } ?? account.limitingWindow(at: now) ?? account.windows.first
    }

    private var daily: Bool {
        if account.windows.isEmpty { return true }
        if let showTokens { return showTokens }
        if case .loaded(let days) = account.tokens, !days.isEmpty { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Codex usage").font(.system(size: 16, weight: .semibold))
                Spacer()
                if account.loadingLimits || account.tokens == .loading {
                    ProgressView().controlSize(.small)
                } else {
                    IconButton("arrow.clockwise", "Refresh usage", action: refresh)
                }
            }.frame(height: 25)
            if account.windows.isEmpty {
                Text(account.loadingLimits ? "Checking limits…" : account.limitsFailed ?
                     "Couldn’t refresh limits. Try again." : "Codex hasn’t reported any limits for this account.")
                    .font(.callout).foregroundStyle(Color.mutedInk)
            } else if account.windows.count > 2 {
                OverflowScrollView { rows }.frame(height: 150)
            } else { rows }
            Line()
            Picker("Usage chart", selection: Binding(get: { daily }, set: { showTokens = $0 })) {
                Text("Limit used").tag(false).disabled(account.windows.isEmpty)
                Text("Daily tokens").tag(true)
            }.labelsHidden().pickerStyle(.segmented)
            if daily {
                switch account.tokens {
                case .idle, .loading: placeholder("Loading daily token counts…")
                case .unavailable: placeholder("Daily token counts are unavailable for this account.")
                case .loaded(let days) where days.isEmpty: placeholder("No daily token usage reported yet.")
                case .loaded(let days): UsageChart(days: days)
                }
            } else if let selected {
                if selected.samples.isEmpty { placeholder("Waiting for a current limit reading.") }
                else { UsageChart(window: selected).id(selected.id) }
            }
            Line()
            HStack {
                Button("Account settings…", action: settings).buttonStyle(.link).foregroundStyle(Color.brand)
                Spacer()
                if let updated = account.limitsUpdated {
                    Text("Limits at \(updated.formatted(date: .omitted, time: .shortened))")
                        .foregroundStyle(Color.mutedInk)
                }
            }.font(.callout)
        }.padding(18).frame(width: 360).foregroundStyle(Color.ink).background(Color.canvas)
    }

    private var rows: some View {
        VStack(spacing: 3) {
            ForEach(account.windows) { window in
                let active = !daily && selected?.id == window.id
                Button {
                    selectedID = window.id
                    showTokens = false
                } label: {
                    UsageRow(window: window, now: now).padding(8)
                }.buttonStyle(HoverStyle(selected: active))
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .help("Show \(window.title) history")
            }
        }
    }

    private func placeholder(_ label: String) -> some View {
        Text(label).multilineTextAlignment(.center).foregroundStyle(Color.mutedInk)
            .frame(maxWidth: .infinity).frame(height: 172)
    }
}

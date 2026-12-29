import Foundation

extension ProjectEngine {
    /// The sidebar and Conductor share these checks. Ignore repeated openings and
    /// combine notifications arriving during a read with the complete response.
    public func refreshUsage(force: Bool = false) async {
        await refreshUsage(force: force, now: Date())
    }

    func refreshUsage(force: Bool = false, now: Date) async {
        guard let provider, connection == .ready, let current = account, !current.loadingLimits else { return }
        if !force, let lastLimitRead {
            let reset = current.windows.contains { $0.expired(at: now) && !$0.expired(at: lastLimitRead) }
            guard reset || now.timeIntervalSince(lastLimitRead) >= 300 else { return }
        }
        let generation = accountGeneration
        lastLimitRead = now
        account?.loadingLimits = true
        if force { account?.tokensChecked = nil }
        publish()
        let report = try? await provider.limits()
        guard self.provider === provider, accountGeneration == generation else { return }
        if let report, report.accountID != current.accountID {
            account?.accountID = report.accountID
            account?.windows = []
            account?.tokens = .idle
            account?.tokensChecked = nil
        }
        var windows = report?.windows ?? []
        if let old = account?.windows {
            for i in windows.indices {
                windows[i].samples = old.first { $0.id == windows[i].id && $0.duration == windows[i].duration }?.samples ?? []
            }
        }
        Self.merge(pendingLimits, into: &windows)
        pendingLimits = []
        let observed = Date()
        let recorded = await UsageHistory.shared.record(windows, userID: current.userID, accountID: account?.accountID, at: observed)
        guard self.provider === provider, accountGeneration == generation else { return }
        account?.windows = recorded
        account?.loadingLimits = false
        account?.limitsFailed = report == nil && windows.isEmpty
        account?.limitsUpdated = windows.isEmpty ? nil : observed
        publish()
        let pending = pendingLimits
        pendingLimits = []
        await updateLimits(pending)
        deliverUsageReminders()
    }

    func updateLimits(_ changes: [AccountSummary.UsageWindow]) async {
        guard !changes.isEmpty, let current = account else { return }
        if current.loadingLimits {
            Self.merge(changes, into: &pendingLimits)
            return
        }
        let generation = accountGeneration
        let observed = Date()
        var merged = current.windows
        Self.merge(changes, into: &merged)
        // Never create a new sample for a window omitted by this sparse update.
        let incoming = merged.filter { window in changes.contains { $0.id == window.id } }
        let recorded = await UsageHistory.shared.record(incoming, userID: current.userID, accountID: current.accountID, at: observed)
        guard accountGeneration == generation, account != nil, account?.accountID == current.accountID else { return }
        for value in recorded {
            if let index = merged.firstIndex(where: { $0.id == value.id }) { merged[index] = value }
        }
        account?.windows = merged
        account?.limitsUpdated = observed
        account?.limitsFailed = false
        deliverUsageReminders()
        publish()
    }

    static func merge(_ updates: [AccountSummary.UsageWindow], into windows: inout [AccountSummary.UsageWindow]) {
        for var update in updates {
            if let index = windows.firstIndex(where: { $0.id == update.id }) {
                let old = windows[index]
                update.name = update.name ?? old.name
                update.duration = update.duration ?? old.duration
                if update.duration == old.duration {
                    update.resets = update.resets ?? old.resets
                    update.samples = old.samples
                }
                windows[index] = update
            } else {
                windows.append(update)
            }
        }
    }

    public func refreshDailyUsage() async {
        guard let provider, connection == .ready, let current = account,
              !current.loadingLimits, current.tokens != .loading else { return }
        if let checked = current.tokensChecked, Date().timeIntervalSince(checked) < 300 { return }
        let generation = accountGeneration
        account?.tokens = .loading
        publish()
        let days = try? await provider.dailyUsage()
        guard self.provider === provider, accountGeneration == generation, account?.accountID == current.accountID else { return }
        account?.tokens = days.map(AccountSummary.TokenHistory.loaded) ?? .unavailable
        account?.tokensChecked = Date()
        publish()
    }
}

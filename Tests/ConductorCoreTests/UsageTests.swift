import Foundation
import XCTest
@testable import ConductorCore

final class UsageTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let rate: JSONValue = [
        "limitId": "codex", "primary": ["usedPercent": 39, "resetsAt": 1800000030, "windowDurationMins": 300],
        "secondary": ["usedPercent": 64, "resetsAt": 1800000400, "windowDurationMins": 10080]
    ]

    func testBucketsSparseNotificationAndReset() throws {
        let report = CodexEventDecoder.limits(["accountId": "a", "rateLimits": rate,
            "rateLimitsByLimitId": ["codex": rate, "another": ["primary": ["usedPercent": 110]]]])
        XCTAssertEqual(report.accountID, "a")
        var account = AccountSummary()
        account.windows = report.windows
        XCTAssertEqual(account.windows.count, 3)
        XCTAssertEqual(account.limitingWindow(at: now)?.remaining, 36)
        var decoder = CodexEventDecoder()
        let event = decoder.notification("account/rateLimits/updated", [
            "rateLimits": ["limitId": "codex", "primary": ["usedPercent": 99, "resetsAt": nil]]])
        guard case .limits(let changes) = event else { return XCTFail("Missing rolling update") }
        ProjectEngine.merge(changes, into: &account.windows)
        let urgent = try XCTUnwrap(account.limitingWindow(at: now))
        XCTAssertEqual(urgent.remaining, 1)
        XCTAssertEqual(urgent.duration, 300)
        XCTAssertEqual(urgent.resets, now.addingTimeInterval(30))
        XCTAssertEqual(account.limitingWindow(at: now.addingTimeInterval(30))?.remaining, 36)
        XCTAssertEqual(account.windows.first { $0.id.bucket == "another" }?.remaining, 0)
        account.windows = CodexEventDecoder.windows(rate)
        XCTAssertNil(account.limitingWindow(at: now.addingTimeInterval(400)))
        XCTAssertTrue(CodexEventDecoder.windows(["primary": ["usedPercent": -1], "secondary": [:]]).isEmpty)
    }

    func testDailyCountsAreOptionalSortedAndNotInterpolated() throws {
        let days = try XCTUnwrap(CodexEventDecoder.dailyTokens(["dailyUsageBuckets": [
            ["startDate": "2026-12-04T00:00:00Z", "tokens": 5555555555],
            ["startDate": "2026-12-02", "tokens": 0],
            ["startDate": "2026-12-03", "tokens": -15],
            ["startDate": "not-a-date", "tokens": 4]
        ]]))
        XCTAssertEqual(days.map(\.count), [0, 5555555555])
        XCTAssertEqual(days[1].id.timeIntervalSince(days[0].id), 2 * 86400)
        XCTAssertNil(CodexEventDecoder.dailyTokens(["dailyUsageBuckets": nil]))
        XCTAssertEqual(CodexEventDecoder.dailyTokens(["dailyUsageBuckets": []]), [])
    }

    func testPrivateHistorySurvivesRestartAndSeparatesOwners() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UsageHistory(directory: directory)
        let windows = CodexEventDecoder.windows(["limitId": "secret-bucket", "primary": ["usedPercent": 24]])
        _ = await store.record(windows, userID: "private-user", accountID: "private-account", at: now)
        let file = directory.appending(path: "samples.json")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("private"))
        XCTAssertFalse(text.contains("secret"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        let reopened = UsageHistory(directory: directory)
        let later = now.addingTimeInterval(320)
        for (user, account, count) in [("private-user", "private-account", 2), ("someone", "private-account", 1),
                                      ("private-user", "other", 1), ("private-user", "", 1)] {
            let value = await reopened.record(windows, userID: user, accountID: account, at: later)
            XCTAssertEqual(value.first?.samples.count, count)
        }
        let muchLater = now.addingTimeInterval(32 * 86400)
        let trimmed = await reopened.record(windows, userID: "private-user", accountID: "private-account", at: muchLater)
        XCTAssertEqual(trimmed.first?.samples.count, 1)
    }

    func testBoundedSamplesAndResetBoundary() {
        var frequent: [UsageSample] = []
        for i in 0..<12 {
            let point = UsageSample(date: now.addingTimeInterval(Double(i * 15)), used: i, resets: nil)
            frequent = UsageHistory.appending(point, to: frequent)
        }
        XCTAssertEqual(frequent.map(\.used), [3, 7, 11])
        var series: [UsageSample] = []
        for i in 0..<550 {
            let sample = UsageSample(date: now.addingTimeInterval(Double(i * 300)), used: 47, resets: nil)
            series = UsageHistory.appending(sample, to: series)
            series = UsageHistory.appending(sample, to: series)
        }
        XCTAssertEqual(series.count, 512)
        let reset = now.addingTimeInterval(550 * 300)
        let before = UsageSample(date: reset, used: 100, resets: reset.addingTimeInterval(5))
        let after = UsageSample(date: reset.addingTimeInterval(6), used: 0, resets: reset.addingTimeInterval(18000))
        XCTAssertEqual(UsageHistory.appending(after, to: [before]), [before, after])
    }

    func testConcurrentReadsAndLateResponsesAfterSwitch() async throws {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        let engine = try ProjectEngine(location: fixture.location, provider: { provider })
        addTeardownBlock { await engine.shutdown(); withExtendedLifetime(fixture) {} }
        let windows = CodexEventDecoder.windows(["primary": ["usedPercent": 17]])
        await provider.setUsage(.init(accountID: "old", windows: windows))
        await engine.connect()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await provider.delayLimits(until: gate)
        let pending = Task { await engine.refreshUsage(force: true) }
        try await eventually { await provider.limitReads == 2 }
        await engine.refreshUsage(force: true)
        let reads = await provider.limitReads
        XCTAssertEqual(reads, 2)
        await provider.setUsage(.init(accountID: "new", windows: []))
        try await engine.refreshAccount()
        release.yield()
        await pending.value
        let account = await engine.snapshot().account
        XCTAssertEqual(account?.accountID, "new")
        XCTAssertEqual(account?.windows, [])
        XCTAssertEqual(account?.loadingLimits, false)
    }

    func testOnDemandReadsSparseHistoryAndSignOut() async throws {
        let fixture = try ProjectFixture()
        let provider = TestProvider()
        let engine = try ProjectEngine(location: fixture.location, provider: { provider })
        addTeardownBlock { await engine.shutdown(); withExtendedLifetime(fixture) {} }
        let windows = CodexEventDecoder.windows(["primary": ["usedPercent": 5], "secondary": ["usedPercent": 25]])
        await provider.setUsage(.init(accountID: "a", windows: windows), days: [.init(id: now, count: 123)])
        await engine.connect()
        let initial = await engine.snapshot().account
        XCTAssertEqual(initial?.tokens, .idle)
        await engine.refreshUsage()
        await engine.refreshDailyUsage()
        await engine.refreshDailyUsage()
        let reads = await (provider.limitReads, provider.tokenReads)
        XCTAssertEqual(reads.0, 1)
        XCTAssertEqual(reads.1, 1)
        await engine.handle(.limits(CodexEventDecoder.windows(["primary": ["usedPercent": 16]])), from: provider)
        let updated = await engine.snapshot().account
        XCTAssertEqual(updated?.windows.map(\.used), [16, 25])
        XCTAssertEqual(updated?.windows.last?.samples, initial?.windows.last?.samples)
        await provider.setUsage(.init(accountID: "b", windows: windows))
        await engine.refreshUsage(force: true)
        let switched = await engine.snapshot().account
        XCTAssertEqual(switched?.tokens, .idle)
        XCTAssertEqual(switched?.windows[0].samples.map(\.used), [5])
        await provider.set(signedIn: false)
        try await engine.refreshAccount()
        let final = await engine.snapshot()
        XCTAssertEqual(final.connection, .signedOut)
        XCTAssertNil(final.account)
    }
}

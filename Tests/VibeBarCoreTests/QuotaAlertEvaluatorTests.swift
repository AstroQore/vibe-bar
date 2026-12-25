import XCTest
@testable import VibeBarCore

final class QuotaAlertEvaluatorTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let maxAge: TimeInterval = 1_200

    private func bucket(
        _ id: String = "weekly",
        used: Double,
        resetIn: TimeInterval? = 3 * 86_400,
        window: Int? = 604_800,
        notStarted: Bool = false,
        rolling: Bool = false
    ) -> QuotaBucket {
        QuotaBucket(
            id: id, title: id == "five_hour" ? "5 Hours" : "Weekly", shortLabel: id,
            usedPercent: used, resetAt: resetIn.map { now.addingTimeInterval($0) },
            rawWindowSeconds: window, hasRollingReset: rolling, notStarted: notStarted
        )
    }

    private func snapshot(
        _ buckets: [QuotaBucket],
        account: String = "acct-1",
        tool: ToolType = .codex,
        credits: ResetCredits? = nil,
        balance: Double? = nil,
        age: TimeInterval = 60,
        retained: Bool = false
    ) -> QuotaAlertSnapshot {
        QuotaAlertSnapshot(
            accountId: account, tool: tool, buckets: buckets, resetCredits: credits,
            balanceUSD: balance, queriedAt: now.addingTimeInterval(-age), isRetainedAfterFailure: retained
        )
    }

    private var on: QuotaAlertSettings { QuotaAlertSettings(enabled: true) }

    /// Runs a silent first look, then the real evaluation.
    private func baselined(
        _ first: [QuotaAlertSnapshot],
        settings: QuotaAlertSettings? = nil
    ) -> QuotaAlertState {
        QuotaAlertEvaluator.evaluate(
            snapshots: first, settings: settings ?? on, state: .empty, now: now, maxReadingAge: maxAge
        ).state
    }

    private func run(
        _ snapshots: [QuotaAlertSnapshot],
        state: QuotaAlertState,
        settings: QuotaAlertSettings? = nil,
        at time: Date? = nil,
        hidesSpend: Bool = false
    ) -> QuotaAlertEvaluation {
        QuotaAlertEvaluator.evaluate(
            snapshots: snapshots, settings: settings ?? on, state: state, now: time ?? now,
            maxReadingAge: maxAge, hidesSpendFigures: hidesSpend
        )
    }

    func testRetiredChatDoesNotArmOrEmitAlerts() {
        let chat = snapshot([bucket("image_gen", used: 100)], tool: .chatgptChat)
        let result = run([chat], state: .empty)
        XCTAssertTrue(result.alerts.isEmpty)
        XCTAssertFalse(result.stateChanged)
    }

    func testFreshKimiReadingClearsOnlyItsMissingWeeklyMarks() {
        let old = snapshot([
            bucket("kimi.weekly", used: 96),
            bucket("kimi.monthly", used: 96)
        ], tool: .kimi)
        let other = snapshot([bucket("kimi.weekly", used: 96)], account: "acct-2", tool: .kimi)
        var state = baselined([old, other])
        let reminder = "unusedBeforeReset|acct-1|kimi.weekly"
        state.marks[reminder] = .init(at: now, cycle: now.addingTimeInterval(3 * 86_400))

        let monthly = [bucket("kimi.monthly", used: 96)]
        let retained = run([snapshot(monthly, tool: .kimi, retained: true), other], state: state)
        XCTAssertEqual(retained.state.marks, state.marks)

        let refreshed = run([snapshot(monthly, tool: .kimi), other], state: state)
        XCTAssertTrue(refreshed.alerts.isEmpty)
        let expected = state.marks.filter { !$0.key.contains("|acct-1|kimi.weekly") }
        XCTAssertEqual(refreshed.state.marks, expected)
    }

    // MARK: - Thresholds

    func testCrossingAThresholdAlertsOnceWithTheHighest() {
        let state = baselined([snapshot([bucket(used: 10)])])
        let first = run([snapshot([bucket(used: 96)])], state: state)
        XCTAssertEqual(first.alerts.map(\.kind), [.usageThreshold])
        XCTAssertEqual(first.alerts.first?.threshold, 95)
        XCTAssertTrue(first.stateChanged)

        let again = run([snapshot([bucket(used: 97)])], state: first.state)
        XCTAssertTrue(again.alerts.isEmpty)
        XCTAssertFalse(again.stateChanged, "an unchanged record must not be written")
    }

    func testEachThresholdAlertsInTurn() {
        let state = baselined([snapshot([bucket(used: 10)])])
        let at80 = run([snapshot([bucket(used: 81)])], state: state)
        XCTAssertEqual(at80.alerts.first?.threshold, 80)
        let at95 = run([snapshot([bucket(used: 95)])], state: at80.state)
        XCTAssertEqual(at95.alerts.first?.threshold, 95)
    }

    func testBelowThresholdNeverAlerts() {
        let state = baselined([snapshot([bucket(used: 10)])])
        XCTAssertTrue(run([snapshot([bucket(used: 79.9)])], state: state).alerts.isEmpty)
    }

    func testANewCycleRearms() {
        let state = baselined([snapshot([bucket(used: 10)])])
        let first = run([snapshot([bucket(used: 85)])], state: state)
        XCTAssertEqual(first.alerts.count, 1)
        // Next week: a new reset, already past 80 on the first read of it.
        let next = run([snapshot([bucket(used: 85, resetIn: 10 * 86_400)])], state: first.state)
        XCTAssertEqual(next.alerts.count, 1)
    }

    func testResetDriftWithinToleranceIsTheSameCycle() {
        let state = baselined([snapshot([bucket(used: 10)])])
        let first = run([snapshot([bucket(used: 85)])], state: state)
        let drifted = run([snapshot([bucket(used: 86, resetIn: 3 * 86_400 + 120)])], state: first.state)
        XCTAssertTrue(drifted.alerts.isEmpty)
    }

    func testUndatedRearmsOnlyAfterFallingBackUnder() {
        let state = baselined([snapshot([bucket(used: 10, resetIn: nil)])])
        let first = run([snapshot([bucket(used: 85, resetIn: nil)])], state: state)
        XCTAssertEqual(first.alerts.count, 1)
        let low = run([snapshot([bucket(used: 5, resetIn: nil)])], state: first.state)
        XCTAssertTrue(low.alerts.isEmpty)
        let again = run([snapshot([bucket(used: 82, resetIn: nil)])], state: low.state)
        XCTAssertEqual(again.alerts.count, 1)
        var later = snapshot([bucket(used: 85, resetIn: nil)])
        later.queriedAt = now.addingTimeInterval(604800)
        XCTAssertEqual(run([later], state: again.state, at: later.queriedAt).alerts.count, 0)
    }

    func testRetainedAndStaleReadingsNeitherAlertNorClear() {
        let state = baselined([snapshot([bucket(used: 10)])])
        let fired = run([snapshot([bucket(used: 85)])], state: state)

        let retainedHigh = run([snapshot([bucket(used: 99)], retained: true)], state: state)
        XCTAssertTrue(retainedHigh.alerts.isEmpty)
        XCTAssertFalse(retainedHigh.stateChanged)

        let staleHigh = run([snapshot([bucket(used: 99)], age: maxAge + 1)], state: state)
        XCTAssertTrue(staleHigh.alerts.isEmpty)
        XCTAssertFalse(staleHigh.stateChanged)

        // A retained low reading must not re-arm the threshold either.
        let retainedLow = run([snapshot([bucket(used: 1)], retained: true)], state: fired.state)
        XCTAssertEqual(retainedLow.state, fired.state)
        XCTAssertTrue(run([snapshot([bucket(used: 86)])], state: retainedLow.state).alerts.isEmpty)
    }

    func testFirstLookIsSilent() {
        let first = run([snapshot([bucket(used: 97)])], state: .empty)
        XCTAssertTrue(first.alerts.isEmpty, "enabling at 97% must not send a backlog")
        XCTAssertTrue(first.stateChanged)
        XCTAssertTrue(run([snapshot([bucket(used: 98)])], state: first.state).alerts.isEmpty)
    }

    func testAnAccountAddedLaterGetsItsOwnSilentLook() {
        let state = baselined([snapshot([bucket(used: 10)])])
        let added = run(
            [snapshot([bucket(used: 10)]), snapshot([bucket(used: 99)], account: "acct-2")],
            state: state
        )
        XCTAssertTrue(added.alerts.isEmpty)
    }

    func testRestartDoesNotRepeat() {
        let state = baselined([snapshot([bucket(used: 10)])])
        let fired = run([snapshot([bucket(used: 90)])], state: state)
        XCTAssertEqual(fired.alerts.count, 1)
        // Round trip through JSON, as the store would.
        let data = try! JSONEncoder().encode(fired.state)
        let reloaded = try! JSONDecoder().decode(QuotaAlertState.self, from: data)
        XCTAssertTrue(run([snapshot([bucket(used: 90)])], state: reloaded).alerts.isEmpty)
    }

    func testMutedProviderRecordsButNeverAnnounces() {
        var muted = on
        muted.setMuted(.codex, true)
        let state = baselined([snapshot([bucket(used: 10)])], settings: muted)
        let crossed = run([snapshot([bucket(used: 90)])], state: state, settings: muted)
        XCTAssertTrue(crossed.alerts.isEmpty)
        XCTAssertTrue(crossed.stateChanged)
        // Unmuting is quiet: the crossing was recorded.
        XCTAssertTrue(run([snapshot([bucket(used: 91)])], state: crossed.state).alerts.isEmpty)
    }

    func testNotStartedAndPassedWindowsNeverTrigger() {
        let state = baselined([snapshot([bucket(used: 10)])])
        let unstarted = run([snapshot([bucket(used: 100, resetIn: nil, notStarted: true)])], state: state)
        XCTAssertTrue(unstarted.alerts.isEmpty)
        let passed = run([snapshot([bucket(used: 100, resetIn: -60)])], state: state)
        XCTAssertTrue(passed.alerts.isEmpty)
    }

    func testDisablingForgetsAndReenablingLooksSilentlyAgain() {
        let state = baselined([snapshot([bucket(used: 10)])])
        let fired = run([snapshot([bucket(used: 90)])], state: state)
        let off = run([snapshot([bucket(used: 90)])], state: fired.state, settings: QuotaAlertSettings(enabled: false))
        XCTAssertEqual(off.state, .empty)
        XCTAssertTrue(off.stateChanged)
        let back = run([snapshot([bucket(used: 95)])], state: off.state)
        XCTAssertTrue(back.alerts.isEmpty)
        // Disabled with nothing recorded: nothing to write.
        XCTAssertFalse(run([], state: .empty, settings: QuotaAlertSettings(enabled: false)).stateChanged)
    }

    func testRollingResetIsNoCycle() {
        let state = baselined([snapshot([bucket(used: 10, rolling: true)])])
        let fired = run([snapshot([bucket(used: 90, rolling: true)])], state: state)
        XCTAssertEqual(fired.alerts.count, 1)
        let moved = run([snapshot([bucket(used: 90, resetIn: 5 * 86_400, rolling: true)])], state: fired.state)
        XCTAssertTrue(moved.alerts.isEmpty)
    }

    // MARK: - Unused before reset

    func testUnusedBeforeResetForLongWindowsOnly() {
        let quiet = [snapshot([bucket(used: 10, resetIn: 5 * 86_400),
                               bucket("five_hour", used: 0, resetIn: 3_600, window: 18_000)])]
        let state = baselined(quiet)
        let due = run([snapshot([bucket(used: 20, resetIn: 12 * 3_600),
                                 bucket("five_hour", used: 0, resetIn: 1_800, window: 18_000)])], state: state)
        XCTAssertEqual(due.alerts.map(\.kind), [.unusedBeforeReset])
        XCTAssertEqual(due.alerts.first?.bucketId, "weekly")
        // Said once for this reset.
        let again = run([snapshot([bucket(used: 21, resetIn: 12 * 3_600 + 60)])], state: due.state)
        XCTAssertTrue(again.alerts.isEmpty)
    }

    func testUnusedBeforeResetNeedsEnoughLeft() {
        let state = baselined([snapshot([bucket(used: 10, resetIn: 5 * 86_400)])])
        XCTAssertTrue(run([snapshot([bucket(used: 60, resetIn: 3_600)])], state: state).alerts.isEmpty)
        XCTAssertTrue(run([snapshot([bucket(used: 10, resetIn: 30 * 3_600)])], state: state).alerts.isEmpty)
    }

    func testUnusedBeforeResetSkipsDailyAndUnstartedWindows() {
        let daily = bucket("pro_daily", used: 0, resetIn: 3_600, window: 86_400)
        let state = baselined([snapshot([bucket(used: 10, resetIn: 5 * 86_400)])])
        XCTAssertTrue(run([snapshot([daily])], state: state).alerts.isEmpty)
        let unstarted = bucket(used: 0, resetIn: 3_600, notStarted: true)
        XCTAssertTrue(run([snapshot([unstarted])], state: state).alerts.isEmpty)
    }

    // MARK: - Credits and balances

    func testExpiringCreditsAlertOncePerExpiry() {
        let soon = now.addingTimeInterval(20 * 3_600)
        let later = now.addingTimeInterval(30 * 86_400)
        let quiet = ResetCredits(availableCount: 1, availableExpirations: [later])
        let state = baselined([snapshot([], credits: quiet)])
        let credits = ResetCredits(availableCount: 2, availableExpirations: [soon, later])
        let due = run([snapshot([], credits: credits)], state: state)
        XCTAssertEqual(due.alerts.map(\.kind), [.resetCreditsExpiring])
        XCTAssertEqual(due.alerts.first?.creditCount, 1)
        XCTAssertEqual(due.alerts.first?.resetAt, soon)
        XCTAssertTrue(run([snapshot([], credits: credits)], state: due.state).alerts.isEmpty)
        // Once lapsed, the mark is dropped.
        let after = run([snapshot([], credits: quiet, age: 0)], state: due.state, at: soon.addingTimeInterval(60))
        XCTAssertFalse(after.state.marks.keys.contains { $0.hasPrefix("resetCreditsExpiring|acct-1|\(Int(soon.timeIntervalSince1970))") })
    }

    func testLowBalanceIsOffByDefaultAndHidesFiguresInPrivacyMode() {
        let state = baselined([snapshot([], balance: 50)])
        XCTAssertTrue(run([snapshot([], balance: 1)], state: state).alerts.isEmpty)

        var settings = on
        settings.lowBalanceEnabled = true
        let armed = baselined([snapshot([], balance: 50)], settings: settings)
        let low = run([snapshot([], balance: 2)], state: armed, settings: settings, hidesSpend: true)
        XCTAssertEqual(low.alerts.map(\.kind), [.lowBalance])
        XCTAssertNil(low.alerts.first?.balanceUSD)
        XCTAssertNil(low.alerts.first?.balanceThresholdUSD)
        XCTAssertTrue(run([snapshot([], balance: 1)], state: low.state, settings: settings).alerts.isEmpty)
        let topped = run([snapshot([], balance: 40)], state: low.state, settings: settings)
        let again = run([snapshot([], balance: 3)], state: topped.state, settings: settings)
        XCTAssertEqual(again.alerts.first?.balanceUSD, 3)
    }

    func testSettingsNormalizeAndDecodeLossily() throws {
        let settings = QuotaAlertSettings(usageThresholds: [95, 0, 80, 80, 120, 50, 60, 70], mutedTools: ["b", " a ", ""])
        XCTAssertEqual(settings.usageThresholds, [50, 60, 70, 80])
        XCTAssertEqual(settings.mutedTools, ["a", "b"])
        let decoded = try JSONDecoder().decode(
            QuotaAlertSettings.self,
            from: Data(#"{"enabled": true, "usageThresholds": "oops", "resetCreditExpiryLeadHours": 9999}"#.utf8)
        )
        XCTAssertTrue(decoded.enabled)
        XCTAssertEqual(decoded.usageThresholds, QuotaAlertSettings.defaultUsageThresholds)
        XCTAssertEqual(decoded.resetCreditExpiryLeadHours, QuotaAlertSettings.leadHoursRange.upperBound)
        XCTAssertFalse(AppSettings.default.quotaAlerts.enabled)
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"displayMode":"used"}"#.utf8))
        XCTAssertEqual(legacy.quotaAlerts, .default)
    }

    // MARK: - Store

    func testStoreWritesOnlyOnChangeAndSurvivesRestart() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarQuotaAlerts-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("quota_alert_state.json")

        let store = QuotaAlertStateStore(url: url)
        let look = await store.evaluate(snapshots: [snapshot([bucket(used: 10)])], settings: on, now: now, maxReadingAge: maxAge)
        XCTAssertTrue(look.isEmpty)
        let afterLook = await store.writeCount
        XCTAssertEqual(afterLook, 1)

        let same = await store.evaluate(snapshots: [snapshot([bucket(used: 11)])], settings: on, now: now, maxReadingAge: maxAge)
        XCTAssertTrue(same.isEmpty)
        let afterSame = await store.writeCount
        XCTAssertEqual(afterSame, 1, "no change, no write")

        let fired = await store.evaluate(snapshots: [snapshot([bucket(used: 90)])], settings: on, now: now, maxReadingAge: maxAge)
        XCTAssertEqual(fired.count, 1)

        let restarted = QuotaAlertStateStore(url: url)
        let repeatAfterRestart = await restarted.evaluate(
            snapshots: [snapshot([bucket(used: 90)])], settings: on, now: now, maxReadingAge: maxAge
        )
        XCTAssertTrue(repeatAfterRestart.isEmpty)
        let restartWrites = await restarted.writeCount
        XCTAssertEqual(restartWrites, 0)
    }

    func testUnreadableStoreRunsSilentlyAndNeverOverwrites() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarQuotaAlerts-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("quota_alert_state.json")
        try Data("not json".utf8).write(to: url)

        let store = QuotaAlertStateStore(url: url)
        let alerts = await store.evaluate(snapshots: [snapshot([bucket(used: 99)])], settings: on, now: now, maxReadingAge: maxAge)
        XCTAssertTrue(alerts.isEmpty, "an unknown record means a silent first look")
        let writes = await store.writeCount
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "not json")
    }
}

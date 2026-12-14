import XCTest
@testable import VibeBarCore

/// Synthetic fixtures only, built from the endpoint's observed shape: no real
/// account id, token, email or path.
final class CodexUsageBreakdownTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarCodexBreakdown-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDirectory)
        CodexBreakdownStubURLProtocol.handler = nil
    }

    // 2026-11-30 15:00 UTC
    private let now = Date(timeIntervalSince1970: 1_796_050_800)

    static func fixture(days: [(String, [[String: Any]], [String: Any], [[String: Any]])], extraRoot: [String: Any] = [:]) -> Data {
        var root: [String: Any] = [
            "units": "percent",
            "group_by": "day",
            "data": days.map { day in
                [
                    "date": day.0,
                    "attribution": day.1,
                    "product_surface_usage_values": day.2,
                    "models": day.3,
                    "future_field": ["ignored": true]
                ] as [String: Any]
            }
        ]
        for (key, value) in extraRoot { root[key] = value }
        return try! JSONSerialization.data(withJSONObject: root)
    }

    static func attribution(_ source: String, _ surface: String, _ model: String, _ value: Double,
                            trigger: String = "user") -> [String: Any] {
        ["thread_source": source, "turn_trigger": trigger, "model": model, "surface": surface, "value": value]
    }

    private func sampleData() -> Data {
        Self.fixture(days: [
            ("2026-11-20", [Self.attribution("user", "cli", "gpt-5.5", 9)], ["cli": 9], []),
            ("2026-11-25", [
                Self.attribution("user", "desktop_app", "gpt-5.5", 6),
                Self.attribution("subagent", "desktop_app", "gpt-5.5", 2),
                Self.attribution("brand_new_source", "cli", "gpt-5.5-mini", 1, trigger: "brand_new_trigger")
            ], ["desktop_app": 8, "cli": 1, "unknown": 0], [
                ["model": "gpt-5.5", "speed": "standard", "credits": 30],
                ["model": "gpt-5.5", "speed": "fast", "credits": 10]
            ]),
            ("2026-11-30", [
                Self.attribution("codex_web_code_review", "github_code_review", "gpt-5.5", 3),
                Self.attribution("thread_title", "desktop_app", "gpt-5.5-mini", 1)
            ], ["github_code_review": 3, "desktop_app": 1, "teleporter": 2], [
                ["model": "gpt-5.5", "speed": "standard", "credits": 20]
            ])
        ])
    }

    // MARK: - Parser

    func testParserKeepsKnownFieldsAndToleratesUnknownOnes() throws {
        let payload = try CodexUsageBreakdownParser.parse(data: sampleData(), startDate: "2026-11-01", endDate: "2026-11-30")
        XCTAssertEqual(payload.units, "percent")
        XCTAssertEqual(payload.groupBy, "day")
        XCTAssertEqual(payload.days.map(\.date), ["2026-11-20", "2026-11-25", "2026-11-30"])
        let day = payload.days[1]
        XCTAssertEqual(day.attribution.count, 3)
        XCTAssertEqual(day.attribution[2].threadSource, "brand_new_source")
        XCTAssertEqual(day.attribution[2].turnTrigger, "brand_new_trigger")
        XCTAssertNil(day.surfaceValues["unknown"], "zero values are dropped")
        XCTAssertEqual(day.models.map(\.speed), ["standard", "fast"])
        XCTAssertEqual(payload.days[2].surfaceValues["teleporter"], 2)
    }

    func testParserSkipsMalformedRowsAndNeverAssumesUnits() throws {
        let body: [String: Any] = [
            "data": [
                ["date": "not-a-date", "attribution": []],
                ["date": "2026-11-29", "attribution": [
                    ["thread_source": "user", "value": "abc"],
                    ["thread_source": "user", "value": true],
                    ["value": 2],
                    "garbage"
                ], "models": [["model": "gpt-5.5", "credits": -1]]],
                ["date": "2026-11-29", "attribution": [["thread_source": "user", "value": 5]]]
            ]
        ]
        let payload = try CodexUsageBreakdownParser.parse(
            data: try JSONSerialization.data(withJSONObject: body), startDate: "a", endDate: "b")
        XCTAssertNil(payload.units)
        XCTAssertEqual(payload.days.count, 1, "an invalid date and a repeated date are skipped")
        XCTAssertEqual(payload.days[0].attribution.count, 1)
        XCTAssertEqual(payload.days[0].attribution[0].threadSource, "unknown")
        XCTAssertEqual(payload.days[0].attribution[0].surface, "unknown")
        XCTAssertTrue(payload.days[0].models.isEmpty)
    }

    func testParserRejectsABodyWithoutData() {
        XCTAssertThrowsError(try CodexUsageBreakdownParser.parse(data: Data("[]".utf8), startDate: "a", endDate: "b"))
        XCTAssertThrowsError(try CodexUsageBreakdownParser.parse(data: Data(#"{"units":"percent"}"#.utf8), startDate: "a", endDate: "b"))
        XCTAssertThrowsError(try CodexUsageBreakdownParser.parse(data: Data("nope".utf8), startDate: "a", endDate: "b"))
    }

    // MARK: - Grouping

    func testFeatureAndSurfaceGrouping() {
        XCTAssertEqual(CodexUsageGrouping.feature(threadSource: "user"), "Chats")
        XCTAssertEqual(CodexUsageGrouping.feature(threadSource: "subagent"), "Subagents")
        XCTAssertEqual(CodexUsageGrouping.feature(threadSource: "automation"), "Automations")
        XCTAssertEqual(CodexUsageGrouping.feature(threadSource: "computer_history"), "Computer history")
        XCTAssertEqual(CodexUsageGrouping.feature(threadSource: "codex_web_code_review"), "GitHub code review")
        XCTAssertEqual(CodexUsageGrouping.feature(threadSource: "unknown"), "Unknown")
        for system in ["memory_consolidation", "guardian_review", "ambient_suggestions", "ambient_suggestion_safety",
                       "thread_title", "thread_description", "aeon", "dreaming", "never_seen_before"] {
            XCTAssertEqual(CodexUsageGrouping.feature(threadSource: system), "Other", system)
        }
        XCTAssertEqual(CodexUsageGrouping.surface("vscode"), "IDE extensions")
        XCTAssertEqual(CodexUsageGrouping.surface("jetbrains"), "IDE extensions")
        XCTAssertEqual(CodexUsageGrouping.surface("work_desktop"), "ChatGPT Work")
        XCTAssertEqual(CodexUsageGrouping.surface("desktop_app"), "Desktop app")
        XCTAssertEqual(CodexUsageGrouping.surface("teleporter"), "Other")
        XCTAssertEqual(CodexUsageGrouping.model("gpt-5.5", speed: "fast"), "gpt-5.5 · fast")
        XCTAssertEqual(CodexUsageGrouping.model("gpt-5.5", speed: "standard"), "gpt-5.5")
    }

    // MARK: - Summary and window mapping

    private func weekly(used: Double, resetIn: TimeInterval, notStarted: Bool = false) -> QuotaBucket {
        QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "wk", usedPercent: used,
                    resetAt: now.addingTimeInterval(resetIn), rawWindowSeconds: 604_800, notStarted: notStarted)
    }

    func testCurrentWindowSumsTheDaysFromTheWindowsFirstCalendarDay() throws {
        let payload = try CodexUsageBreakdownParser.parse(data: sampleData(), startDate: "2026-11-01", endDate: "2026-11-30")
        // Resets in 2 days → began 5 days ago, 2026-11-25 15:00 UTC.
        let bucket = weekly(used: 40, resetIn: 2 * 86_400)
        let summary = CodexUsageBreakdownSummarizer.summarize(payload: payload, weekly: bucket, fetchedAt: now, isStale: false, now: now)
        let window = try XCTUnwrap(summary.currentWindow)
        XCTAssertEqual(window.firstDay, "2026-11-25")
        XCTAssertEqual(window.lastDay, "2026-11-30")
        XCTAssertEqual(window.dayCount, 6)
        XCTAssertEqual(window.total, 13, accuracy: 1e-9, "11-20 is before the window and left out")
        XCTAssertEqual(window.features.map(\.label), ["Chats", "GitHub code review", "Subagents", "Other"])
        XCTAssertEqual(window.features.first { $0.label == "Other" }?.members, ["brand_new_source", "thread_title"])
        // Surfaces come from the service's own per-day totals.
        XCTAssertEqual(window.surfaces.map(\.label), ["Desktop app", "GitHub code review", "Other", "CLI"])
        XCTAssertEqual(window.models.map(\.label), ["gpt-5.5", "gpt-5.5 · fast"])
        XCTAssertEqual(window.modelUnits, "credits")
        XCTAssertEqual(window.models[0].fraction, 50.0 / 60.0, accuracy: 1e-9)

        let shares = try XCTUnwrap(CodexUsageBreakdownSummarizer.shares(for: summary, bucket: bucket))
        XCTAssertEqual(shares.reduce(0) { $0 + $1.usedPercent }, 40, accuracy: 1e-9,
                       "shares split the bucket's own used percent; the service's units are never read as points")
        XCTAssertEqual(shares.first?.label, "Desktop app")
        XCTAssertEqual(shares.first?.usedPercent ?? 0, 40 * 9.0 / 15.0, accuracy: 1e-9)

        let last30 = try XCTUnwrap(summary.last30Days)
        XCTAssertEqual(last30.total, 22, accuracy: 1e-9)
        XCTAssertEqual(summary.displayPeriod?.kind, .currentWindow)
    }

    func testNoWindowWhenNotStartedOrExpiredFallsBackToLastSevenDays() throws {
        let payload = try CodexUsageBreakdownParser.parse(data: sampleData(), startDate: "2026-11-01", endDate: "2026-11-30")
        for bucket in [weekly(used: 0, resetIn: 604_800, notStarted: true), weekly(used: 30, resetIn: -60)] {
            let summary = CodexUsageBreakdownSummarizer.summarize(payload: payload, weekly: bucket, fetchedAt: now, isStale: false, now: now)
            XCTAssertNil(summary.currentWindow)
            XCTAssertNil(CodexUsageBreakdownSummarizer.shares(for: summary, bucket: bucket))
            XCTAssertEqual(summary.displayPeriod?.kind, .lastDays)
            XCTAssertEqual(summary.displayPeriod?.firstDay, "2026-11-24")
        }
        let none = CodexUsageBreakdownSummarizer.summarize(payload: payload, weekly: nil, fetchedAt: now, isStale: true, now: now)
        XCTAssertNil(none.currentWindow)
        XCTAssertTrue(none.isStale)
    }

    func testEmptyWindowGivesNoSharesNeverZeros() throws {
        let payload = CodexUsageBreakdownPayload(units: "percent", groupBy: "day", startDate: "a", endDate: "b", days: [])
        let bucket = weekly(used: 25, resetIn: 86_400)
        let summary = CodexUsageBreakdownSummarizer.summarize(payload: payload, weekly: bucket, fetchedAt: now, isStale: false, now: now)
        XCTAssertNil(CodexUsageBreakdownSummarizer.shares(for: summary, bucket: bucket))
        XCTAssertNil(summary.displayPeriod)
        XCTAssertEqual(CodexUsageBreakdownSummarizer.apply(summary, to: [bucket]), [bucket])
    }

    func testSurfaceAndModelFallbackIsChosenPerDay() throws {
        let data = Self.fixture(days: [
            ("2026-11-29", [Self.attribution("user", "cli", "gpt-5.5", 4)], ["desktop_app": 4],
             [["model": "gpt-5.5", "speed": "fast", "credits": 40]]),
            ("2026-11-30", [Self.attribution("subagent", "cli", "gpt-5.5-mini", 2)], [:], [])
        ])
        let payload = try CodexUsageBreakdownParser.parse(data: data, startDate: "2026-11-01", endDate: "2026-11-30")
        let summary = CodexUsageBreakdownSummarizer.summarize(payload: payload, weekly: weekly(used: 30, resetIn: 86_400),
                                                              fetchedAt: now, isStale: false, now: now)
        let window = try XCTUnwrap(summary.currentWindow)
        XCTAssertEqual(window.total, 6, accuracy: 1e-9)
        // The day without surface totals still counts, from its attribution.
        XCTAssertEqual(window.surfaces.map(\.label), ["Desktop app", "CLI"])
        XCTAssertEqual(window.surfaces.map(\.value), [4, 2])
        // Models never add credits to percent: one day lacks a model list,
        // so the whole period uses the attribution rows' model values.
        XCTAssertEqual(window.models.map(\.label), ["gpt-5.5", "gpt-5.5-mini"])
        XCTAssertEqual(window.models.map(\.value), [4, 2])
        XCTAssertEqual(window.modelUnits, "percent")
        XCTAssertEqual(window.models.reduce(0) { $0 + $1.fraction }, 1, accuracy: 1e-9)
    }

    func testModelsUseCreditsOnlyWhenEveryUsedDayListsThem() throws {
        let data = Self.fixture(days: [
            ("2026-11-29", [Self.attribution("user", "cli", "gpt-5.5", 4)], ["cli": 4],
             [["model": "gpt-5.5", "speed": "fast", "credits": 40]]),
            ("2026-11-30", [Self.attribution("user", "cli", "gpt-5.5-mini", 2)], ["cli": 2],
             [["model": "gpt-5.5-mini", "speed": "standard", "credits": 10]])
        ])
        let payload = try CodexUsageBreakdownParser.parse(data: data, startDate: "2026-11-01", endDate: "2026-11-30")
        let window = try XCTUnwrap(CodexUsageBreakdownSummarizer.summarize(
            payload: payload, weekly: weekly(used: 30, resetIn: 86_400), fetchedAt: now, isStale: false, now: now).currentWindow)
        XCTAssertEqual(window.modelUnits, "credits")
        XCTAssertEqual(window.models.map(\.label), ["gpt-5.5 · fast", "gpt-5.5-mini"])
        XCTAssertEqual(window.models.map(\.value), [40, 10])
    }

    func testDayRangeIsFormattedInUTCWhateverTheLocalZone() {
        let saved = NSTimeZone.default
        defer { NSTimeZone.default = saved }
        NSTimeZone.default = TimeZone(identifier: "UTC")!
        let reference = CodexUsageBreakdownSummarizer.displayRange(firstDay: "2026-11-24", lastDay: "2026-11-30")
        for zone in ["Pacific/Kiritimati", "Pacific/Auckland", "Pacific/Pago_Pago", "Asia/Shanghai"] {
            NSTimeZone.default = TimeZone(identifier: zone)!
            let range = CodexUsageBreakdownSummarizer.displayRange(firstDay: "2026-11-24", lastDay: "2026-11-30")
            XCTAssertEqual(range, reference, zone)
            XCTAssertTrue(range.contains("24") && range.contains("30"), range)
            XCTAssertFalse(range.contains("25") || range.contains("Dec") || range.contains("12月"), range)
        }
    }

    func testFoldingKeepsEveryShare() {
        let rows = (0..<9).map { QuotaUsageBreakdown.Row(label: "m\($0)", value: Double(9 - $0), fraction: Double(9 - $0) / 45, members: ["m\($0)"]) }
        let folded = QuotaUsageBreakdown.folded(rows, limit: 6)
        XCTAssertEqual(folded.count, 6)
        XCTAssertEqual(folded.last?.label, "Other")
        XCTAssertEqual(folded.reduce(0) { $0 + $1.fraction }, 1, accuracy: 1e-9)
        XCTAssertEqual(QuotaUsageBreakdown.folded(Array(rows.prefix(3)), limit: 6).count, 3)
    }

    func testUTCDaysAndRange() {
        XCTAssertEqual(CodexUsageBreakdownSummarizer.utcDay(now), "2026-11-30")
        XCTAssertEqual(CodexUsageBreakdownSummarizer.dayCount(from: "2026-11-24", to: "2026-11-30"), 7)
        let range = CodexUsageBreakdownFetcher.range(now: now)
        XCTAssertEqual(range.start, "2026-11-01")
        XCTAssertEqual(range.end, "2026-11-30")
    }

    // MARK: - Request

    func testRequestUsesTheQuotaReadsBearerHeaders() {
        let request = CodexUsageBreakdownFetcher.request(accessToken: "synthetic-token", accountId: "acct-example", now: now)
        XCTAssertEqual(request.url?.host, "chatgpt.com")
        XCTAssertEqual(request.url?.path, "/backend-api/wham/usage/daily-token-usage-breakdown")
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(query.first { $0.name == "start_date" }?.value, "2026-11-01")
        XCTAssertEqual(query.first { $0.name == "end_date" }?.value, "2026-11-30")
        XCTAssertEqual(query.first { $0.name == "group_by" }?.value, "day")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "acct-example")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
    }

    // MARK: - Store

    private func payload(_ tag: String) -> CodexUsageBreakdownPayload {
        CodexUsageBreakdownPayload(units: "percent", groupBy: "day", startDate: tag, endDate: tag, days: [
            .init(date: "2026-11-30", attribution: [.init(threadSource: "user", turnTrigger: "user", model: "gpt-5.5", surface: "cli", value: 1)],
                  surfaceValues: ["cli": 1], models: [])
        ])
    }

    func testStoreThrottlesKeepsTheLastGoodCopyAndMarksItStale() async throws {
        let url = tempDirectory.appendingPathComponent("codex_usage_breakdown.json")
        let store = CodexUsageBreakdownStore(fileURL: url)
        let calls = Counter()

        let first = await store.resolve(accountKey: "acct-a", now: now) { await calls.bump(); return self.payload("one") }
        XCTAssertEqual(first?.payload.startDate, "one")
        XCTAssertEqual(first?.isStale, false)

        // Inside the interval: no read.
        let second = await store.resolve(accountKey: "acct-a", now: now.addingTimeInterval(300)) {
            await calls.bump(); return self.payload("two")
        }
        XCTAssertEqual(second?.payload.startDate, "one")
        let afterSecond = await calls.value
        XCTAssertEqual(afterSecond, 1)

        // Past it, a failed read keeps the copy, marked stale.
        let failed = await store.resolve(accountKey: "acct-a", now: now.addingTimeInterval(1_500)) {
            await calls.bump(); throw QuotaError.network("down")
        }
        XCTAssertEqual(failed?.payload.startDate, "one")
        XCTAssertEqual(failed?.isStale, true)

        // A failure backs off rather than retrying on the next tick.
        _ = await store.resolve(accountKey: "acct-a", now: now.addingTimeInterval(1_560)) {
            await calls.bump(); return self.payload("three")
        }
        let afterBackoff = await calls.value
        XCTAssertEqual(afterBackoff, 2)

        // Never a copy and a failure: nothing, not zeros.
        let none = await store.resolve(accountKey: "acct-b", now: now) { throw QuotaError.needsLogin }
        XCTAssertNil(none)

        // The copy survives a relaunch, and the file holds no raw account id.
        let reopened = CodexUsageBreakdownStore(fileURL: url)
        let kept = await reopened.resolve(accountKey: "acct-a", now: now.addingTimeInterval(60)) {
            XCTFail("a fresh copy on disk must not be read again"); return self.payload("x")
        }
        XCTAssertEqual(kept?.payload.startDate, "one")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.contains("acct-a"))
    }

    func testSlowAnalyticsNeverHoldsTheQuotaReadAndTheLateAnswerLands() async throws {
        let store = CodexUsageBreakdownStore(fileURL: tempDirectory.appendingPathComponent("slow.json"),
                                             waitBudget: 0.2, fetchDeadline: 5)
        _ = await store.resolve(accountKey: "acct-a", now: now) { self.payload("old") }

        let started = Date()
        let answered = await store.resolve(accountKey: "acct-a", now: now.addingTimeInterval(1_500)) {
            try await Task.sleep(nanoseconds: 800_000_000)
            return self.payload("late")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.6, "the quota read waits at most the budget")
        XCTAssertEqual(answered?.payload.startDate, "old")

        await store.settle(accountKey: "acct-a")
        let next = await store.resolve(accountKey: "acct-a", now: now.addingTimeInterval(1_560)) {
            XCTFail("the late answer counts as this interval's read"); return self.payload("x")
        }
        XCTAssertEqual(next?.payload.startDate, "late")
        XCTAssertEqual(next?.isStale, false)
    }

    func testTimedOutAnalyticsLeavesTheCacheUntouchedAndBacksOff() async throws {
        let url = tempDirectory.appendingPathComponent("timeout.json")
        let store = CodexUsageBreakdownStore(fileURL: url, waitBudget: 0.1, fetchDeadline: 0.3)
        _ = await store.resolve(accountKey: "acct-a", now: now) { self.payload("old") }
        let before = try Data(contentsOf: url)

        let started = Date()
        let answered = await store.resolve(accountKey: "acct-a", now: now.addingTimeInterval(1_500)) {
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return self.payload("never")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        XCTAssertEqual(answered?.payload.startDate, "old")

        await store.settle(accountKey: "acct-a")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "the deadline cancels the read")
        XCTAssertEqual(try Data(contentsOf: url), before, "a timed-out read writes nothing")
        let after = await store.resolve(accountKey: "acct-a", now: now.addingTimeInterval(1_560)) {
            XCTFail("a timed-out read starts the failure back-off"); return self.payload("x")
        }
        XCTAssertEqual(after?.payload.startDate, "old")
        XCTAssertEqual(after?.isStale, true)
    }

    func testStoreReadsAgainWhenTheUTCDayTurns() {
        let kept = CodexUsageBreakdownStore.Entry(payload: payload("x"), fetchedAt: now)
        let nextDay = Date(timeIntervalSince1970: 1_796_083_260) // 2026-12-01 00:01 UTC, 9 h later
        XCTAssertFalse(CodexUsageBreakdownStore.shouldFetch(kept: kept, lastAttempt: now, lastFailed: false, now: now.addingTimeInterval(600)))
        XCTAssertTrue(CodexUsageBreakdownStore.shouldFetch(kept: kept, lastAttempt: nil, lastFailed: false, now: nextDay))
        let lateKept = CodexUsageBreakdownStore.Entry(payload: payload("x"), fetchedAt: nextDay.addingTimeInterval(-120))
        XCTAssertTrue(CodexUsageBreakdownStore.shouldFetch(kept: lateKept, lastAttempt: nil, lastFailed: false, now: nextDay),
                      "the kept copy is from yesterday (UTC)")
    }

    func testUTCDayTurnBypassesTheWaitOnceButNotTheFailureBackoff() {
        let lateYesterday = Date(timeIntervalSince1970: 1_796_082_900) // 2026-11-30 23:55 UTC
        let justAfterMidnight = lateYesterday.addingTimeInterval(7 * 60) // 2026-12-01 00:02 UTC
        let kept = CodexUsageBreakdownStore.Entry(payload: payload("x"), fetchedAt: lateYesterday)
        XCTAssertTrue(CodexUsageBreakdownStore.shouldFetch(kept: kept, lastAttempt: lateYesterday, lastFailed: false,
                                                           now: justAfterMidnight),
                      "the day turned since the last good read: read again inside the 20 minutes")
        XCTAssertFalse(CodexUsageBreakdownStore.shouldFetch(kept: kept, lastAttempt: justAfterMidnight.addingTimeInterval(-60),
                                                            lastFailed: true, now: justAfterMidnight),
                       "a failed attempt still backs off")
        let today = CodexUsageBreakdownStore.Entry(payload: payload("x"), fetchedAt: justAfterMidnight)
        XCTAssertFalse(CodexUsageBreakdownStore.shouldFetch(kept: today, lastAttempt: justAfterMidnight, lastFailed: false,
                                                            now: justAfterMidnight.addingTimeInterval(120)),
                       "once today's copy is in, the ordinary wait applies again")
    }

    func testACopyWhoseRangeEndsBeforeTodayIsStale() {
        let old = CodexUsageBreakdownPayload(units: "percent", groupBy: "day", startDate: "2026-10-31", endDate: "2026-11-29", days: [])
        let current = CodexUsageBreakdownPayload(units: "percent", groupBy: "day", startDate: "2026-11-01", endDate: "2026-11-30", days: [])
        XCTAssertTrue(CodexUsageBreakdownSummarizer.summarize(payload: old, weekly: nil, fetchedAt: now, isStale: false, now: now).isStale)
        XCTAssertFalse(CodexUsageBreakdownSummarizer.summarize(payload: current, weekly: nil, fetchedAt: now, isStale: false, now: now).isStale)
    }

    // MARK: - Quota cache and MCP

    func testAccountQuotaRoundTripsAndToleratesAnUnreadableBreakdown() throws {
        let parsed = try CodexUsageBreakdownParser.parse(data: sampleData(), startDate: "a", endDate: "b")
        let summary = CodexUsageBreakdownSummarizer.summarize(payload: parsed, weekly: weekly(used: 40, resetIn: 172_800),
                                                              fetchedAt: now, isStale: false, now: now)
        let quota = AccountQuota(accountId: "demo-codex", tool: .codex, buckets: [weekly(used: 40, resetIn: 172_800)],
                                 queriedAt: now, usageBreakdown: summary)
        let data = try JSONEncoder().encode(quota)
        XCTAssertEqual(try JSONDecoder().decode(AccountQuota.self, from: data).usageBreakdown, summary)

        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["usageBreakdown"] = ["garbage": 1]
        let damaged = try JSONDecoder().decode(AccountQuota.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(damaged.usageBreakdown)
        XCTAssertEqual(damaged.buckets.count, 1)
    }

    func testQuotaCacheKeepsTheBreakdownAndDropsOnlyAnUnreadableOne() throws {
        let parsed = try CodexUsageBreakdownParser.parse(data: sampleData(), startDate: "a", endDate: "b")
        let bucket = weekly(used: 40, resetIn: 172_800)
        let summary = CodexUsageBreakdownSummarizer.summarize(payload: parsed, weekly: bucket, fetchedAt: now, isStale: false, now: now)
        let quota = AccountQuota(accountId: "demo-codex", tool: .codex, buckets: [bucket], queriedAt: now, usageBreakdown: summary)
        let data = try JSONEncoder().encode(QuotaCacheStore.StoredQuota(quota))
        let restored = try JSONDecoder().decode(QuotaCacheStore.StoredQuota.self, from: data).quota(accountId: "demo-codex")
        XCTAssertEqual(restored.usageBreakdown, summary)

        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["usageBreakdown"] = [1, 2, 3]
        let damaged = try JSONDecoder().decode(QuotaCacheStore.StoredQuota.self,
                                               from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(damaged.usageBreakdown)
        XCTAssertEqual(damaged.buckets.count, 1)
    }

    func testMCPAccountCarriesTheBreakdownAndToolDescriptionNamesIt() throws {
        let parsed = try CodexUsageBreakdownParser.parse(data: sampleData(), startDate: "a", endDate: "b")
        let bucket = weekly(used: 40, resetIn: 172_800)
        let summary = CodexUsageBreakdownSummarizer.summarize(payload: parsed, weekly: bucket, fetchedAt: now, isStale: true, now: now)
        let quota = AccountQuota(accountId: "demo-codex", tool: .codex,
                                 buckets: CodexUsageBreakdownSummarizer.apply(summary, to: [bucket]),
                                 queriedAt: now, usageBreakdown: summary)
        let dto = MCPQuotaAccountDTO(quota: quota, lastUpdated: now, lastAttempted: now, inFlight: false, error: nil)
        let breakdown = try XCTUnwrap(dto.usageBreakdown)
        XCTAssertTrue(breakdown.isStale)
        XCTAssertEqual(breakdown.dayBoundary, "UTC")
        XCTAssertEqual(breakdown.currentWindow?.kind, "currentWindow")
        XCTAssertEqual(breakdown.currentWindow?.byFeature.first?.label, "Chats")
        XCTAssertEqual(breakdown.currentWindow?.byModel.last?.label, "gpt-5.5 · fast")
        XCTAssertEqual(dto.buckets.first?.shares?.isEmpty, false)

        let json = String(decoding: try JSONEncoder().encode(dto), as: UTF8.self)
        XCTAssertTrue(json.contains("\"usageBreakdown\""))
        XCTAssertTrue(MCPToolCatalog.quotaGet.description.contains("usageBreakdown"))
        XCTAssertEqual(MCPToolNaming.canonicalName(for: "quota_get"), "quota.get")
        XCTAssertEqual(MCPToolNaming.canonicalName(for: "quota.get"), "quota.get")
    }

    // MARK: - Adapter

    func testAdapterAttachesTheBreakdownWithTheSameBearerAndSurvivesItsFailure() async throws {
        let usage = Data("""
        {"plan_type":"plus","credits":{"balance":"400.25"},"rate_limit":{"secondary_window":{"used_percent":40,"limit_window_seconds":604800,"reset_at":\(Int(Date().timeIntervalSince1970) + 172_800)}}}
        """.utf8)
        let breakdown = Self.fixture(days: [
            (CodexUsageBreakdownSummarizer.utcDay(Date()), [Self.attribution("user", "cli", "gpt-5.5", 4)], ["cli": 3, "vscode": 1], [])
        ])
        let fail = LockedFlag()
        CodexBreakdownStubURLProtocol.handler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            let path = request.url?.path ?? ""
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if path.hasSuffix("/daily-token-usage-breakdown") {
                if fail.value {
                    return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
                }
                return (ok, breakdown)
            }
            if path == "/backend-api/wham/usage" { return (ok, usage) }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CodexBreakdownStubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let store = CodexUsageBreakdownStore(fileURL: tempDirectory.appendingPathComponent("breakdown.json"))
        let adapter = CodexQuotaAdapter(
            session: session,
            credentialResolver: { _, _ in
                CodexCredential(accessToken: "synthetic-token", refreshToken: nil, accountId: nil, idToken: nil,
                                email: nil, plan: nil, authMode: "chatgpt", lastRefresh: nil, lastRefreshDate: nil,
                                source: .oauthCLI)
            },
            usageBreakdownStore: store
        )
        let account = AccountIdentity(id: "oauth-codex", tool: .codex, source: .oauthCLI)
        let quota = try await adapter.fetch(for: account)
        XCTAssertEqual(quota.providerExtras?.subscriptionCredits, .codex(balance: 400.25))
        let weekly = try XCTUnwrap(quota.weeklyBucket)
        XCTAssertEqual(weekly.usedPercent, 40)
        XCTAssertEqual(weekly.shares?.map(\.label), ["CLI", "IDE extensions"])
        XCTAssertEqual(weekly.shares?.first?.usedPercent ?? 0, 30, accuracy: 1e-9)
        XCTAssertEqual(quota.usageBreakdown?.isStale, false)

        // A broken analytics endpoint never costs the quota.
        fail.value = true
        let failingAdapter = CodexQuotaAdapter(
            session: session,
            credentialResolver: { _, _ in
                CodexCredential(accessToken: "synthetic-token", refreshToken: nil, accountId: nil, idToken: nil,
                                email: nil, plan: nil, authMode: "chatgpt", lastRefresh: nil, lastRefreshDate: nil,
                                source: .oauthCLI)
            },
            usageBreakdownStore: CodexUsageBreakdownStore(fileURL: tempDirectory.appendingPathComponent("empty.json"))
        )
        let plain = try await failingAdapter.fetch(for: account)
        XCTAssertEqual(plain.weeklyBucket?.usedPercent, 40)
        XCTAssertNil(plain.weeklyBucket?.shares)
        XCTAssertNil(plain.usageBreakdown)
    }
}

extension CodexUsageBreakdownTests {
    func testAdapterReturnsTheQuotaWithoutWaitingForASlowBreakdown() async throws {
        let usage = Data("""
        {"rate_limit":{"secondary_window":{"used_percent":40,"limit_window_seconds":604800,"reset_at":\(Int(Date().timeIntervalSince1970) + 172_800)}}}
        """.utf8)
        let breakdown = Self.fixture(days: [
            (CodexUsageBreakdownSummarizer.utcDay(Date()), [Self.attribution("user", "cli", "gpt-5.5", 4)], ["cli": 4], [])
        ])
        CodexBreakdownStubURLProtocol.breakdownDelay = 1.2
        defer { CodexBreakdownStubURLProtocol.breakdownDelay = 0 }
        CodexBreakdownStubURLProtocol.handler = { request in
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (ok, (request.url?.path ?? "").hasSuffix("/daily-token-usage-breakdown") ? breakdown : usage)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CodexBreakdownStubURLProtocol.self]
        let store = CodexUsageBreakdownStore(fileURL: tempDirectory.appendingPathComponent("adapter-slow.json"),
                                             waitBudget: 0.2, fetchDeadline: 5)
        let adapter = CodexQuotaAdapter(
            session: URLSession(configuration: configuration),
            credentialResolver: { _, _ in
                CodexCredential(accessToken: "synthetic-token", refreshToken: nil, accountId: nil, idToken: nil,
                                email: nil, plan: nil, authMode: "chatgpt", lastRefresh: nil, lastRefreshDate: nil,
                                source: .oauthCLI)
            },
            usageBreakdownStore: store
        )
        let account = AccountIdentity(id: "oauth-codex", tool: .codex, source: .oauthCLI)

        let started = Date()
        let first = try await adapter.fetch(for: account)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "the quota does not wait for the slow analytics")
        XCTAssertEqual(first.weeklyBucket?.usedPercent, 40)
        XCTAssertNil(first.usageBreakdown, "no copy yet, and the read has not answered")

        await store.settle(accountKey: account.id)
        let second = try await adapter.fetch(for: account)
        XCTAssertEqual(second.weeklyBucket?.shares?.map(\.label), ["CLI"])
        XCTAssertEqual(second.usageBreakdown?.isStale, false)
    }
}

private actor Counter {
    var value = 0
    func bump() { value += 1 }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

private final class CodexBreakdownStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?
    /// Seconds before the analytics endpoint answers: a slow transport.
    nonisolated(unsafe) static var breakdownDelay: TimeInterval = 0
    private let stopped = LockedFlag()

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let delay = (request.url?.path ?? "").hasSuffix("/daily-token-usage-breakdown") ? Self.breakdownDelay : 0
        guard delay > 0 else { deliver(); return }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            guard !stopped.value else { return }
            deliver()
        }
    }

    private func deliver() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() { stopped.value = true }
}

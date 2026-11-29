import XCTest
@testable import VibeBarCore

final class QuotaWindowStartTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Codex

    private func codexPayload(primary: String, secondary: String? = nil, spark: String? = nil) -> Data {
        var rateLimit = "\"primary_window\": \(primary)"
        if let secondary { rateLimit += ", \"secondary_window\": \(secondary)" }
        var json = "{\"rate_limit\": {\(rateLimit)}"
        if let spark {
            json += ", \"additional_rate_limits\": [{\"limit_name\": \"GPT-5.3-Codex-Spark\", \"rate_limit\": {\"primary_window\": \(spark)}}]"
        }
        return Data((json + "}").utf8)
    }

    func testCodexWindowQuotedAWholeWindowAwayIsNotStarted() throws {
        let data = codexPayload(
            primary: #"{"used_percent": 0, "limit_window_seconds": 18000, "reset_after_seconds": 18000, "reset_at": 1800018000}"#,
            secondary: #"{"used_percent": 0, "limit_window_seconds": 604800, "reset_after_seconds": 604800}"#
        )
        let buckets = try CodexResponseParser.parse(data: data, now: now)
        XCTAssertEqual(buckets.map(\.id), ["five_hour", "weekly"])
        XCTAssertTrue(buckets.allSatisfy(\.notStarted))
        // The reported reset is kept as reported.
        XCTAssertEqual(buckets[0].resetAt, Date(timeIntervalSince1970: 1_800_018_000))
    }

    func testCodexRunningWindowsAreNot() throws {
        let data = codexPayload(
            primary: #"{"used_percent": 0, "limit_window_seconds": 18000, "reset_after_seconds": 9000}"#,
            secondary: #"{"used_percent": 3, "limit_window_seconds": 604800, "reset_after_seconds": 604800}"#
        )
        let buckets = try CodexResponseParser.parse(data: data, now: now)
        XCTAssertFalse(buckets[0].notStarted, "half the window left means it is running")
        XCTAssertFalse(buckets[1].notStarted, "any use means it is running")
    }

    func testCodexAbsoluteResetUsesTheClock() throws {
        let fresh = codexPayload(primary: #"{"used_percent": 0, "limit_window_seconds": 18000, "reset_at": 1800017950}"#)
        XCTAssertTrue(try CodexResponseParser.parse(data: fresh, now: now)[0].notStarted)
        let running = codexPayload(primary: #"{"used_percent": 0, "limit_window_seconds": 18000, "reset_at": 1800010000}"#)
        XCTAssertFalse(try CodexResponseParser.parse(data: running, now: now)[0].notStarted)
    }

    func testCodexModelScopedWindowsAreNeverJudged() throws {
        let data = codexPayload(
            primary: #"{"used_percent": 5, "limit_window_seconds": 18000, "reset_after_seconds": 100}"#,
            spark: #"{"used_percent": 0, "limit_window_seconds": 18000, "reset_after_seconds": 18000}"#
        )
        let buckets = try CodexResponseParser.parse(data: data, now: now)
        let spark = try XCTUnwrap(buckets.first { $0.id.contains("spark") })
        XCTAssertFalse(spark.notStarted)
    }

    // MARK: - Claude

    func testClaudeEntryWithoutResetAndUseIsNotStarted() throws {
        let data = Data(#"""
        {"five_hour": {"utilization": 0, "resets_at": null},
         "seven_day": {"utilization": 12, "resets_at": "2027-01-15T10:00:00Z"},
         "seven_day_opus": {"utilization": 0, "resets_at": null}}
        """#.utf8)
        let buckets = try ClaudeResponseParser.parse(data: data)
        XCTAssertEqual(buckets.first { $0.id == "five_hour" }?.notStarted, true)
        XCTAssertEqual(buckets.first { $0.id == "weekly" }?.notStarted, false)
        XCTAssertEqual(buckets.first { $0.id == "weekly_opus" }?.notStarted, false, "per-model limits are not judged")
    }

    func testClaudeRunningWindowAtZeroIsNotNotStarted() throws {
        let data = Data(#"{"five_hour": {"utilization": 0, "resets_at": "2027-01-15T10:00:00Z"}}"#.utf8)
        XCTAssertEqual(try ClaudeResponseParser.parse(data: data).first?.notStarted, false)
    }

    func testClaudeWindowLeftOutAfterItsResetIsCarriedAsNotStarted() {
        let previous = [
            QuotaBucket(id: "five_hour", title: "5 Hours", shortLabel: "5h", usedPercent: 40,
                        resetAt: now.addingTimeInterval(-60), rawWindowSeconds: 18_000),
            QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "All models", usedPercent: 30,
                        resetAt: now.addingTimeInterval(86_400), rawWindowSeconds: 604_800),
        ]
        let current = [previous[1]]
        let carried = QuotaWindowStart.carryingUnstartedWindows(current: current, previous: previous, now: now)
        XCTAssertEqual(carried.map(\.id), ["five_hour", "weekly"])
        XCTAssertTrue(carried[0].notStarted)
        XCTAssertEqual(carried[0].usedPercent, 0)
        XCTAssertNil(carried[0].resetAt)
        // Still running when last seen: its absence is not explained, so it is not invented.
        let running = [QuotaBucket(id: "five_hour", title: "5 Hours", shortLabel: "5h", usedPercent: 40,
                                   resetAt: now.addingTimeInterval(600), rawWindowSeconds: 18_000), previous[1]]
        XCTAssertEqual(QuotaWindowStart.carryingUnstartedWindows(current: current, previous: running, now: now).map(\.id),
                       ["weekly"])
        // Never seen (a plan without a 5-hour window): never made up.
        XCTAssertEqual(QuotaWindowStart.carryingUnstartedWindows(current: current, previous: [previous[1]], now: now).map(\.id),
                       ["weekly"])
        // An already carried window stays not started while it stays absent.
        XCTAssertEqual(QuotaWindowStart.carryingUnstartedWindows(current: current, previous: carried, now: now).first?.notStarted,
                       true)
    }

    // MARK: - Presentation, pace, forecast

    func testCaptionNeverCountsDownANotStartedWindow() {
        let unstarted = QuotaBucket(id: "five_hour", title: "5 Hours", shortLabel: "5h", usedPercent: 0,
                                    resetAt: now.addingTimeInterval(18_000), rawWindowSeconds: 18_000, notStarted: true)
        XCTAssertEqual(QuotaWindowStart.caption(for: unstarted, now: now), .notStarted)
        var running = unstarted
        running.notStarted = false
        if case .reset(let status) = QuotaWindowStart.caption(for: running, now: now) {
            XCTAssertFalse(status.isExpired)
        } else {
            XCTFail("a running window shows its countdown")
        }
        running.resetAt = nil
        XCTAssertEqual(QuotaWindowStart.caption(for: running, now: now), .none)
    }

    func testPaceAndForecastSkipNotStartedWindows() {
        let unstarted = QuotaBucket(id: "five_hour", title: "5 Hours", shortLabel: "5h", usedPercent: 0,
                                    resetAt: now.addingTimeInterval(18_000), rawWindowSeconds: 18_000, notStarted: true)
        XCTAssertNil(UsagePace.compute(bucket: unstarted, now: now))
        XCTAssertNil(QuotaPaceForecast.compute(bucket: unstarted, observations: [], cycles: [], now: now))
    }

    func testBucketRoundTripsTheFlagAndOmitsItWhenFalse() throws {
        let unstarted = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "w", usedPercent: 0, notStarted: true)
        let decoded = try JSONDecoder().decode(QuotaBucket.self, from: JSONEncoder().encode(unstarted))
        XCTAssertTrue(decoded.notStarted)
        let plain = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "w", usedPercent: 1)
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(plain), encoding: .utf8))
        XCTAssertFalse(json.contains("notStarted"))
    }

    // MARK: - MCP

    private func keys(_ value: some Encodable) throws -> Set<String> {
        let data = try JSONEncoder().encode(value)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return Set(object.keys)
    }

    func testMCPDefaultOutputIsUnchanged() throws {
        let running = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "w", usedPercent: 10,
                                  resetAt: now, rawWindowSeconds: 604_800)
        let keys = try keys(MCPQuotaBucketDTO(bucket: running, forecast: nil))
        XCTAssertFalse(keys.contains("notStarted"))
        XCTAssertFalse(keys.contains("capacityEstimate"))
    }

    func testMCPAddsNotStartedAndCapacityWhenPresent() throws {
        let unstarted = QuotaBucket(id: "five_hour", title: "5 Hours", shortLabel: "5h", usedPercent: 0,
                                    rawWindowSeconds: 18_000, notStarted: true)
        let dto = MCPQuotaBucketDTO(
            bucket: unstarted, forecast: nil,
            capacity: .unreliable(.notStarted, usedPercent: 0)
        )
        XCTAssertEqual(dto.notStarted, true)
        XCTAssertEqual(dto.capacityEstimate?.unreliableReason, "notStarted")
        XCTAssertEqual(dto.capacityEstimate?.basis, "localLedgerLowerBound")
        XCTAssertTrue(try keys(dto).isSuperset(of: ["notStarted", "capacityEstimate"]))
    }

    // MARK: - One countdown source

    func testCountdownResetAtHidesTheQuotedResetOfANotStartedWindow() {
        let reset = now.addingTimeInterval(18_000)
        let unstarted = QuotaBucket(id: "five_hour", title: "5 Hours", shortLabel: "5h", usedPercent: 0,
                                    resetAt: reset, rawWindowSeconds: 18_000, notStarted: true)
        XCTAssertNil(unstarted.countdownResetAt)
        XCTAssertEqual(unstarted.resetAt, reset, "the reported value is kept")
        var running = unstarted
        running.notStarted = false
        XCTAssertEqual(running.countdownResetAt, reset)
    }

    func testMenuBarResetFieldsDropOutForANotStartedWindow() {
        let unstarted = QuotaBucket(id: "five_hour", title: "5 Hours", shortLabel: "5h", usedPercent: 0,
                                    resetAt: now.addingTimeInterval(18_000), rawWindowSeconds: 18_000, notStarted: true)
        // As `MenuBarStripView` builds it.
        let snapshot = MenuBarQuotaSnapshot(
            fieldId: "codex.five_hour", tool: .codex, label: "5h", usedPercent: 0, displayPercent: 100,
            resetAt: unstarted.countdownResetAt, rawWindowSeconds: unstarted.rawWindowSeconds
        )
        for metric in [MenuBarQuotaMetric.resetsIn, .resetAt, .pace] {
            XCTAssertNil(MenuBarComposition.value(of: metric, in: snapshot, displayMode: .remaining,
                                                  resetFormat: .default, now: now), "\(metric)")
        }
    }
}

import XCTest
@testable import VibeBarCore

/// A refill inside the window (a reset credit, an early provider reset)
/// must move where the window estimate starts counting.
final class QuotaCapacityRefillTests: XCTestCase {
    private let windowStart = Date(timeIntervalSince1970: 1_700_000_000)
    private var now: Date { windowStart.addingTimeInterval(3 * 86_400) }
    private let hour: TimeInterval = 3_600

    private func point(_ offset: TimeInterval, _ used: Double, bucket: String = "weekly") -> FillTimelinePoint {
        let at = windowStart.addingTimeInterval(offset)
        return FillTimelinePoint(accountId: "a", tool: .codex, bucketId: bucket, slotStart: at,
                                 usedPercent: used, sampledAt: at)
    }

    /// Reads every two hours from the window start to `now`, rising.
    private var steadyReads: [FillTimelinePoint] {
        stride(from: 0.0, through: 72 * hour, by: 2 * hour).map { point($0, $0 / hour / 2) }
    }

    private func start(
        observations: [FillTimelinePoint] = [],
        cycles: [SubscriptionWindowSample] = []
    ) -> QuotaCapacityEstimator.CountingStart {
        QuotaCapacityEstimator.countingStart(
            accountId: "a", bucketId: "weekly", windowStart: windowStart, now: now,
            observations: observations, cycles: cycles
        )
    }

    private func recordedReset(_ before: Date, _ after: Date, used: Double = 0,
                               credit: Date? = nil) -> SubscriptionWindowSample {
        var cycle = SubscriptionWindowSample(accountId: "a", tool: .codex, bucketId: "weekly",
            windowEnd: after, peakUsedPercent: 85, lastUsedPercent: 85, firstSeenAt: windowStart,
            lastSeenAt: before, completedAt: after, resetKind: .earlyClockRestarted,
            resetDetails: QuotaResetDetails(previousResetAt: now, nextResetAt: now,
                previousUsedPercent: 85, nextUsedPercent: used, observedAfter: before, observedBefore: after),
            creditResetAt: credit)
        cycle.resetConfirmedAt = after.addingTimeInterval(60)
        return cycle
    }

    func testOrdinaryWindowCountsFromItsStart() {
        XCTAssertEqual(start(observations: steadyReads), .from(windowStart))
    }

    func testTheResetThatBeganTheWindowIsNotMidWindow() {
        let boundaryReads = [point(-10 * 60, 85)] + steadyReads
        let boundaryCycle = SubscriptionWindowSample(
            accountId: "a", tool: .codex, bucketId: "weekly", windowEnd: windowStart,
            peakUsedPercent: 85, lastUsedPercent: 85, firstSeenAt: windowStart.addingTimeInterval(-7 * 86_400),
            lastSeenAt: windowStart.addingTimeInterval(-600), completedAt: windowStart.addingTimeInterval(600),
            resetDetails: QuotaResetDetails(previousResetAt: windowStart, nextResetAt: now, previousUsedPercent: 85,
                                            nextUsedPercent: 0, observedAfter: windowStart.addingTimeInterval(-600),
                                            observedBefore: windowStart.addingTimeInterval(600))
        )
        XCTAssertEqual(start(observations: boundaryReads, cycles: [boundaryCycle]), .from(windowStart))
    }

    func testScheduledResetWithLastHighReadingAfterNominalStartUsesWholeWindow() {
        let oldReset = windowStart.addingTimeInterval(240)
        let newReset = windowStart.addingTimeInterval(604_800)
        var high = point(120, 85)
        high.resetAt = oldReset
        var low = point(420, 3)
        low.resetAt = newReset
        let details = QuotaResetDetails(previousResetAt: oldReset, nextResetAt: newReset,
            previousUsedPercent: 85, nextUsedPercent: 3,
            observedAfter: high.sampledAt, observedBefore: low.sampledAt)
        let cycle = SubscriptionWindowSample(accountId: "a", tool: .codex, bucketId: "weekly",
            windowEnd: oldReset, peakUsedPercent: 85, lastUsedPercent: 85, firstSeenAt: windowStart.addingTimeInterval(-hour),
            lastSeenAt: high.sampledAt, completedAt: low.sampledAt, resetDetails: details)
        let reads = [high, low] + steadyReads.dropFirst(4)
        XCTAssertEqual(start(observations: reads), .from(windowStart))
        XCTAssertEqual(start(observations: reads, cycles: [cycle]), .from(windowStart))
    }

    func testOnlyConfirmedDropMovesCountingStart() {
        var reads = (0...12).map { point(Double($0) * 2 * hour, Double($0) * 7) } // to 84%
        reads.append(point(24 * hour + 10 * 60, 0))
        reads += (1...12).map { point(24 * hour + 10 * 60 + Double($0) * 4 * hour, Double($0)) }
        XCTAssertEqual(start(observations: reads), .from(windowStart))
        let cycle = recordedReset(reads[12].sampledAt, reads[13].sampledAt)
        XCTAssertEqual(start(observations: reads, cycles: [cycle]), .from(reads[13].sampledAt))
    }

    func testObservedDropWithAnUnknownTimeWithholdsTheEstimate() {
        var reads = (0...12).map { point(Double($0) * 2 * hour, Double($0) * 7) }
        reads.append(point(24 * hour + 3 * hour, 2)) // three hours between the reads around the drop
        reads += (1...10).map { point(27 * hour + Double($0) * 4 * hour, 2 + Double($0)) }
        let cycle = recordedReset(reads[12].sampledAt, reads[13].sampledAt, used: 2)
        XCTAssertEqual(start(observations: reads, cycles: [cycle]), .refillTimeUnknown)
        let estimate = QuotaCapacityEstimator.estimate(
            tool: .codex,
            bucket: QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "w", usedPercent: 12,
                                resetAt: windowStart.addingTimeInterval(604_800), rawWindowSeconds: 604_800),
            usage: nil, privacyMode: false, countingStart: .refillTimeUnknown
        )
        XCTAssertEqual(estimate.unreliableReason, .refilledMidWindow)
        XCTAssertNil(estimate.tokens)
    }

    func testCreditReceiptIsAnExactRefillTime() {
        let spent = windowStart.addingTimeInterval(30 * hour)
        let cycle = recordedReset(spent.addingTimeInterval(-5 * hour), spent.addingTimeInterval(60), credit: spent)
        XCTAssertEqual(start(observations: steadyReads, cycles: [cycle]), .from(spent))
        // A credit affecting a different bucket cannot change this counting start.
        var elsewhere = cycle
        elsewhere.bucketId = "five_hour"
        XCTAssertEqual(start(observations: steadyReads, cycles: [elsewhere]), .from(windowStart))
        var inferred = cycle
        inferred.creditResetInferred = true
        XCTAssertEqual(start(observations: steadyReads, cycles: [inferred]), .refillTimeUnknown)
    }

    func testExactCreditShortlyAfterWindowStartStillCountsAsRefill() {
        let spent = windowStart.addingTimeInterval(180)
        let cycle = recordedReset(windowStart, spent, credit: spent)
        XCTAssertEqual(start(observations: steadyReads, cycles: [cycle]), .from(spent))
    }

    func testCycleClosedByACreditInsideTheWindow() {
        let credit = windowStart.addingTimeInterval(40 * hour)
        let cycle = SubscriptionWindowSample(
            accountId: "a", tool: .codex, bucketId: "weekly", windowEnd: credit,
            peakUsedPercent: 70, lastUsedPercent: 70, firstSeenAt: windowStart,
            lastSeenAt: credit.addingTimeInterval(-4 * hour), completedAt: credit.addingTimeInterval(hour),
            creditResetAt: credit
        )
        XCTAssertEqual(start(observations: steadyReads, cycles: [cycle]), .from(credit))
        var bracketed = cycle
        bracketed.creditResetAt = nil
        bracketed.resetKind = .earlyClockRestarted
        bracketed.resetConfirmedAt = credit.addingTimeInterval(660)
        bracketed.resetDetails = QuotaResetDetails(previousResetAt: now, nextResetAt: now, previousUsedPercent: 70,
                                                   nextUsedPercent: 0, observedAfter: credit,
                                                   observedBefore: credit.addingTimeInterval(10 * 60))
        XCTAssertEqual(start(observations: steadyReads, cycles: [bracketed]), .from(credit.addingTimeInterval(10 * 60)))
    }

    func testCorroboratedResetBeatsCoarseObservationAtSameTime() {
        let after = 24 * hour + 50 * 60
        var reads = Array(steadyReads.prefix(13))
        let resetRead = point(24 * hour + hour, 0)
        let cycle = recordedReset(windowStart.addingTimeInterval(after), resetRead.sampledAt)
        reads.append(resetRead)
        for index in 1...11 {
            reads.append(point(25 * hour + Double(index) * 4 * hour, Double(index)))
        }
        XCTAssertEqual(start(observations: reads, cycles: [cycle]), .from(resetRead.sampledAt))
    }

    func testNonzeroReadAfterDropUsesOnlyTheIncrease() {
        let resetRead = point(24 * hour + 600, 20)
        var reads = (0...12).map { point(Double($0) * 2 * hour, Double($0) * 7) }
        reads.append(resetRead)
        for index in 1...12 {
            let offset = 24 * hour + 600 + Double(index) * 3 * hour
            reads.append(point(offset, min(30, 20 + Double(index))))
        }
        let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "w", usedPercent: 30,
                                 resetAt: windowStart.addingTimeInterval(604_800), rawWindowSeconds: 604_800)
        let usage = QuotaWindowLedgerUsage(requests: 10, unpricedRequests: 0, tokens: 100_000,
                                           costMicros: 10_000_000, earliestUsageAt: windowStart,
                                           detailFloorDay: nil, windowStartDay: "2023-11-15")
        let result = QuotaCapacityEstimator.estimate(tool: .codex, bucket: bucket, usage: usage,
                                                     privacyMode: false, countingStart: start(observations: reads,
                                                        cycles: [recordedReset(reads[12].sampledAt, resetRead.sampledAt, used: 20)]))
        XCTAssertEqual(result.tokens, 1_000_000)
        XCTAssertEqual(result.costUSD ?? 0, 100.0, accuracy: 1e-9)
    }

    func testAnotherAccountReadingCannotMoveCountingStart() {
        let time = windowStart.addingTimeInterval(71 * hour)
        let other = FillTimelinePoint(accountId: "b", tool: .codex, bucketId: "weekly",
                                      slotStart: time, usedPercent: 1, sampledAt: time)
        XCTAssertEqual(start(observations: steadyReads + [other]), .from(windowStart))
    }

    func testEarlyNonzeroDropUsesItsOwnBaseline() {
        let reads = [point(120, 60), point(540, 20), point(1200, 30)]
        let result = QuotaCapacityEstimator.countingStart(
            accountId: "a", bucketId: "weekly", windowStart: windowStart,
            now: windowStart.addingTimeInterval(1200), observations: reads,
            cycles: [recordedReset(reads[0].sampledAt, reads[1].sampledAt, used: 20)]
        )
        XCTAssertEqual(result, .from(windowStart.addingTimeInterval(540), baselineUsedPercent: 20))
    }

    func testExactReceiptInsideHourlyDropWins() {
        let spent = windowStart.addingTimeInterval(6000)
        let reads = [point(3600, 60), point(7800, 5), point(9000, 15)]
        let result = QuotaCapacityEstimator.countingStart(
            accountId: "a", bucketId: "weekly", windowStart: windowStart,
            now: windowStart.addingTimeInterval(9000), observations: reads,
            cycles: [recordedReset(reads[0].sampledAt, reads[1].sampledAt, credit: spent)]
        )
        XCTAssertEqual(result, .from(spent))
    }

    func testNarrowInferredRefillInsideHourlyDropKeepsObservedBaseline() {
        let before = windowStart.addingTimeInterval(4800)
        let after = windowStart.addingTimeInterval(5100)
        let end = windowStart.addingTimeInterval(9000)
        let cycle = recordedReset(before, after, used: 3)
        let result = QuotaCapacityEstimator.countingStart(
            accountId: "a", bucketId: "weekly", windowStart: windowStart, now: end,
            observations: [point(3600, 60), point(7800, 5), point(9000, 15)], cycles: [cycle]
        )
        XCTAssertEqual(result, .from(after, baselineUsedPercent: 3))
    }

    func testSecondsIncludeStartButExcludeAmbiguousCutoff() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("CapacitySeconds")
        defer { try? FileManager.default.removeItem(at: root) }
        let timestamps = [100.8, 105.8]
        let events = timestamps.map { time in
            UsageLedgerFixtures.priced(UsageLedgerFixtures.event(
                date: windowStart.addingTimeInterval(time), input: Int(time), output: 0, harness: .codex
            ))
        }
        try await ledger.ingest(UsageLedgerFixtures.batch(events: events))
        let usage = try await ledger.quotaWindowUsage(tool: .codex, harnesses: [.codex], modelSubstrings: nil,
            from: windowStart.addingTimeInterval(100.2), to: windowStart.addingTimeInterval(105.2))
        XCTAssertEqual(usage.tokens, 100)
    }

    func testHistoricalOverlapWithholdsCapacityAndProductUsage() {
        let at = windowStart.addingTimeInterval(60)
        let reset = windowStart.addingTimeInterval(604_800)
        let other = FillTimelinePoint(accountId: "b", tool: .codex, bucketId: "weekly",
            slotStart: at, usedPercent: 12, sampledAt: at, resetAt: reset, rawWindowSeconds: 604_800)
        let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "w", usedPercent: 20,
                                resetAt: reset, rawWindowSeconds: 604_800)
        let shared = QuotaCapacityEstimator.hasOverlappingAccount(accountId: "a", tool: .codex,
            windowStart: windowStart, windowEnd: reset, accounts: [], observations: [other])
        let estimate = QuotaCapacityEstimator.estimate(tool: .codex, bucket: bucket, usage: nil,
            privacyMode: false, sharedWithOtherAccount: shared)
        XCTAssertEqual(estimate.unreliableReason, .multipleAccounts)
        XCTAssertNil(QuotaProductLocalUsage.countingFrom(bucket: bucket, privacyMode: false,
            sharedWithOtherAccount: shared, countingStart: .from(windowStart)))
    }

    func testHistoricalOtherAccountAndReadingConsistency() {
        let at = windowStart.addingTimeInterval(60)
        let other = FillTimelinePoint(accountId: "b", tool: .codex, bucketId: "weekly",
                                      slotStart: at, usedPercent: 1, sampledAt: at)
        XCTAssertTrue(QuotaCapacityEstimator.hasOtherAccountReading(accountId: "a", tool: .codex,
            from: windowStart, to: now, observations: [other]))
        XCTAssertFalse(QuotaCapacityEstimator.hasOverlappingAccount(accountId: "a", tool: .codex,
            windowStart: windowStart, windowEnd: now, accounts: [], observations: [other]))

        var bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "w", usedPercent: 20,
                                resetAt: windowStart.addingTimeInterval(604_800), rawWindowSeconds: 604_800)
        let usage = QuotaWindowLedgerUsage(requests: 1, unpricedRequests: 0, tokens: 100,
            costMicros: 100, earliestUsageAt: windowStart, detailFloorDay: nil, windowStartDay: "2023-11-15")
        var estimate = QuotaCapacityEstimator.estimate(tool: .codex, bucket: bucket, usage: usage, privacyMode: false)
        estimate.readingAt = at
        XCTAssertTrue(estimate.matchesReading(bucket, at: at))
        bucket.usedPercent += 1
        XCTAssertTrue(estimate.matchesWindow(bucket))
        XCTAssertFalse(estimate.matchesReading(bucket, at: at))
        XCTAssertFalse(estimate.matchesReading(bucket, at: at.addingTimeInterval(1)))
    }

    func testALongSilenceCannotRuleARefillOut() {
        let sparse = [point(0, 0), point(20 * hour, 30), point(70 * hour, 40)]
        XCTAssertEqual(start(observations: sparse), .refillTimeUnknown)
        XCTAssertEqual(start(observations: []), .refillTimeUnknown, "no reads over three days")
    }

    /// The review's example: 900k tokens before an early refill, 100k after,
    /// 10% used now — one million, not ten.
    func testOnlyUsageAfterTheRefillIsCounted() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("Refill")
        defer { try? FileManager.default.removeItem(at: directory) }
        let refill = windowStart.addingTimeInterval(24 * hour)
        let before = UsageLedgerFixtures.event(date: windowStart.addingTimeInterval(hour), model: "gpt-5",
                                               input: 800_000, output: 100_000, messageId: "m1", harness: .codex)
        let after = UsageLedgerFixtures.event(date: refill.addingTimeInterval(hour), model: "gpt-5",
                                              input: 90_000, output: 10_000, messageId: "m2", harness: .codex)
        let ancient = UsageLedgerFixtures.event(date: windowStart.addingTimeInterval(-86_400), model: "gpt-5",
                                                input: 1, output: 1, messageId: "m0", harness: .codex)
        try await ledger.ingest(UsageLedgerFixtures.batch(
            tool: .codex, events: [ancient, before, after].map { UsageLedgerFixtures.priced($0) }
        ))
        let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "w", usedPercent: 10,
                                 resetAt: windowStart.addingTimeInterval(604_800), rawWindowSeconds: 604_800)
        let counting = QuotaCapacityEstimator.CountingStart.from(refill)
        let usage = try await ledger.quotaWindowUsage(tool: .codex, harnesses: [.codex, .chatgptWork],
                                                      modelSubstrings: nil, from: refill, to: bucket.resetAt!)
        let estimate = QuotaCapacityEstimator.estimate(tool: .codex, bucket: bucket, usage: usage,
                                                       privacyMode: false, countingStart: counting)
        XCTAssertTrue(estimate.isReliable)
        XCTAssertEqual(estimate.tokens, 1_000_000)
        XCTAssertEqual(estimate.windowStart, windowStart)
    }
    /// The review's example: a retained 10% reading, then as much again in
    /// requests the ledger ingested after it. The estimate must not double.
    func testUsageIsCutOffAtTheQuotaReading() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("Cutoff")
        defer { try? FileManager.default.removeItem(at: directory) }
        let reading = windowStart.addingTimeInterval(24 * hour)
        let counted = UsageLedgerFixtures.event(date: reading.addingTimeInterval(-hour), model: "gpt-5",
                                                input: 90_000, output: 10_000, messageId: "m1", harness: .codex)
        let later = UsageLedgerFixtures.event(date: reading.addingTimeInterval(hour), model: "gpt-5",
                                              input: 90_000, output: 10_000, messageId: "m2", harness: .codex)
        // Local history from before the window, so the ledger covers it.
        let ancient = UsageLedgerFixtures.event(date: windowStart.addingTimeInterval(-86_400), model: "gpt-5",
                                                input: 1, output: 1, messageId: "m0", harness: .codex)
        try await ledger.ingest(UsageLedgerFixtures.batch(
            tool: .codex, events: [ancient, counted, later].map { UsageLedgerFixtures.priced($0) }
        ))
        let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "w", usedPercent: 10,
                                 resetAt: windowStart.addingTimeInterval(604_800), rawWindowSeconds: 604_800)
        let end = QuotaCapacityEstimator.usageQueryEnd(bucket: bucket, readingAt: reading, countingFrom: windowStart)
        XCTAssertEqual(end, reading)
        let usage = try await ledger.quotaWindowUsage(tool: .codex, harnesses: [.codex, .chatgptWork],
                                                      modelSubstrings: nil, from: windowStart, to: end)
        let estimate = QuotaCapacityEstimator.estimate(tool: .codex, bucket: bucket, usage: usage,
                                                       privacyMode: false, countingStart: .from(windowStart))
        XCTAssertEqual(estimate.tokens, 1_000_000, "Only the usage the 10% reading saw")

        // A reading past the reset still stops at the reset, and never
        // before the counting start.
        XCTAssertEqual(QuotaCapacityEstimator.usageQueryEnd(bucket: bucket, readingAt: .distantFuture,
                                                            countingFrom: windowStart), bucket.resetAt)
        XCTAssertEqual(QuotaCapacityEstimator.usageQueryEnd(bucket: bucket, readingAt: windowStart.addingTimeInterval(-hour),
                                                            countingFrom: windowStart), windowStart)
    }
}

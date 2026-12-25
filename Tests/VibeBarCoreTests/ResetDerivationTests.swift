import XCTest
@testable import VibeBarCore

final class ResetDerivationTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private let week = 604_800
    private let a = 300_000
    private let b = 605_100
    private func at(_ t: Int) -> Date { base.addingTimeInterval(Double(t)) }

    private typealias Observation = (Int, Double, Int?)
    private func row(_ o: Observation, window: Int, tool: ToolType) -> ResetReading {
        ResetReading(id: UUID(), account: "synthetic", tool: tool, bucket: "weekly",
                     at: at(o.0), queried: at(o.0), used: o.1, deadline: o.2.map(at),
                     seconds: window, notStarted: false, rolling: false)
    }

    private func quota(_ r: ResetReading, credits: [ResetCreditEvent]) -> AccountQuota {
        let bucket = QuotaBucket(id: r.bucket, title: "", shortLabel: "", usedPercent: r.used,
                                 resetAt: r.deadline, rawWindowSeconds: r.seconds)
        var q = AccountQuota(accountId: r.account, tool: r.tool, buckets: [bucket], queriedAt: r.at,
                             resetCredits: credits.isEmpty ? nil : ResetCredits(availableCount: 0, redemptions: credits))
        q.readingID = r.id
        return q
    }

    @discardableResult
    private func check(_ series: [Observation], times: [Int], peaks: [Double], baselines: [Double],
                       credit: Bool = false, window: Int = 604_800, tool: ToolType = .codex,
                       line: UInt = #line) async throws -> [SubscriptionWindowSample] {
        let url = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: url)
        let events = credit ? [ResetCreditEvent(id: "ticket", occurredAt: at(0))] : []
        let rows = series.map { row($0, window: window, tool: tool) }
        for (i, r) in rows.enumerated() {
            let q = quota(r, credits: events)
            await store.observe(q, now: r.at, retentionDays: 3650)
            let actual = await store.allSamples()
            let expected = SubscriptionHistoryStore.derive(seed: nil, readings: Array(rows[...i]), receipts: events)
            XCTAssertEqual(actual, expected, "prefix \(i)", line: line)
            let alert = QuotaAlertSnapshot(accountId: q.accountId, tool: q.tool, buckets: q.buckets,
                alertEpochs: actual.last?.alertDeadline.map { [r.bucket: $0] } ?? [:], queriedAt: r.at)
            XCTAssertEqual(alert.buckets.first?.usedPercent, r.used, line: line)
        }
        let cycles = await store.allSamples()
        // Reopen before the throttled JSON flush. SQLite must carry the tail.
        let reloaded = await SubscriptionHistoryStore(fileURL: url).allSamples()
        XCTAssertEqual(reloaded, cycles, line: line)
        XCTAssertEqual(cycles.compactMap(\.completedAt), times.map(at), line: line)
        XCTAssertEqual(cycles.map(\.peakUsedPercent), peaks, line: line)
        XCTAssertEqual(cycles.compactMap { $0.resetDetails?.nextUsedPercent }, baselines, line: line)
        XCTAssertEqual(cycles.compactMap(\.creditResetID), credit ? ["ticket"] : [], line: line)
        XCTAssertEqual(cycles.last?.lastUsedPercent, series.last?.1, line: line)
        await store.flushPendingWrites()
        return cycles
    }

    func testRecoveryPartialAndThirdAnchor() async throws {
        try await check([(0,97,a),(300,0,b),(900,6,b)], times: [300], peaks: [97,6], baselines: [0])
        try await check([(0,97,a),(300,12,b),(600,13,b)], times: [300], peaks: [97,13], baselines: [12])
        try await check([(0,83,a),(300,63,b),(600,38,b+172800),(900,39,b+172800)],
                        times: [300,600], peaks: [83,63,39], baselines: [63,38])
        try await check([(0,83,a),(300,63,b),(600,70,b+1200),(900,71,b+1200)],
                        times: [300], peaks: [83,71], baselines: [63])
    }

    func testAlternationAndUniqueRedemption() async throws {
        try await check([(0,97,a),(300,0,b),(600,97,a),(900,0,b)],
                        times: [300], peaks: [97,0], baselines: [0], credit: true)
        try await check([(0,75,a),(300,20,a),(600,75,a),(900,20,a)],
                        times: [300], peaks: [75,20], baselines: [20], credit: true)
        try await check([(0,83,a),(300,63,a),(600,64,a)],
                        times: [300], peaks: [83,64], baselines: [63], credit: true)
        try await check([(0,31,a),(300,0,b),(600,31,a),(900,0,b),(1200,4,b)],
                        times: [300], peaks: [31,4], baselines: [0])
    }

    func testIdleFirstUseNilAndSliding() async throws {
        try await check([(0,0,week),(600,1,week+480),(week+180,60,week+480),(week+780,0,2*week+780)],
                        times: [week+480], peaks: [60,0], baselines: [0])
        try await check([(0,97,a),(a,0,nil),(a+300,0,a+300+week)],
                        times: [a], peaks: [97,0], baselines: [0])
        try await check([(0,97,1500),(300,0,18300),(600,0,18600)],
                        times: [300], peaks: [97,0], baselines: [0], window: 18000)
        try await check([(0,40,a),(300,0,nil),(600,1,week+360),(900,2,week+360),(1200,3,week+360)],
                        times: [300], peaks: [40,3], baselines: [0])
        var idle: [Observation] = [(0,97,a),(300,0,b)]
        for t in stride(from: 7500, to: 13500, by: 300) { idle.append((t,0,t+week)) }
        idle.append((13500,3,week+13400))
        try await check(idle, times: [300], peaks: [97,3], baselines: [0])
    }

    func testReturnToOldAnchorAndScheduledFlip() async throws {
        let cycles = try await check([(0,31,a),(300,0,b),(1500,35,a),(1800,36,a),(100000,80,a),
                                      (200000,95,a),(a+300,2,a+week),(a+600,3,a+week)],
                                     times: [a], peaks: [95,3], baselines: [2], tool: .antigravity)
        XCTAssertEqual(cycles.first?.resetKind, .onSchedule)
        try await check([(0,31,3000),(3300,0,b),(3600,31,3000),(3900,0,b),(4200,0,b)],
                        times: [3000], peaks: [31,0], baselines: [0], tool: .antigravity)
        try await check([(0,31,a),(300,0,b),(600,0,b),(900,35,a),(1200,36,a),(1500,95,a)],
                        times: [], peaks: [95], baselines: [], tool: .antigravity)
    }

    func testSleepCannotProveStability() async throws {
        let wake = try await check([(0,97,a),(300,0,b),(7500,3,b+7200),(7800,4,b+7200),(8100,5,b+7200)],
                                   times: [300], peaks: [97,5], baselines: [0])
        XCTAssertFalse(wake[0].isStableCycle)
        let gap = try await check([(0,60,7200),(300,0,18300),(32400,10,46800),(32700,12,46800),(33000,13,46800)],
                                  times: [7200], peaks: [60,13], baselines: [10], window: 18000)
        XCTAssertEqual(gap.first?.hasObservationGap, true)
        try await check([(0,60,7200),(300,0,nil),(14400,10,25200),(14700,12,25200),(15000,13,25200)],
                        times: [7200], peaks: [60,13], baselines: [10], window: 18000, tool: .claude)
    }

    func testStabilityAndNonChainingTolerance() async throws {
        let steps: [Observation] = [(0,90,a),(300,0,b),(359,1,b+100),(360,1,b+110),
                                    (900,2,b+180),(1800,3,b+180),(2700,4,b+180),(3000,5,b+180)]
        let rows = steps.map { row($0, window: week, tool: .codex) }
        let derive = { (n: Int) in SubscriptionHistoryStore.derive(seed: nil, readings: Array(rows.prefix(n)), receipts: []) }
        XCTAssertEqual(derive(3).count, 1)
        XCTAssertEqual(derive(4).first?.resetConfidence, .tentative)
        XCTAssertEqual(derive(4).last?.alertDeadline, at(a))
        XCTAssertEqual(derive(4).last?.windowEnd, at(b))
        XCTAssertFalse(derive(7)[0].resetPresentation.showsMarker)
        let stable = try await check(steps, times: [300], peaks: [90,5], baselines: [0])
        XCTAssertEqual(stable.last?.windowEnd, at(b+180))
        XCTAssertTrue(stable[0].resetPresentation.showsMarker)
        XCTAssertNil(stable.last?.alertDeadline)
    }

    func testJournalCompactionAcrossWeeklyBoundaryAndUnreadableProtection() async throws {
        let dir = try makeTemporaryVibeBarHome()
        let file = dir.appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        let events: [Observation] = [(0,55,a),(99000,97,a),(100000,0,704800),(100900,1,704800),
                                     (101800,2,704800),(102700,3,704800),(359300,4,704800),(460000,5,704800)]
        let rows = events.map { row($0, window: week, tool: .codex) }
        for r in rows {
            await store.observe(quota(r, credits: []), now: r.at, retentionDays: 3650)
            await store.flushPendingWrites()
        }
        let journal = ResetReadingJournal(history: file)
        journal.load()
        XCTAssertEqual(journal.rows.values.first?.map(\.at), [at(359300),at(460000)])
        let reopened = await SubscriptionHistoryStore(fileURL: file).allSamples()
        XCTAssertEqual(reopened, SubscriptionHistoryStore.derive(seed: nil, readings: rows, receipts: []))
        XCTAssertTrue(reopened.first?.isStableCycle == true)
        let bad = dir.appendingPathComponent("bad.json")
        let invalid = ResetReadingJournal(history: bad)
        let bytes = Data("unreadable".utf8)
        try bytes.write(to: invalid.url)
        invalid.append(rows)
        invalid.trim(before: at(999999), force: true)
        XCTAssertEqual(try Data(contentsOf: invalid.url), bytes)
    }

    func testUpgradeRejectsClockSlidesAndPreservesOriginalBytes() async throws {
        for (before, after) in [(0.0,0.0),(40,41),(97,0)] {
            let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
            var closed = row((0,before,a), window: week, tool: .codex).open(at(a))
            closed.completedAt = at(300)
            closed.windowEnd = at(300)
            closed.resetKind = .earlyClockRestarted
            closed.completionReason = .refillDetected
            closed.resetDetails = .init(previousResetAt: at(a), nextResetAt: at(b), previousUsedPercent: before,
                                        nextUsedPercent: after, observedAfter: at(0), observedBefore: at(300))
            var next = row((300,after,b), window: week, tool: .codex).open(at(b))
            next.lastSeenAt = at(4000)
            next.observationCount = 12
            let json = String(decoding: try JSONEncoder().encode([closed,next]), as: UTF8.self)
            let bytes = Data("{\"schemaVersion\":2,\"legacyTimelineImported\":true,\"samples\":\(json)}".utf8)
            try bytes.write(to: file)
            for _ in 0..<2 {
                let store = SubscriptionHistoryStore(fileURL: file)
                await store.importLegacyTimeline([], retentionDays: 3650)
                let samples = await store.allSamples()
                XCTAssertEqual(samples.compactMap(\.completedAt), before > after ? [at(300)] : [])
                XCTAssertEqual(samples.filter(\.hasEarlyResetMarker).count, before > after ? 1 : 0)
                XCTAssertEqual(samples.last?.peakUsedPercent, after)
                XCTAssertNil(samples.first?.creditResetID)
                XCTAssertEqual(samples.last?.lastUsedPercent, after)
                XCTAssertEqual(try Data(contentsOf: file.appendingPathExtension("before-derivation")), bytes)
            }
        }
    }

    func testAlertUsageAndDedupAreIndependent() {
        var state = QuotaAlertState.empty
        func evaluate(_ used: Double, _ end: Int) -> [QuotaAlert] {
            let r = row((0,used,end), window: week, tool: .codex)
            let q = quota(r, credits: [])
            let input = QuotaAlertSnapshot(accountId: q.accountId, tool: q.tool, buckets: q.buckets,
                                           alertEpochs: [r.bucket: at(a)], queriedAt: base)
            let result = QuotaAlertEvaluator.evaluate(snapshots: [input], settings: .init(enabled: true),
                state: state, now: base, maxReadingAge: 900)
            state = result.state
            return result.alerts
        }
        XCTAssertTrue(evaluate(31,a).isEmpty)
        XCTAssertTrue(evaluate(0,b).isEmpty)
        XCTAssertTrue(evaluate(35,a).isEmpty)
        XCTAssertEqual(evaluate(95,a).first?.usedPercent, 95)
        XCTAssertTrue(evaluate(0,b).isEmpty)
        XCTAssertTrue(evaluate(95,a).isEmpty)
    }

    func testLateCreditReplacesUnknownEstimateWithoutReusingReceipt() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        let receipt = ResetCreditEvent(id: "only", occurredAt: at(180))
        let input: [Observation] = [(0,83,a),(300,63,a),(600,64,a),(900,38,a),(1200,39,a)]
        for (i, value) in input.enumerated() {
            let r = row(value, window: week, tool: .claude)
            await store.observe(quota(r, credits: i >= 2 ? [receipt] : []), now: r.at)
            let cycles = await store.allSamples()
            let start = QuotaCapacityEstimator.countingStart(accountId: r.account, bucketId: r.bucket,
                windowStart: base, now: r.at, observations: [], cycles: cycles)
            if i == 1 || i == 4 { XCTAssertEqual(start, .refillTimeUnknown) }
            if i == 2 { XCTAssertEqual(start, .from(at(300), baselineUsedPercent: 63)) }
        }
        let results = await store.allSamples()
        XCTAssertEqual(results.compactMap(\.creditResetID), ["only"])
    }

    func testUnreadableJournalDoesNotReplaceExistingProjection() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let original = SubscriptionHistoryStore(fileURL: file)
        let r = row((0,97,a), window: week, tool: .codex)
        await original.observe(quota(r, credits: []), now: r.at)
        await original.flushPendingWrites()
        let before = try Data(contentsOf: file)
        let url = ResetReadingJournal(history: file).url
        let corrupt = Data("damaged".utf8)
        try corrupt.write(to: url, options: .atomic)
        let reopened = SubscriptionHistoryStore(fileURL: file)
        let next = row((300,0,b), window: week, tool: .codex)
        await reopened.observe(quota(next, credits: []), now: next.at)
        await reopened.flushPendingWrites()
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testWeeklyTimelineConfirmsOnlySustainedDrop() async throws {
        let store = SubscriptionHistoryStore(fileURL: try makeTemporaryVibeBarHome().appendingPathComponent("history.json"))
        let data = Data(#"{"schemaVersion":2,"legacyTimelineImported":false,"samples":[]}"#.utf8)
        for (before, after) in [(97.0,0.0),(0,0),(40,41)] {
            let series: [Observation] = [(0,before,a),(3600,after,b),(7200,after+4,b)]
            let points = series.map { t, used, end in
                FillTimelinePoint(accountId: "synthetic", tool: .codex, bucketId: "weekly",
                    slotStart: at(t), usedPercent: used, sampledAt: at(t), resetAt: end.map(at), rawWindowSeconds: week)
            }
            let preview = try await store.previewMigration(data, points: points)
            XCTAssertEqual(preview.after.compactMap(\.completedAt), before > after ? [at(3600)] : [])
            XCTAssertEqual(preview.after.filter(\.isStableCycle).count, before > after ? 1 : 0)
            XCTAssertEqual(preview.after.compactMap { $0.resetDetails?.nextUsedPercent }, before > after ? [0] : [])
        }
    }
}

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
                        times: [week+780], peaks: [60,0], baselines: [0])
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
                                     times: [a+300], peaks: [95,3], baselines: [2], tool: .antigravity)
        XCTAssertEqual(cycles.first?.resetKind, .onSchedule)
        try await check([(0,31,3000),(3300,0,b),(3600,31,3000),(3900,0,b),(4200,0,b)],
                        times: [3300], peaks: [31,0], baselines: [0], tool: .antigravity)
        try await check([(0,31,a),(300,0,b),(600,0,b),(900,35,a),(1200,36,a),(1500,95,a)],
                        times: [], peaks: [95], baselines: [], tool: .antigravity)
    }

    func testSleepCannotProveStability() async throws {
        let wake = try await check([(0,97,a),(300,0,b),(7500,3,b+7200),(7800,4,b+7200),(8100,5,b+7200)],
                                   times: [300], peaks: [97,5], baselines: [0])
        XCTAssertFalse(wake[0].isStableCycle)
        let gap = try await check([(0,60,7200),(300,0,18300),(32400,10,46800),(32700,12,46800),(33000,13,46800)],
                                  times: [32400], peaks: [60,13], baselines: [10], window: 18000)
        XCTAssertEqual(gap.first?.hasObservationGap, true)
        try await check([(0,60,7200),(300,0,nil),(14400,10,25200),(14700,12,25200),(15000,13,25200)],
                        times: [14400], peaks: [60,13], baselines: [10], window: 18000, tool: .claude)
    }

    func testStabilityAndNonChainingTolerance() async throws {
        let steps: [Observation] = [(0,90,a),(300,0,b),(359,1,b+100),(360,1,b+110),
                                    (900,2,b+180),(1800,3,b+180),(2700,4,b+180),(3000,5,b+180)]
        let rows = steps.map { row($0, window: week, tool: .codex) }
        let derive = { (n: Int) in SubscriptionHistoryStore.derive(seed: nil, readings: Array(rows.prefix(n)), receipts: []) }
        XCTAssertEqual(derive(3).count, 1)
        XCTAssertEqual(derive(4).first?.resetConfidence, .tentative)
        XCTAssertNil(derive(4).last?.alertDeadline)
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
        XCTAssertTrue(invalid.isReadable)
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
        XCTAssertEqual(evaluate(95,b).count, 1)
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

    func testUnreadableJournalIsQuarantinedAndProjectionContinues() async throws {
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
        let names = LastGoodStateFile(url: url, maxBytes: .max).quarantinedNames()
        let parked = url.deletingLastPathComponent().appendingPathComponent(try XCTUnwrap(names.first))
        XCTAssertEqual(try Data(contentsOf: parked.appendingPathComponent(url.lastPathComponent)), corrupt)
        XCTAssertNotEqual(try Data(contentsOf: file), before)
        await reopened.eraseAll()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:file.deletingLastPathComponent().path).filter { $0.hasPrefix("history.") }.isEmpty)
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

    func testReadingAlerts() {
        for (scenario, times) in [[0,300,46800,58800], [0,1800,18000,19800],
                                  [0,300,600,900,1500,2100,2700,3300], [0,300,600,900]].enumerated() {
            var state = QuotaAlertState.empty
            var rows = [ResetReading]()
            var fired = [Int]()
            for (i,t) in times.enumerated() {
                let end = i < 2 || scenario == 3 ? 15000 : scenario == 0 ? 64800 : 36000
                let r = row((t, i == 0 || i == 2 ? 10 : scenario == 2 && i == 1 ? 50 : 85, end), window: 18000, tool: .claude)
                rows.append(r)
                let events = scenario == 3 && i >= 2 ? [ResetCreditEvent(id: "one", occurredAt: at(500))] : []
                let q = quota(r, credits: events)
                let cycles = SubscriptionHistoryStore.derive(seed: nil, readings: rows, receipts: events)
                let input = QuotaAlertSnapshot(accountId: q.accountId, tool: q.tool, buckets: q.buckets,
                    redemptionStarts: cycles.first(where: { $0.creditResetID != nil })?.completedAt.map { [r.bucket: $0] } ?? [:], resetCredits: q.resetCredits, queriedAt: r.at)
                let result = QuotaAlertEvaluator.evaluate(snapshots: [input], settings: .init(enabled: true),
                    state: state, now: r.at, maxReadingAge: 3600)
                state = result.state
                if !result.alerts.isEmpty { fired.append(i) }
            }
            XCTAssertEqual(fired, scenario == 2 ? [3] : [1,3], "scenario \(scenario)")
        }
    }

    func testEvidenceRegressions() {
        func derive(_ series: [Observation], _ events: [Int] = []) -> [SubscriptionWindowSample] {
            SubscriptionHistoryStore.derive(seed: nil, readings: series.map { value in
                var reading = row(value, window: 18000, tool: .claude)
                reading.pollSeconds = 1800
                return reading
            },
                receipts: events.map { ResetCreditEvent(id: String($0), occurredAt: at($0)) })
        }
        let lag = derive([(0,60,18000),(18060,61,18000),(18360,1,36000)])
        XCTAssertEqual(lag.first?.completedAt, at(18360))
        XCTAssertTrue(lag[0].isStableCycle)
        let lane = SyncQuotaForecast.Lane(tool: .claude, account: "synthetic", bucket: "weekly",
            evidence: .init(observations: [], cycles: lag), now: Int64(at(18400).timeIntervalSince1970))
        XCTAssertEqual(lane.cycles.first?.count, 8)
        XCTAssertEqual(lane.cycles.first?[4], Int64(at(18360).timeIntervalSince1970))
        let slow = derive([(0,97,15000),(1800,0,19800),(3600,1,19800),(5400,2,19800)])
        XCTAssertTrue(slow[0].isStableCycle)
        let empty = derive([(0,40,7200)] + stride(from: 300, through: 9000, by: 300).map { ($0,0,nil) })
        XCTAssertEqual(empty.first?.completedAt, at(300))
        XCTAssertTrue(empty[0].isStableCycle)
        let burn: [Observation] = [75,0,5,12,20,30,40,50,60,68,72,74,75].enumerated().map { ($0.offset*300,Double($0.element),3600) }
        XCTAssertEqual(derive(burn + [(3900,1,21900)], [200]).compactMap(\.creditResetID), ["200"])
        let twice = derive([(0,75,14400),(300,0,14400),(600,15,14400),(900,30,14400),(1200,50,14400),
                            (1500,65,14400),(1800,0,14400),(2100,3,14400)], [200,1700])
        XCTAssertEqual(twice[1].peakUsedPercent,65)
    }

    func testScheduledMigration() async throws {
        let store = SubscriptionHistoryStore(fileURL: try makeTemporaryVibeBarHome().appendingPathComponent("history.json"))
        var sample = row((0,70,a), window: week, tool: .codex).open(at(a))
        sample.completedAt = at(a)
        sample.completionReason = .scheduledReset
        sample.resetKind = .onSchedule
        let json = String(decoding: try JSONEncoder().encode([sample]), as: UTF8.self)
        let data = Data("{\"schemaVersion\":2,\"legacyTimelineImported\":true,\"samples\":\(json)}".utf8)
        let preview = try await store.previewMigration(data, points: [])
        XCTAssertTrue(preview.after[0].isStableCycle)
    }

    func testJournalLossAndEmptyCreation() async throws {
        for damage in ["missing","empty","bad"] {
            let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
            let store = SubscriptionHistoryStore(fileURL: file)
            for t in [0,300,18300,18600] {
                let r = row((t,50,t < 18000 ? 18000 : 36000), window: 18000, tool: .codex)
                await store.observe(quota(r, credits: []), now: r.at)
            }
            await store.flushPendingWrites()
            let url = ResetReadingJournal(history: file).url
            try FileManager.default.removeItem(at: url)
            if damage != "missing" { try Data((damage == "bad" ? "broken" : "").utf8).write(to: url) }
            let next = SubscriptionHistoryStore(fileURL: file)
            let r = row((19000,70,36000), window: 18000, tool: .codex)
            await next.observe(quota(r, credits: []), now: r.at)
            await next.flushPendingWrites()
            let saved = await SubscriptionHistoryStore(fileURL: file).allSamples()
            XCTAssertEqual(saved.filter(\.isCompleted).count, 1, damage)
            XCTAssertEqual(saved.last?.lastUsedPercent,70,damage)
        }
    }

    func testPausedCompaction() async throws {
        for window in [18000,week] {
            let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
            let store = SubscriptionHistoryStore(fileURL: file)
            var rows = [ResetReading]()
            for day in 0..<7 {
                for h in 0..<(window == week ? 24 : 4) {
                    let t = day*86400+h*3600
                    let end = window == week ? week : day*86400+window
                    let r = row((t,t < 43200 ? 30 : t < 90000 ? 10 : 50,end), window: window, tool: .codex)
                    rows.append(r)
                    await store.observe(quota(r, credits: []), now: r.at)
                    await store.flushPendingWrites()
                }
            }
            let saved = await store.allSamples()
            let batch = SubscriptionHistoryStore.derive(seed: nil, readings: rows, receipts: [])
            XCTAssertEqual(saved.count,batch.count)
            XCTAssertEqual(saved.last?.observationCount,batch.last?.observationCount)
            XCTAssertEqual(saved.last?.estimatePaused,batch.last?.estimatePaused)
        }
    }

    func testCheckpointReplayMatchesBatchWithLateReturns() async throws {
        for seed in 1...20 {
            let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
            var store = SubscriptionHistoryStore(fileURL: file)
            var state = UInt64(seed)
            func random(_ n: Int) -> Int {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return Int(state >> 32) % n
            }
            let peak = Double(30 + random(40))
            let late = (100 + random(44)) * 3600
            var series: [Observation] = [(0, peak, week)]
            for i in 0...9 {
                series.append(((i + 1) * 300, Double(i), week))
            }
            series += [(76 * 3600, 10, week), (98 * 3600, 11, week),
                       (late, peak, week), (late + 300, peak, week)]
            let rows = series.map { row($0, window: week, tool: .antigravity) }
            for r in rows {
                await store.observe(quota(r, credits: []), now: r.at, retentionDays: 3650)
                await store.flushPendingWrites()
                if r.at == at(98 * 3600) {
                    await store.closeReadingJournal()
                    let journal = ResetReadingJournal(history: file)
                    journal.load()
                    XCTAssertEqual(journal.rows[r.key]?.first?.at, at(76 * 3600))
                    journal.closeDatabase()
                    store = SubscriptionHistoryStore(fileURL: file)
                }
            }
            await store.closeReadingJournal()
            let actual = await SubscriptionHistoryStore(fileURL: file).allSamples()
            let batch = SubscriptionHistoryStore.derive(seed: nil, readings: rows, receipts: [])
            XCTAssertEqual(actual, batch, "seed \(seed)")
            XCTAssertEqual(batch.count, 2)
        }
    }

    func testCheckpointReplayMatchesBatchWithJitter() async throws {
        for seed in 1...20 {
            var state = UInt64(seed)
            func random(_ n: Int) -> Int {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return Int(state >> 32) % n
            }
            let peak = Double(30 + random(40))
            let jitter = Double(1 + random(15)) / 10
            let poll = 60 + random(240)
            for crosses in [true, false] {
                let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
                let store = SubscriptionHistoryStore(fileURL: file)
                var values = [peak, 0, peak * 0.3, peak * 0.7, peak, peak - jitter]
                values += crosses ? [peak + 6, peak + 9] : [peak + jitter, peak - jitter]
                var series: [Observation] = values.enumerated().map { ($0.offset * poll, $0.element, week) }
                series += [(76 * 3600, peak + 10, week), (98 * 3600, peak + 11, week)]
                let rows = series.map { row($0, window: week, tool: .antigravity) }
                for r in rows {
                    await store.observe(quota(r, credits: []), now: r.at, retentionDays: 3650)
                    await store.flushPendingWrites()
                }
                await store.closeReadingJournal()
                let actual = await SubscriptionHistoryStore(fileURL: file).allSamples()
                let batch = SubscriptionHistoryStore.derive(seed: nil, readings: rows, receipts: [])
                XCTAssertEqual(batch.count, crosses ? 2 : 1, "seed \(seed)")
                XCTAssertEqual(actual, batch, "seed \(seed), crosses \(crosses)")
            }
        }
    }

    func testCheckpointReplayMatchesBatch() async throws {
        for seed in 1...300 {
            var state = UInt64(seed)
            func random(_ n: Int) -> Int {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return Int(state >> 32) % n
            }
            let window = seed.isMultiple(of: 2) ? week : 18000
            let poll = [60,180,300,600,1800][seed % 5]
            let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
            var store = SubscriptionHistoryStore(fileURL: file)
            var events = [ResetCreditEvent]()
            var rows = [ResetReading]()
            var t = 0, end = window, used = 50
            var flip: (Int, Int)?
            for step in 0..<90 {
                t += step > 0 && random(8) == 0 ? (8 + random(24))*3600 : poll
                var reading: Observation
                if t >= end {
                    end = t + window
                    used = random(10)
                    flip = nil
                } else if random(10) == 0 && used > 15 {
                    flip = random(2) == 0 ? (used,end) : nil
                    used = 0
                    end = t + window
                } else {
                    used = min(100,used + random(9))
                }
                if let previous = flip, used != 0 {
                    reading = (t,Double(previous.0),previous.1)
                    flip = nil
                } else {
                    reading = (t,Double(used),end)
                }
                if step == 30 || step == 60 {
                    await store.closeReadingJournal()
                    store = SubscriptionHistoryStore(fileURL: file)
                }
                if step % 23 == 5 {
                    reading = (t,0,nil)
                } else if step % 19 == 8 {
                    reading = (t,0,end)
                } else if step % 29 == 11, let last = rows.last, last.used > 0, t < end {
                    events.append(.init(id: String(step), occurredAt: at(t-1)))
                    used = 0
                    reading = (t,0,end)
                }
                var r = row(reading, window: window, tool: .antigravity)
                r.pollSeconds = poll
                rows.append(r)
                await store.observe(quota(r, credits: events), now: r.at, retentionDays: 3650, pollSeconds: poll)
                await store.flushPendingWrites()
            }
            // Preserve each original random stream and exercise rapid reuse
            // in a fresh window on a subset of lanes before reopening.
            if seed.isMultiple(of: 3) {
                t = max(t + poll, end)
                end = t + window
                let peak = 24 + random(40)
                let shapes = [
                    [peak, 0, peak / 2 + 1, peak * 2 / 3, peak * 4 / 5, peak, peak + 5],
                    [peak, 0, 0, 0, peak / 3, peak, peak, peak],
                    [peak, 0, peak / 2, peak, peak, peak]
                ]
                for value in shapes[(seed / 3) % shapes.count] {
                    var r = row((t, Double(value), end), window: window, tool: .antigravity)
                    r.pollSeconds = poll
                    rows.append(r)
                    await store.observe(quota(r, credits: events), now: r.at, retentionDays: 3650, pollSeconds: poll)
                    await store.flushPendingWrites()
                    t += poll
                }
            }
            let batch = SubscriptionHistoryStore.derive(seed: nil, readings: rows, receipts: events)
            let actual = await SubscriptionHistoryStore(fileURL: file).allSamples()
            guard actual == batch else {
                XCTFail("seed \(seed), cycles \(actual.count)/\(batch.count), first mismatch \(zip(actual,batch).first { $0 != $1 }.map { String(describing: $0) } ?? "length")")
                return
            }
        }
    }

    func testClockCorrectionAndFirstUse() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        let values: [Observation] = [(0,40,a),(300,41,a),(30*86400,45,a),(600,42,a),(900,0,b),(1200,1,b)]
        for item in values {
            let r = row(item, window: week, tool: .codex)
            await store.observe(quota(r, credits: []), now: r.at, retentionDays: 3650)
        }
        await store.flushPendingWrites()
        let saved = await SubscriptionHistoryStore(fileURL: file).allSamples()
        XCTAssertEqual(saved.compactMap(\.completedAt), [at(900)])
        XCTAssertEqual(saved.last?.lastSeenAt,at(1200))
        let empty: [Observation] = [(0,40,a)] + stride(from: 300, through: 21600, by: 300).map { ($0,0,nil) }
        let readings = empty.map { row($0, window: week, tool: .antigravity) }
        let idle = SubscriptionHistoryStore.derive(seed: nil, readings: readings, receipts: [])
        XCTAssertNil(idle.last?.windowStart)
        let used = SubscriptionHistoryStore.derive(seed: nil, readings: readings + [
            row((21900,2,week+21900), window: week, tool: .antigravity)
        ], receipts: [])
        XCTAssertEqual(used.compactMap(\.completedAt), [at(300)])
        XCTAssertEqual(used.last?.windowStart,at(21900))
    }

    func testJitterAndMissedCandidate() {
        func derive(_ values: [Observation]) -> [SubscriptionWindowSample] {
            SubscriptionHistoryStore.derive(seed: nil, readings: values.map { row($0, window: 18000, tool: .codex) }, receipts: [])
        }
        XCTAssertEqual(derive([(17670,60,18000),(17970,0,35970)])[0].resetKind,.onSchedule)
        XCTAssertNil(derive([(0,5,18000),(300,4,18000)])[0].estimatePaused)
        let gap = derive([(0,60,7200),(300,0,18300),(20000,10,37000)])
        XCTAssertTrue(gap[0].hasObservationGap == true)
        XCTAssertFalse(gap[0].isStableCycle)
    }

    func testFrozenBoundaryAcceptsLateReceipt() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        let receipt = ResetCreditEvent(id: "late", occurredAt: at(200))
        for t in [0,300,900,1500,2100,2700,3300,350000,360000] {
            let r = row((t,t == 0 ? 97 : 0,t == 0 ? a : b), window: week, tool: .codex)
            await store.observe(quota(r, credits: t == 360000 ? [receipt] : []), now: r.at)
            await store.flushPendingWrites()
        }
        let saved = await SubscriptionHistoryStore(fileURL: file).allSamples()
        XCTAssertEqual(saved.compactMap(\.completedAt), [at(300)])
        XCTAssertEqual(saved.compactMap(\.creditResetID), ["late"])
    }
}

extension ResetDerivationTests {
    private func alertSequence(_ values: [Double], end: Date?, window: Int?, upgrade: Bool = false) -> [Int] {
        var state = QuotaAlertState.empty
        var fired = [Int]()
        for (i, used) in values.enumerated() {
            let time = at(i*300)
            let bucket = QuotaBucket(id: "pool", title: "", shortLabel: "", usedPercent: used,
                                     resetAt: end, rawWindowSeconds: window)
            let input = QuotaAlertSnapshot(accountId: "test", tool: .claude, buckets: [bucket], queriedAt: time)
            let result = QuotaAlertEvaluator.evaluate(snapshots: [input], settings: .init(enabled: true),
                state: state, now: time, maxReadingAge: 900)
            state = result.state
            if upgrade && i == 1 {
                state.marks = state.marks.mapValues { .init(at: $0.at, cycle: nil) }
            } else if !result.alerts.isEmpty { fired.append(i) }
        }
        return fired
    }

    func testUndatedAlertWeekAndUpgrade() {
        let values = [70.0] + Array(repeating: 90.0, count: 7*288)
        for window in [nil, 18000] {
            XCTAssertEqual(alertSequence(values, end: nil, window: window), [1])
            XCTAssertEqual(alertSequence(values, end: nil, window: window, upgrade: true), [])
        }
        XCTAssertEqual(alertSequence([70,90,79,90], end: nil, window: nil), [1,3])
    }

    func testSustainedRearm() {
        XCTAssertEqual(alertSequence([75,85,20,22,85,20,22,24,80], end: at(a), window: week), [1,8])
    }

    private func project(_ values: [Observation], events: [Int] = [], window: Int = 604800,
                         tool: ToolType = .antigravity) -> [SubscriptionWindowSample] {
        SubscriptionHistoryStore.derive(seed: nil, readings: values.map { row($0, window: window, tool: tool) },
            receipts: events.map { ResetCreditEvent(id: String($0), occurredAt: at($0)) })
    }

    func testAntigravityRapidReuseOnUnchangedDeadline() {
        let cases: [(Int, Int, [Double])] = [
            (300, week, [31, 0, 14, 20, 26, 31, 36]),
            (300, week, [31, 0, 17, 17.2, 20, 24]),
            (300, week, [23.4, 0, 12, 14, 16, 18, 20]),
            (1800, 18000, [31, 0, 17, 20, 24, 28])
        ]
        for (poll, window, values) in cases {
            let cycles = project(values.enumerated().map { ($0.offset * poll, $0.element, window) }, window: window)
            XCTAssertEqual(cycles.compactMap(\.completedAt), [at(poll)])
            XCTAssertEqual(cycles.first?.resetDetails?.nextUsedPercent, 0)
            XCTAssertEqual(cycles.map(\.peakUsedPercent), [values[0], values.last!])
        }
    }

    func testAntigravityReturnsOnUnchangedDeadline() {
        let cases: [(Int, [Double])] = [
            (300, [31, 31, 0, 31, 31]), (300, [31, 0, 0, 31]),
            (300, [8, 7.5, 3.1, 4.1, 5.6, 7.0]), (300, [31, 0, 31, 0, 31]),
            (300, [31, 0, 27, 27, 31]),
            (1800, [31, 0, 0, 31, 31]), (1800, [31, 0, 1, 29, 31])
        ]
        for (poll, values) in cases {
            let cycles = project(values.enumerated().map { ($0.offset * poll, $0.element, 18000) }, window: 18000)
            XCTAssertEqual(cycles.count, 1, "\(values)")
            XCTAssertNil(cycles.last?.estimatePaused)
        }
    }

    func testBriefSameAnchorDips() {
        let flips = project([(0,31,a),(300,0,a),(600,31,a),(900,31,a),(1200,0,b),(1500,31,a),
                             (1800,0,b),(2100,1,b)])
        XCTAssertEqual(flips.compactMap(\.completedAt),[at(300)])
        for values in [[85,0,85],[85,20,21,84],[85,0,85,0,85]] {
            let cycles = project((values + Array(repeating: 85, count: 12)).enumerated().map {
                ($0.offset*300,Double($0.element),a)
            })
            XCTAssertEqual(cycles.count,1)
            XCTAssertNil(cycles.last?.estimatePaused)
        }
    }

    func testEmptyRunReversal() {
        let run: [Observation] = [(0,40,a)] + stride(from: 300, through: 3900, by: 300).map { ($0,0,nil) }
        let back = project(run + [(4200,41,a),(4500,41,a),(4800,41,a)])
        XCTAssertEqual(back.count,1)
        XCTAssertNil(back.last?.estimatePaused)
        let isolated = project(run + [(4200,40,a)] + stride(from: 4500, through: 8100, by: 300).map { ($0,0,nil) })
        XCTAssertEqual(isolated.compactMap(\.completedAt),[at(300)])
        XCTAssertEqual(isolated.last?.peakUsedPercent,0)
    }

    func testStaleRunsAfterCredit() {
        let series: [Observation] = [75,20,75,24,75,75,30].enumerated().map { ($0.offset*300,Double($0.element),a) }
        let result = project(series, events:[200], tool:.claude)
        XCTAssertEqual(result.last?.peakUsedPercent,30)
        XCTAssertNil(result.last?.estimatePaused)
        let second = project([(0,75,a),(300,0,a),(600,75,a),(900,0,a)], events:[200,800], tool:.claude)
        XCTAssertEqual(second.compactMap(\.creditResetID),["200","800"])
    }

    func testWakeAwaitingAnchor() {
        let cycles = project([(0,10,15000),(300,85,15000),(46800,0,nil),(47100,0,nil),(48600,1,66600)], window:18000)
        XCTAssertEqual(cycles.last?.windowStart,at(48600))
        XCTAssertNil(cycles.last?.estimatePaused)
    }

    func testRevertedPauseAndDeadlineOnly() {
        let reverted = project([(0,40,a),(300,0,nil),(600,0,nil),(900,40,a),(1200,40,a)])
        XCTAssertNil(reverted.last?.estimatePaused)
        let back = project([(0,85,a),(300,0,b),(600,85,a),(900,85,a)])
        XCTAssertNil(back.last?.estimatePaused)
        XCTAssertEqual(project([(0,97,a),(28800,85,b)], tool:.codex).count,1)
    }

    func testReplenishedClaudeInventory() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        for (t,left) in [(0,2),(300,1),(6900,2),(7200,1)] {
            let r = row((t,left == 2 ? 85 : 10,a), window:week, tool:.claude)
            var q = quota(r,credits:[])
            q.resetCredits = ResetCredits(availableCount:left, tokens:[
                ResetCreditToken(id:"grant",remaining:left,expiresAt:at(week))
            ])
            await store.observe(q,now:r.at)
        }
        await store.flushPendingWrites()
        let saved = await SubscriptionHistoryStore(fileURL:file).allSamples()
        XCTAssertEqual(Set(saved.compactMap(\.creditResetID)).count,2)
    }

    func testRepeatedGrantSpend() {
        let token = ResetCreditToken(id:"grant", remaining:1, expiresAt:at(week))
        func spend(_ t: Int) -> [ResetCreditEvent] {
            ResetCredits.inferredRedemptions(previous:[token], previousObservedAt:at(t-300), current:[], now:at(t), replenishable:true)
        }
        XCTAssertEqual(spend(300), spend(300))
        XCTAssertNotEqual(spend(300).first?.id, spend(7200).first?.id)
    }
}

extension ResetDerivationTests {
    func testUndatedTrimAndRetention() async throws {
        for deadline in [nil,a] {
            let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
            let store = SubscriptionHistoryStore(fileURL:file)
            for day in 0...10 {
                let r = row((day*86400,deadline == nil ? 0 : 40,deadline), window:week, tool:.antigravity)
                await store.observe(quota(r, credits:[]), now:r.at, retentionDays:30)
            }
            await store.flushPendingWrites()
            let journal = ResetReadingJournal(history:file)
            journal.load()
            XCTAssertLessThanOrEqual(journal.rows.values.first?.count ?? 0,6)
            journal.closeDatabase()
            await store.prune(retentionDays:30, now:at(45*86400))
            await store.flushPendingWrites()
            let saved = await SubscriptionHistoryStore(fileURL:file).allSamples()
            XCTAssertTrue(saved.isEmpty)
            journal.load()
            XCTAssertTrue(journal.rows.isEmpty)
        }
    }

    func testMigrationCheckpointAndAppend() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        var old = row((0,40,a), window:week, tool:.codex).open(at(a))
        old.completedAt = at(20000)
        old.windowEnd = at(20000)
        old.observationCount = 60
        old.resetKind = .earlyClockRestarted
        old.completionReason = .refillDetected
        old.resetDetails = .init(previousResetAt:at(a), nextResetAt:at(b), previousUsedPercent:40,
                                 nextUsedPercent:41, observedAfter:base, observedBefore:at(20000))
        let next = row((20000,41,b), window:week, tool:.codex).open(at(b))
        let json = String(decoding:try JSONEncoder().encode([old,next]), as:UTF8.self)
        try Data("{\"schemaVersion\":2,\"legacyTimelineImported\":true,\"samples\":\(json)}".utf8).write(to:file)
        let store = SubscriptionHistoryStore(fileURL:file)
        for t in [20300,20600] {
            let r = row((t,42,b), window:week, tool:.codex)
            await store.observe(quota(r,credits:[]),now:r.at)
            if t == 20300 { await store.importLegacyTimeline([],retentionDays:3650) }
        }
        await store.flushPendingWrites()
        let saved = await SubscriptionHistoryStore(fileURL:file).allSamples()
        XCTAssertEqual(saved.first?.firstSeenAt,base)
        XCTAssertEqual(saved.first?.observationCount,63)
    }

    func testPatchAndClockRestart() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL:file)
        let r = row((0,40,a), window:week, tool:.codex)
        var q = quota(r,credits:[])
        await store.observe(q,now:base)
        q.buckets[0].usedPercent = 44
        await store.observe(q,now:at(1))
        await store.flushPendingWrites()
        let patched = await SubscriptionHistoryStore(fileURL:file).allSamples()
        XCTAssertEqual(patched.first?.peakUsedPercent,44)
        XCTAssertEqual(patched.first?.observationCount,1)
        for t in [30*86400,300] {
            let next = row((t,45,a), window:week, tool:.codex)
            await store.observe(quota(next,credits:[]),now:next.at,retentionDays:3650)
            await store.flushPendingWrites()
        }
        let saved = await SubscriptionHistoryStore(fileURL:file).allSamples()
        XCTAssertEqual(saved.last?.lastSeenAt,at(300))
    }

    func testNewestOpenSeed() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let samples = [row((0,10,a), window:week, tool:.codex).open(at(a)),
                       row((300,40,a), window:week, tool:.codex).open(at(a))]
        let json = String(decoding:try JSONEncoder().encode(samples), as:UTF8.self)
        try Data("{\"schemaVersion\":2,\"legacyTimelineImported\":true,\"samples\":\(json)}".utf8).write(to:file)
        let store = SubscriptionHistoryStore(fileURL:file)
        let r = row((600,45,a), window:week, tool:.codex)
        await store.observe(quota(r,credits:[]),now:r.at)
        let saved = await store.allSamples()
        XCTAssertEqual(saved.first?.firstSeenAt,at(300))
    }

    func testScheduledReceiptIsNotEarly() throws {
        var sample = row((0,40,a), window:week, tool:.codex).open(at(a))
        sample.completedAt = at(a)
        sample.resetKind = .onSchedule
        sample.creditResetAt = at(a)
        XCTAssertFalse(sample.countsAsEarlyRefill)
        sample.resetKind = .earlyClockUnchanged
        XCTAssertTrue(sample.countsAsEarlyRefill)
    }
}


extension ResetDerivationTests {
    func testClockCorrectionBeforeJSONFlush() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL:file)
        for t in [0,300,30*86400,600] {
            let r = row((t,40,a), window:week, tool:.codex)
            await store.observe(quota(r,credits:[]),now:r.at,retentionDays:3650)
        }
        let recovered = await SubscriptionHistoryStore(fileURL:file).allSamples()
        XCTAssertEqual(recovered.last?.lastSeenAt,at(600))
    }
}

extension ResetDerivationTests {
    func testOverlappingAlertAnchorsPreferNearest() {
        let key = QuotaAlert.Kind.usageThreshold.rawValue + "|synthetic|weekly|80"
        var state = QuotaAlertState.empty
        state.baselined.insert(QuotaAlert.Kind.usageThreshold.rawValue + "|synthetic")
        state.marks[key] = .init(at: at(0), cycle: at(a))
        state.marks[key + "|later"] = .init(at: at(600), cycle: at(a + 800))
        for (offset, count) in [(300,1),(500,0)] {
            let r = row((900,85,a + offset), window: week, tool: .claude)
            let input = QuotaAlertSnapshot(accountId: r.account, tool: r.tool, buckets: quota(r, credits: []).buckets,
                                           redemptionStarts: [r.bucket: at(300)], queriedAt: r.at)
            let result = QuotaAlertEvaluator.evaluate(snapshots: [input], settings: .init(enabled: true),
                                                      state: state, now: r.at, maxReadingAge: 900)
            XCTAssertEqual(result.alerts.count, count)
        }
    }

    func testUnlimitedRetentionClearsPriorCutoff() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        await store.prune(retentionDays: 30, now: at(60 * 86400))
        await store.prune(retentionDays: 0, now: at(60 * 86400))
        await store.flushPendingWrites()
        await store.closeReadingJournal()
        // Recovery after a clock correction and a journal-only commit.
        let journal = ResetReadingJournal(history: file)
        journal.append([row((0,40,a), window: week, tool: .codex)])
        journal.closeDatabase()
        let recovered = await SubscriptionHistoryStore(fileURL: file).allSamples()
        XCTAssertEqual(recovered.first?.lastUsedPercent, 40)
    }
}

extension ResetDerivationTests {
    func testPendingObservationGapAcrossCheckpoint() async throws {
        try await checkPendingGap([(0,60,600000),(300,0,18000),(20000,65,650000),
                                   (300000,70,650000),(650300,1,1255100)])
    }

    func testPendingGapLookaheadStraddlesCut() async throws {
        // The 30-second follow-up cannot yet confirm the drop. Only
        // the post-cut observation reveals the crossed deadline.
        try await checkPendingGap([(0,60,600000),(100,40,600000),(300,0,18000),(330,41,650000),
                                   (300000,70,650000),(650300,1,1255100)])
    }

    private func checkPendingGap(_ values: [Observation]) async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        var store = SubscriptionHistoryStore(fileURL: file)
        let rows = values.map { row($0, window: week, tool: .codex) }
        for r in rows {
            await store.observe(quota(r, credits: []), now: r.at, retentionDays: 3650)
            await store.flushPendingWrites()
            if r.at == at(300000) {
                await store.closeReadingJournal()
                store = SubscriptionHistoryStore(fileURL: file)
            }
        }
        let batch = SubscriptionHistoryStore.derive(seed: nil, readings: rows, receipts: [])
        let actual = await store.allSamples()
        XCTAssertEqual(batch.first?.hasObservationGap, true)
        XCTAssertEqual(actual.first?.hasObservationGap, true)
        XCTAssertFalse(try XCTUnwrap(actual.first).isStableCycle)
        XCTAssertEqual(actual, batch)
    }
}

extension ResetDerivationTests {
    func testSameDeadlineReturnCutoff() {
        let prefix: [Observation] = [(0, 31, a), (300, 0, a), (600, 12, a), (5640, 31, a)]
        XCTAssertEqual(project(prefix + [(5700, 31, a)]).count, 1)
        XCTAssertEqual(project(prefix + [(5701, 31, a)]).count, 2)
        XCTAssertEqual(project(prefix + [(5700, 31, a), (5701, 36, a)]).count, 1)
    }

    func testDelayedSameDeadlineReturns() {
        for values in [[31,0,0,0,12,31,31,31], [31,0,14,31,31,31],
                       [31,0,0,0,0,0,0,0,0,0,0,12,31,31]] {
            let cycles = project(values.enumerated().map { ($0.offset * 300, Double($0.element), a) })
            XCTAssertEqual(cycles.count, 1, "\(values)")
        }
    }

    func testSameDeadlineReturnDurationAndPassThrough() {
        let prefix: [Observation] = [(0, 31, a), (300, 0, a), (600, 14, a), (900, 22, a), (1200, 29, a)]
        XCTAssertEqual(project(prefix + [(1259, 31, a)]).count, 2)
        XCTAssertEqual(project(prefix + [(1260, 31, a)]).count, 1)
        XCTAssertEqual(project(prefix + [(1260, 31, a), (1320, 36, a)]).count, 2)
    }

    func testSameDeadlineJitteredClimbAndReturns() {
        let cases: [([Double], Int)] = [
            ([31, 0, 9, 15, 22, 28, 30.5, 29.8, 33, 37, 41], 2),
            ([31, 0, 0, 12, 31, 31, 31], 1),
            ([31, 0, 14, 31, 30.6, 31.2, 30.9], 1)
        ]
        for (values, count) in cases {
            XCTAssertEqual(project(values.enumerated().map { ($0.offset * 300, $0.element, a) }).count,
                           count, "\(values)")
        }
    }

    private func checkRewind(_ prefix: [Observation], correction: Observation, window: Int = 604800,
                             removed: [Observation] = [], tool: ToolType = .antigravity,
                             advance: Int = 3 * 86400 + 14400) async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        // Move the checkpoint past the boundary, retaining its predecessor in the overlap.
        for value in prefix + removed + [(14400, 6, correction.2), (advance, 7, correction.2)] {
            let r = row(value, window: window, tool: tool)
            await store.observe(quota(r, credits: []), now: r.at, retentionDays: 3650)
            await store.flushPendingWrites()
        }
        let r = row(correction, window: window, tool: tool)
        await store.observe(quota(r, credits: []), now: r.at, retentionDays: 3650)
        let expected = project(prefix + [correction], window: window, tool: tool)
        XCTAssertEqual(expected.count, 2)
        let live = await store.allSamples()
        XCTAssertEqual(live, expected)
        let recovered = await SubscriptionHistoryStore(fileURL: file).allSamples()
        XCTAssertEqual(recovered, expected)
        await store.flushPendingWrites()
        let saved = await SubscriptionHistoryStore(fileURL: file).allSamples()
        XCTAssertEqual(saved, expected)
    }

    func testRewindPreservesCompactedPredecessorPeak() async throws {
        try await checkRewind([(-7200, 45, 0), (-300, 40, 0), (0, 0, week)],
                              correction: (3600, 2, week), tool: .codex, advance: 95 * 3600)
    }

    func testRewindRestoresCompactedPeakUnderRemovedConflict() async throws {
        try await checkRewind([(-7200, 45, 300), (0, 31, 300), (300, 0, b), (600, 1, b)],
                              correction: (900, 2, b), removed: [(5400, 95, 300)], advance: 95 * 3600)
    }

    func testRewindDropsPostCloseConflictPeak() async throws {
        try await checkRewind([(-300, 35, 300), (0, 31, 300), (300, 0, b), (600, 1, b)],
                              correction: (900, 2, b), removed: [(5400, 95, 300)])
    }

    func testRewindUndatedBoundary() async throws {
        try await checkRewind([(0, 70, 300), (300, 0, nil), (600, 0, nil)], correction: (9000, 0, nil))
    }

    func testRewindCorroboratedDip() async throws {
        try await checkRewind([(0, 31, a), (300, 0, a), (600, 31, a), (900, 31, a),
                               (1200, 0, b), (1800, 1, b), (2400, 2, b), (3000, 3, b),
                               (3600, 4, b), (4200, 5, b)], correction: (9000, 5, b))
    }

    func testRewindPausedSuccessor() async throws {
        try await checkRewind([(-24000, 70, -18000), (300, 1, 12000), (600, 2, 12000)],
                              correction: (9000, 3, 12000), window: 18000)
    }

    func testClockRewindKeepsRetainedPrefix() async throws {
        for correction in [9000, 14400] {
            let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
            let store = SubscriptionHistoryStore(fileURL: file)
            // The final read advances the 72-hour cut to 14400. The overlap
            // still contains the start of this open cycle.
            var values: [Observation] = [(0, 42, a), (3600, 44, a), (14400, 41, a),
                                         (21600, 50, a), (3 * 86400 + 14400, 60, a)]
            // At equality also exercise a frozen predecessor whose closing
            // observation supplies the first reading of the open cycle.
            if correction == 14400 { values.insert((-300, 90, 0), at: 0) }
            for value in values {
                let r = row(value, window: week, tool: .codex)
                await store.observe(quota(r, credits: []), now: r.at, retentionDays: 3650)
                await store.flushPendingWrites()
            }
            let r = row((correction, 41, a), window: week, tool: .codex)
            await store.observe(quota(r, credits: []), now: r.at, retentionDays: 3650)
            let live = await store.allSamples()
            XCTAssertEqual(live.compactMap(\.completedAt), correction == 14400 ? [at(0)] : [])
            XCTAssertEqual(live.last?.firstSeenAt, at(0))
            XCTAssertEqual(live.last?.observationCount, 3)
            XCTAssertEqual(live.last?.peakUsedPercent, 44)
            XCTAssertEqual(live.last?.lastSeenAt, r.at)
            let recovered = await SubscriptionHistoryStore(fileURL: file).allSamples()
            XCTAssertEqual(recovered, live)
            await store.flushPendingWrites()
            let saved = await SubscriptionHistoryStore(fileURL: file).allSamples()
            XCTAssertEqual(saved, live)
        }
    }

    func testClockRewindsPastCompactedSeed() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        for day in 0...10 {
            let r = row((day*86400,30,14*86400), window: 14*86400, tool: .codex)
            await store.observe(quota(r, credits: []), now: r.at, retentionDays: 3650)
            await store.flushPendingWrites()
        }
        let corrected = row((86400,45,14*86400), window: 14*86400, tool: .codex)
        await store.observe(quota(corrected, credits: []), now: corrected.at, retentionDays: 3650)
        let live = await store.allSamples()
        XCTAssertEqual(live.last?.lastSeenAt, corrected.at)
        XCTAssertEqual(live.last?.lastUsedPercent, 45)
        let crash = await SubscriptionHistoryStore(fileURL: file).allSamples()
        XCTAssertEqual(crash.last?.lastUsedPercent, 45)
        await store.flushPendingWrites()
        let reopened = SubscriptionHistoryStore(fileURL: file)
        let next = row((86700,46,14*86400), window: 14*86400, tool: .codex)
        await reopened.observe(quota(next, credits: []), now: next.at)
        let resumed = await reopened.allSamples()
        XCTAssertEqual(resumed.last?.lastUsedPercent, 46)
    }
}

extension ResetDerivationTests {
    func testRetentionWithinRecoveredTail() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        let day = 86400
        for i in 0...10 {
            let r = row((i*day, i < 8 ? 60 : 10, (i < 8 ? 8 : 16)*day), window: 8*day, tool: .codex)
            await store.observe(quota(r, credits: []), now: r.at, retentionDays: 30)
            await store.flushPendingWrites()
        }
        await store.prune(retentionDays: 30, now: at(39*day))
        await store.flushPendingWrites()
        let retained = await store.allSamples()
        XCTAssertEqual(retained.count, 1)
        XCTAssertEqual(retained.last?.firstSeenAt, at(8*day))
        let recovered = await SubscriptionHistoryStore(fileURL: file).allSamples()
        XCTAssertEqual(recovered, retained)
    }
}

extension ResetDerivationTests {
    func testSavedCorrectionInTruncatedJournalPreservesCycles() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        var prefix = [ResetReading]()
        for value: Observation in [(10000, 40, a), (0, 55, a), (a, 5, a + week), (a + 600, 10, a + week)] {
            let r = row(value, window: week, tool: .codex)
            await store.observe(quota(r, credits: []), now: r.at, retentionDays: 3650)
            await store.flushPendingWrites()
            if value.0 == 0 {
                let snapshot = ResetReadingJournal(history: file)
                snapshot.load()
                prefix = try XCTUnwrap(snapshot.rows[r.key])
                XCTAssertEqual(prefix.last?.clockCorrected, true)
                snapshot.closeDatabase()
            }
        }
        let saved = await store.allSamples()
        XCTAssertTrue(saved.contains(where: \.isCompleted))
        await store.closeReadingJournal()
        let copy = file.deletingLastPathComponent().appendingPathComponent("copy.json")
        try FileManager.default.copyItem(at: file, to: copy)
        let journal = ResetReadingJournal(history: copy)
        journal.append(prefix)
        journal.closeDatabase()
        let reopened = SubscriptionHistoryStore(fileURL: copy)
        let recovered = await reopened.allSamples()
        XCTAssertEqual(recovered, saved)
        let next = row((a + 900, 15, a + week), window: week, tool: .codex)
        await reopened.observe(quota(next, credits: []), now: next.at)
        let resumed = await reopened.allSamples()
        XCTAssertEqual(resumed.filter(\.isCompleted), saved.filter(\.isCompleted))
        XCTAssertEqual(resumed.last?.lastSeenAt, next.at)
    }

    func testUnflushedCorrectionRespectsRetentionAndExpiredLane() async throws {
        let day = 86400
        for correctedDay in [9, 7] {
            let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
            let store = SubscriptionHistoryStore(fileURL: file)
            for i in 0...10 {
                let r = row((i * day, i < 8 ? 60 : 10, (i < 8 ? 8 : 16) * day), window: 8 * day, tool: .codex)
                await store.observe(quota(r, credits: []), now: r.at, retentionDays: 30)
            }
            await store.prune(retentionDays: 30, now: at(39 * day))
            await store.flushPendingWrites()
            await store.closeReadingJournal()
            let journal = ResetReadingJournal(history: file)
            journal.append([row((correctedDay * day + 300, 25, 16 * day), window: 8 * day, tool: .codex)])
            journal.closeDatabase()
            let recovered = await SubscriptionHistoryStore(fileURL: file).allSamples()
            XCTAssertEqual(recovered.map(\.lastSeenAt), [at(correctedDay == 9 ? 9 * day + 300 : 10 * day)])
        }
    }
}

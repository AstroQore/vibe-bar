import XCTest
@testable import VibeBarCore

final class ResetRecoveryTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private let week = 604_800
    private let account = "synthetic-reset-account"
    private let bucket = "gemini_weekly"

    private func at(_ offset: Int) -> Date { base.addingTimeInterval(Double(offset)) }

    private func observe(_ store: SubscriptionHistoryStore, _ offset: Int, _ used: Double, _ deadline: Int?,
                         tool: ToolType = .antigravity, credits: ResetCredits? = nil, seconds: Int? = nil) async {
        let value = QuotaBucket(id: bucket, title: "Weekly", shortLabel: "Weekly", usedPercent: used,
                               resetAt: deadline.map(at), rawWindowSeconds: seconds ?? week)
        let quota = AccountQuota(accountId: account, tool: tool, buckets: [value],
                                 queriedAt: at(offset), resetCredits: credits)
        await store.observe(quota, now: at(offset), retentionDays: 3_650)
    }

    func testRepairLeavesNewerPrimaryUntouchedWithReadableBackup() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let backup = file.appendingPathExtension("bak")
        let valid = Data(#"{"schemaVersion":2,"legacyTimelineImported":true,"samples":[]}"#.utf8)
        try valid.write(to: backup)
        let bytes = Data(#"{"schemaVersion":999,"samples":[]}"#.utf8)
        try bytes.write(to: file)
        let store = SubscriptionHistoryStore(fileURL: file)
        await store.importLegacyTimeline([], retentionDays: 3_650)
        await observe(store, 0, 30, week)
        await observe(store, 3_600, 0, week + 3_600)
        await store.flushPendingWrites()
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try Data(contentsOf: backup), valid)
    }
    func testOneCachedOldReadingDoesNotRevokeOrPolluteSuccessor() async throws {
        let old = week - 40_000
        let store = SubscriptionHistoryStore(fileURL: try makeTemporaryVibeBarHome().appendingPathComponent("history.json"))
        for (time, used, end) in [(-60, 97.0, old), (0, 0, week), (300, 1, week),
                                  (1_500, 8, week), (1_800, 97, old), (2_100, 9, week)] {
            await observe(store, time, used, end, tool: .codex)
        }
        let samples = await store.allSamples()
        XCTAssertEqual(samples.filter(\.isCompleted).map(\.completedAt), [at(0)])
        XCTAssertEqual(samples.last?.peakUsedPercent, 9)
    }

    func testSameDeadlineRedemptionSurvivesNormalUsageRecovery() async throws {
        let store = SubscriptionHistoryStore(fileURL: try makeTemporaryVibeBarHome().appendingPathComponent("history.json"))
        let credit = ResetCreditEvent(id: "synthetic", occurredAt: at(300))
        await observe(store, 0, 10, 18_000, tool: .claude, seconds: 18_000)
        await observe(store, 300, 0, 18_000, tool: .claude,
                      credits: ResetCredits(availableCount: 0, redemptions: [credit]), seconds: 18_000)
        await observe(store, 600, 1, 18_000, tool: .claude, seconds: 18_000)
        await observe(store, 900, 9.2, 18_000, tool: .claude, seconds: 18_000)
        let samples = await store.allSamples()
        XCTAssertEqual(samples.first?.creditRedemptionDate, at(300))
        XCTAssertEqual(samples.last?.peakUsedPercent, 9.2)
    }

    func testLateInventoryAndBouncedInventoryKeepRedemption() async throws {
        let token = ResetCreditToken(id: "synthetic", remaining: 1, expiresAt: at(week))
        let available = ResetCredits(availableCount: 1, tokens: [token])
        let spent = ResetCredits(availableCount: 0, tokens: [])
        for bounce in [false, true] {
            let store = SubscriptionHistoryStore(fileURL: try makeTemporaryVibeBarHome().appendingPathComponent("history.json"))
            let end = week - 40_000
            await observe(store, 0, 75, end, tool: .claude, credits: available)
            await observe(store, 300, 20, end, tool: .claude, credits: bounce ? spent : available)
            if bounce {
                await observe(store, 600, 75, end, tool: .claude, credits: available)
                await observe(store, 900, 20, end, tool: .claude, credits: spent)
            }
            await observe(store, bounce ? 1_200 : 600, 21, end, tool: .claude, credits: spent)
            let samples = await store.allSamples()
            XCTAssertEqual(samples.first?.creditRedemptionDate, at(bounce ? 300 : 600))
            XCTAssertEqual(samples.first?.completedAt, at(300))
        }
    }

    func testMigrationCorroboratesLegacyAndKeepsRepeatsOutOfSuccessorPeak() async throws {
        for (tool, peak, credited, repeats, successorCount) in [
            (ToolType.antigravity, 31.0, false, true, 300),
            (.codex, 97, false, true, 300), (.codex, 97, true, true, 300),
            (.codex, 97, false, false, 300), (.codex, 97, false, false, 1)
        ] {
            let dir = try makeTemporaryVibeBarHome()
            let file = dir.appendingPathComponent("history.json")
            let old = week - 50_000
            let repeatTime = credited ? 480 : 600
            func closed(_ start: Int, _ end: Int, count: Int, credit: Date? = nil) -> SubscriptionWindowSample {
                SubscriptionWindowSample(accountId: account, tool: tool, bucketId: bucket, windowEnd: at(end),
                    rawWindowSeconds: week, peakUsedPercent: peak, lastUsedPercent: peak, observationCount: count,
                    firstSeenAt: at(start), lastSeenAt: at(end - 10), completedAt: at(end),
                    completionReason: .refillDetected, resetKind: .earlyClockRestarted,
                    resetDetails: .init(previousResetAt: at(old), nextResetAt: at(week + end),
                        previousUsedPercent: peak, nextUsedPercent: 0, observedAfter: at(end - 10), observedBefore: at(end)),
                    creditResetAt: credit)
            }
            let nextStart = repeats ? repeatTime : 0
            let next = SubscriptionWindowSample(accountId: account, tool: tool, bucketId: bucket,
                windowEnd: at(week + nextStart), rawWindowSeconds: week, peakUsedPercent: 4, lastUsedPercent: 4,
                observationCount: successorCount, firstSeenAt: at(nextStart),
                lastSeenAt: at(nextStart + (successorCount > 1 ? 3_600 : 0)))
            var rows = [closed(-3_600, 0, count: 25, credit: credited ? at(-5) : nil)]
            if repeats { rows.append(closed(0, repeatTime, count: 3)) }
            rows.append(next)
            let json = try String(decoding: JSONEncoder().encode(rows), as: UTF8.self)
            try Data("{\"schemaVersion\":2,\"legacyTimelineImported\":true,\"samples\":\(json)}".utf8).write(to: file)
            let store = SubscriptionHistoryStore(fileURL: file)
            let points = [repeatTime, repeatTime + 3600].map { t in
                FillTimelinePoint(accountId: account, tool: tool, bucketId: bucket, slotStart: at(t),
                    usedPercent: 0, sampledAt: at(t), resetAt: at(week + repeatTime), rawWindowSeconds: week)
            }
            await store.importLegacyTimeline(repeats ? points : [], retentionDays: 3_650)
            let samples = await store.allSamples()
            XCTAssertEqual(samples.count, 2)
            XCTAssertEqual(samples.first?.observationCount, repeats ? 28 : 25)
            XCTAssertEqual(samples.first?.hasEarlyResetMarker, !credited && successorCount > 1)
            XCTAssertEqual(samples.last?.peakUsedPercent, 4)
        }
    }

    func testReadableCorruptionRecoversAndPersistsWithQuarantine() async throws {
        let dir = try makeTemporaryVibeBarHome()
        let file = dir.appendingPathComponent("history.json")
        let valid = Data(#"{"schemaVersion":2,"legacyTimelineImported":true,"samples":[]}"#.utf8)
        let bad = Data("synthetic corrupt history".utf8)
        try valid.write(to: file.appendingPathExtension("bak"))
        try bad.write(to: file)
        let store = SubscriptionHistoryStore(fileURL: file)
        await observe(store, 0, 30, week)
        await store.flushPendingWrites()
        let reopened = SubscriptionHistoryStore(fileURL: file)
        let samples = await reopened.allSamples()
        XCTAssertEqual(samples.first?.peakUsedPercent, 30)
        let copies = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        let quarantined = try XCTUnwrap(copies.first { $0.lastPathComponent.hasPrefix("history.json.bad-") })
        XCTAssertEqual(try Data(contentsOf: quarantined), bad)
    }


    func testRepeatedTargetKeepsFirstWithTimelineAndScheduledFragments() async throws {
        for kind in [SubscriptionWindowSample.ResetKind.earlyClockRestarted, .onSchedule] {
            let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
            let old = week - 212400
            func closed(_ t: Int, _ before: Double, _ after: Double) -> SubscriptionWindowSample {
                let drift = t == 0 ? 0.0 : 0.3
                return SubscriptionWindowSample(accountId: account, tool: .antigravity, bucketId: bucket,
                    windowEnd: at(t), rawWindowSeconds: week, peakUsedPercent: before, lastUsedPercent: before,
                    observationCount: t == 0 ? 300 : 2, firstSeenAt: at(t == 0 ? -3600 : 300),
                    lastSeenAt: at(t - 10), completedAt: at(t), completionReason: .refillDetected, resetKind: kind,
                    resetDetails: .init(previousResetAt: at(old), nextResetAt: at(week).addingTimeInterval(drift),
                        previousUsedPercent: before, nextUsedPercent: after, observedAfter: at(t-10), observedBefore: at(t)))
            }
            let next = SubscriptionWindowSample(accountId: account, tool: .antigravity, bucketId: bucket,
                windowEnd: at(week), rawWindowSeconds: week, peakUsedPercent: 4, lastUsedPercent: 4,
                observationCount: 500, firstSeenAt: at(600), lastSeenAt: at(250000))
            let rows = [closed(0,6.95,0.29), closed(600,6.93,0.32), next]
            let json = String(decoding: try JSONEncoder().encode(rows), as: UTF8.self)
            try Data("{\"schemaVersion\":2,\"legacyTimelineImported\":true,\"samples\":\(json)}".utf8).write(to: file)
            let points = [600,4200].map { t in
                FillTimelinePoint(accountId: account, tool: .antigravity, bucketId: bucket, slotStart: at(t),
                    usedPercent: 0.32, sampledAt: at(t), resetAt: at(week), rawWindowSeconds: week)
            }
            var saved: Data?
            for _ in 0..<2 {
                let store = SubscriptionHistoryStore(fileURL: file)
                await store.importLegacyTimeline(points, retentionDays: 3650)
                let result = await store.allSamples()
                XCTAssertEqual(result.filter(\.isStableCycle).map(\.completedAt), [at(0)])
                XCTAssertEqual(result.count,2)
                XCTAssertEqual(result.first?.observationCount,302)
                XCTAssertEqual(result.last?.peakUsedPercent,4)
                if let confirmed = result.first?.resetConfirmedAt { XCTAssertLessThanOrEqual(confirmed,at(4200)) }
                let bytes = try Data(contentsOf: file)
                if let saved { XCTAssertEqual(bytes, saved) }
                saved = bytes
            }
        }
    }
}

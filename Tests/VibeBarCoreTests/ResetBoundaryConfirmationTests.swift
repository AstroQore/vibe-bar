import XCTest
@testable import VibeBarCore

final class ResetBoundaryConfirmationTests: XCTestCase {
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

    func testAntigravityAlternatingWeeklyResetProducesOnlyOneBoundary() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        let old = week - 10_000
        await observe(store, -300, 32.2, old)
        for (offset, used, end) in [(0, 0.0, week), (300, 32.2, old), (600, 0.0, week + 600),
                                     (900, 32.2, old), (1_800, 0.0, week + 1_800)] {
            await observe(store, offset, used, end)
            let cycles = await store.allSamples()
            XCTAssertEqual(cycles.count, 1, "still open at \(offset)")
        }
        await observe(store, 2_100, 0, week + 2_100)
        let cycles = await store.allSamples()
        let closed = try XCTUnwrap(cycles.first(where: \.isCompleted))
        XCTAssertEqual(cycles.count, 2)
        XCTAssertEqual(closed.completedAt, at(1_800))
        XCTAssertEqual(closed.resetConfirmedAt, at(2_100))
        XCTAssertEqual(closed.observationCount, 5)
        XCTAssertEqual(closed.peakUsedPercent, 32.2)
        XCTAssertTrue(closed.hasEarlyResetMarker)
    }

    func testPendingSurvivesRestartAndRequiresSixtySeconds() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let old = week - 40_000
        let original = SubscriptionHistoryStore(fileURL: file)
        await observe(original, 0, 44, old, tool: .codex)
        await observe(original, 300, 1, week + 300, tool: .codex)
        let reopened = SubscriptionHistoryStore(fileURL: file)
        await observe(reopened, 359, 1, week + 300, tool: .codex)
        let before = await reopened.allSamples()
        XCTAssertEqual(before.count, 1)
        XCTAssertEqual(before.first?.lastUsedPercent, 44)
        await observe(reopened, 360, 2, week + 300, tool: .codex)
        let samples = await reopened.allSamples()
        XCTAssertEqual(samples.count, 2)
        XCTAssertEqual(samples.first?.completedAt, at(300))
        XCTAssertEqual(samples.first?.resetConfirmedAt, at(360))
        XCTAssertEqual(samples.last?.observationCount, 3)
    }

    func testRollbackAfterConfirmationMergesBothCyclesAcrossRestart() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let old = week - 40_000
        let original = SubscriptionHistoryStore(fileURL: file)
        await observe(original, 0, 40, old)
        await observe(original, 300, 0, week + 300)
        await observe(original, 600, 0, week + 600)
        let reopened = SubscriptionHistoryStore(fileURL: file)
        await observe(reopened, 900, 39, old - 100)
        let stillConfirmed = await reopened.allSamples()
        XCTAssertEqual(stillConfirmed.count, 2)
        let resumed = SubscriptionHistoryStore(fileURL: file)
        await observe(resumed, 960, 39, old - 100)
        let reverted = await resumed.allSamples()
        XCTAssertEqual(reverted.count, 1)
        XCTAssertEqual(reverted.first?.windowEnd, at(old))
        XCTAssertEqual(reverted.first?.observationCount, 5)
        XCTAssertEqual(reverted.first?.peakUsedPercent, 40)
        XCTAssertEqual(reverted.first?.lastUsedPercent, 39)
        XCTAssertEqual(reverted.first?.isCompleted, false)
    }

    func testIdleSlidingReanchorsOnFirstUseAndIgnoresDeadlineNoise() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        await observe(store, 0, 0, week)
        await observe(store, 600, 0, week + 600)
        await observe(store, 1_200, 0, nil)
        await observe(store, 1_800, 10, week + 690)
        await observe(store, 2_400, 12, week + 780)
        await observe(store, 3_000, 14, week - 15_000)
        let cycles = await store.allSamples()
        XCTAssertEqual(cycles.count, 1)
        XCTAssertEqual(cycles.first?.windowEnd, at(week + 690))
        XCTAssertEqual(cycles.first?.observationCount, 6)
    }

    func testScheduledResetWithHigherUsageAndOfflineGap() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        await observe(store, 0, 20, week)
        await observe(store, week, 35, 2 * week)
        let late = 4 * week + 300
        await observe(store, late, 45, 5 * week)
        let completed = await store.allSamples().filter(\.isCompleted)
        XCTAssertEqual(completed.map(\.completedAt), [at(week), at(2 * week)])
        XCTAssertEqual(completed.map(\.resetKind), [.onSchedule, .onSchedule])
        XCTAssertEqual(completed.map(\.hasObservationGap), [nil, true])
        XCTAssertFalse(completed.contains(where: \.hasEarlyResetMarker))
        XCTAssertNil(completed.last?.intervalSeconds)
    }

    func testRedeemedGrantIsUsedOnlyOnceEvenIfInventoryBounces() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        let token = ResetCreditToken(id: "synthetic", remaining: 1, expiresAt: at(week))
        let available = ResetCredits(availableCount: 1, tokens: [token])
        let spent = ResetCredits(availableCount: 0, tokens: [])
        let deadline = week - 10_000
        await observe(store, 0, 45, deadline, tool: .claude, credits: available)
        await observe(store, 300, 0, deadline, tool: .claude, credits: spent)
        let pending = await store.allSamples()
        XCTAssertEqual(pending.count, 1)
        await observe(store, 360, 1, deadline, tool: .claude, credits: spent)
        await observe(store, 3_600, 60, deadline, tool: .claude, credits: available)
        // A small drop needs a credit. The repeated inventory edge
        // must not make the already-consumed credit eligible again.
        await observe(store, 3_900, 55, deadline, tool: .claude, credits: spent)
        await observe(store, 4_000, 55, deadline, tool: .claude, credits: spent)
        let completed = await store.allSamples().filter(\.isCompleted)
        XCTAssertEqual(completed.count, 1)
        XCTAssertEqual(completed.first?.creditRedemptionDate, at(300))
        XCTAssertEqual(completed.first?.creditRedemptionInferred, true)
        XCTAssertFalse(completed.contains(where: \.hasEarlyResetMarker))
        let redemptions = await store.allRedemptions()
        XCTAssertEqual(redemptions.count, 1)
    }

    func testRepairKeepsFirstBoundaryAndMergesRepeatedAndTinyFragments() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        func fragment(_ first: Int, _ end: Int, _ used: Double, _ old: Int, _ next: Int,
                      count: Int, kind: SubscriptionWindowSample.ResetKind = .earlyClockRestarted,
                      credit: Date? = nil) -> SubscriptionWindowSample {
            SubscriptionWindowSample(accountId: account, tool: .codex, bucketId: bucket,
                windowEnd: at(end), rawWindowSeconds: week, peakUsedPercent: used,
                lastUsedPercent: used, observationCount: count, firstSeenAt: at(first),
                lastSeenAt: at(end - 20), completedAt: at(end), completionReason: .refillDetected,
                resetKind: kind, intervalSeconds: 10,
                resetDetails: QuotaResetDetails(previousResetAt: at(old), nextResetAt: at(next),
                    previousUsedPercent: used, nextUsedPercent: 0, observedAfter: at(end - 20), observedBefore: at(end)),
                creditResetAt: credit)
        }
        let old = week - 50_000
        let first = fragment(-3_600, 0, 32.2, old, week, count: 25)
        let second = fragment(0, 600, 32.3, old + 40, week + 600, count: 2)
        let third = fragment(600, 1_200, 32.2, old + 500, week + 1_200, count: 3)
        let tiny = fragment(1_200, 1_800, 0.8, week, week + 90, count: 6, kind: .earlyClockUnchanged)
        let credit = fragment(1_800, 2_400, 32.2, old, week + 2_400, count: 2, credit: at(2_395))
        let scheduled = fragment(2_400, week, 0, week, 2 * week, count: 3, kind: .onSchedule)
        let rows = try String(decoding: JSONEncoder().encode([first, second, third, tiny, credit, scheduled]), as: UTF8.self)
        try Data(("""
        {"schemaVersion":2,"legacyTimelineImported":true,"resetSignalRepairVersion":1,\
        "promotedProviderBackfillVersion":1,"samples":\(rows)}
        """).utf8).write(to: file)
        let store = SubscriptionHistoryStore(fileURL: file)
        await store.importLegacyTimeline([], retentionDays: 3_650)
        let repaired = await store.allSamples()
        XCTAssertEqual(repaired.map(\.completedAt), [at(0), at(2_400), at(week)])
        XCTAssertEqual(repaired.map(\.observationCount), [30, 8, 3])
        XCTAssertEqual(repaired[0].peakUsedPercent, 32.3)
        XCTAssertEqual(repaired[1].peakUsedPercent, 32.2)
        XCTAssertEqual(repaired[1].firstSeenAt, at(1_200))
        XCTAssertEqual(repaired[1].intervalSeconds, 2_400)
        XCTAssertEqual(repaired[1].creditRedemptionDate, at(2_395))
        let persisted = try Data(contentsOf: file)
        let reopened = SubscriptionHistoryStore(fileURL: file)
        await reopened.importLegacyTimeline([], retentionDays: 3_650)
        let loaded = await reopened.allSamples()
        XCTAssertEqual(loaded, repaired)
        XCTAssertEqual(try Data(contentsOf: file), persisted)
    }

    @MainActor
    func testPendingDeadlineDoesNotRebaseAlertsOrCapacity() async throws {
        let home = try makeTemporaryVibeBarHome()
        let root = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let store = SubscriptionHistoryStore(fileURL: root.appendingPathComponent("subscription_history.json"))
        let previous = week - 50_000
        await observe(store, 0, 44, previous)
        await observe(store, 600, 0, week + 600)
        let service = try makeQuotaService(adapters: [:], mockProvider: { false }, homeDirectory: home)
        await service.finishPersistence()
        let raw = QuotaBucket(id: bucket, title: "Weekly", shortLabel: "Weekly", usedPercent: 0,
                              resetAt: at(week + 600), rawWindowSeconds: week)
        let quota = AccountQuota(accountId: account, tool: .antigravity, buckets: [raw], queriedAt: at(600))
        let alertBucket = try XCTUnwrap(service.bucketsForQuotaAlerts(quota).first)
        XCTAssertEqual(alertBucket.resetAt, at(previous))
        XCTAssertEqual(alertBucket.usedPercent, 44)
        XCTAssertEqual(service.capacityCountingStart(for: quota, bucket: raw, windowStart: at(600)),
                       .refillTimeUnknown)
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
    func testMovedDeadlineConfirmsAfterSleepRestartOrRapidUse() async throws {
        for (previous, first, next) in [(97.0, 0.0, 6.0), (97, 0, 12), (97, 12, 13),
                                        (44, 0, 10), (44, 0, 50)] {
            let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
            let old = week - 40_000
            let store = SubscriptionHistoryStore(fileURL: file)
            await observe(store, 0, previous, old, tool: .codex)
            await observe(store, 60, first, week + 60, tool: .codex)
            let reopened = SubscriptionHistoryStore(fileURL: file)
            await observe(reopened, 660, next, week + 60, tool: .codex)
            let samples = await reopened.allSamples()
            XCTAssertEqual(samples.filter(\.isCompleted).map(\.completedAt), [at(60)])
            XCTAssertEqual(samples.last?.peakUsedPercent, max(first, next))
        }
    }

    func testTwoPartialResetsDoNotCloseAtSupersededDeadline() async throws {
        let store = SubscriptionHistoryStore(fileURL: try makeTemporaryVibeBarHome().appendingPathComponent("history.json"))
        let old = week - 300_000
        let twoDays = 172_800
        for (time, used, end) in [(0, 83.0, old), (300, 63, old + twoDays),
                                  (600, 63, old + twoDays), (900, 38, old + 2 * twoDays),
                                  (1_200, 39, old + 2 * twoDays), (old - 60, 50, old + 2 * twoDays),
                                  (old + 60, 50, old + 2 * twoDays)] {
            await observe(store, time, used, end, tool: .codex)
        }
        let samples = await store.allSamples()
        XCTAssertEqual(samples.filter(\.isCompleted).map(\.completedAt), [at(300), at(900)])
        XCTAssertEqual(samples.filter(\.hasEarlyResetMarker).count, 2)
        XCTAssertEqual(samples.last?.windowEnd, at(old + 2 * twoDays))
    }

    func testCreditSurvivesFlipAndConfirmsPartialRedemption() async throws {
        for (previous, first, next, changedClock, flip) in [(97.0, 0.0, 1.0, true, true),
                (75, 20, 21, false, true), (83, 63, 64, false, false)] {
            let store = SubscriptionHistoryStore(fileURL: try makeTemporaryVibeBarHome().appendingPathComponent("history.json"))
            let old = week - 40_000
            let end = changedClock ? week + 60 : old
            let credit = ResetCreditEvent(id: "synthetic", occurredAt: at(0))
            await observe(store, 0, previous, old, tool: .claude)
            await observe(store, 60, first, end, tool: .claude,
                          credits: ResetCredits(availableCount: 0, redemptions: [credit]))
            if flip {
                await observe(store, 360, previous, old, tool: .claude)
                await observe(store, 660, first, end, tool: .claude)
            }
            await observe(store, 960, next, end, tool: .claude)
            let samples = await store.allSamples()
            XCTAssertEqual(samples.filter(\.isCompleted).count, 1)
            XCTAssertEqual(samples.first?.creditRedemptionDate, at(0))
        }
    }

    func testIdleFirstUseAnchorsAndOnlyClosesOnce() async throws {
        let store = SubscriptionHistoryStore(fileURL: try makeTemporaryVibeBarHome().appendingPathComponent("history.json"))
        await observe(store, 0, 0, week)
        await observe(store, 600, 1, week + 480)
        await observe(store, week + 180, 60, week + 480)
        await observe(store, week + 780, 0, 2 * week + 780)
        let samples = await store.allSamples()
        XCTAssertEqual(samples.filter(\.isCompleted).map(\.completedAt), [at(week + 780)])
        XCTAssertEqual(samples.first?.peakUsedPercent, 60)
    }

    func testUsedWindowClosesOnMissingDeadlineOrTwentyMinuteEarlyZero() async throws {
        let duration = 18_000
        for (reset, deadline) in [(duration + 60, nil), (duration - 1_200, duration - 1_200 + duration)] {
            let store = SubscriptionHistoryStore(fileURL: try makeTemporaryVibeBarHome().appendingPathComponent("history.json"))
            await observe(store, 0, 97, duration, tool: .codex, seconds: duration)
            await observe(store, reset, 0, deadline, tool: .codex, seconds: duration)
            await observe(store, reset + 300, 0, reset + 300 + duration, tool: .codex, seconds: duration)
            let samples = await store.allSamples()
            XCTAssertEqual(samples.filter(\.isCompleted).map(\.completedAt), [at(reset)])
            XCTAssertEqual(samples.first?.resetKind, .onSchedule)
            XCTAssertEqual(samples.last?.peakUsedPercent, 0)
        }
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
            XCTAssertEqual(samples.first?.completedAt, at(bounce ? 900 : 300))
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
            await store.importLegacyTimeline([], retentionDays: 3_650)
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

    @MainActor
    func testAcceptedDeadlineDriftAndConfirmedAlertsUseCurrentWindow() async throws {
        let home = try makeTemporaryVibeBarHome()
        let root = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let file = root.appendingPathComponent("subscription_history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        let old = week - 30_000
        await observe(store, 0, 44, old, tool: .codex)
        await observe(store, 300, 45, old + 180, tool: .codex)
        await store.flushPendingWrites()
        func snapshot(_ used: Double, _ end: Int, _ time: Int) -> AccountQuota {
            let raw = QuotaBucket(id: bucket, title: "Weekly", shortLabel: "Weekly", usedPercent: used,
                                  resetAt: at(end), rawWindowSeconds: week)
            return AccountQuota(accountId: account, tool: .codex, buckets: [raw], queriedAt: at(time))
        }
        let drift = snapshot(45, old + 180, 300)
        let initialService = try makeQuotaService(adapters: [:], mockProvider: { false }, homeDirectory: home)
        await initialService.finishPersistence()
        XCTAssertEqual(initialService.bucketsForQuotaAlerts(drift).first?.resetAt, at(old + 180))
        XCTAssertNotEqual(initialService.capacityCountingStart(for: drift, bucket: drift.buckets[0], windowStart: at(0)),
                          .refillTimeUnknown)

        await observe(store, 600, 0, week + 600, tool: .codex)
        await observe(store, 900, 2, week + 600, tool: .codex)
        let service = try makeQuotaService(adapters: [:], mockProvider: { false }, homeDirectory: home)
        await service.finishPersistence()
        let confirmed = snapshot(2, week + 600, 900)
        XCTAssertEqual(service.bucketsForQuotaAlerts(confirmed).first?.resetAt, at(week + 600))
        XCTAssertEqual(service.bucketsForQuotaAlerts(confirmed).first?.usedPercent, 2)
    }

    func testAdjacentPartialResetsWaitForTheFinalAnchor() async throws {
        let store = SubscriptionHistoryStore(fileURL: try makeTemporaryVibeBarHome().appendingPathComponent("history.json"))
        let old = week - 300_000
        let twoDays = 172_800
        await observe(store, 0, 83, old, tool: .codex)
        await observe(store, 300, 63, old + twoDays, tool: .codex)
        await observe(store, 600, 38, old + 2 * twoDays, tool: .codex)
        let pending = await store.allSamples()
        XCTAssertEqual(pending.count, 1)
        await observe(store, 900, 50, old + 2 * twoDays, tool: .codex)
        await observe(store, old + 60, 50, old + 2 * twoDays, tool: .codex)
        let samples = await store.allSamples()
        XCTAssertEqual(samples.filter(\.isCompleted).map(\.completedAt), [at(300), at(600)])
        XCTAssertEqual(samples.map(\.peakUsedPercent), [83, 63, 50])
    }

    func testDiscardedPartialResetReanchorsAndDoesNotCreateScheduledReset() async throws {
        let store = SubscriptionHistoryStore(fileURL: try makeTemporaryVibeBarHome().appendingPathComponent("history.json"))
        let old = week - 300_000
        let later = old + 172_800
        await observe(store, 0, 83, old, tool: .codex)
        await observe(store, 300, 63, later, tool: .codex)
        await observe(store, 600, 70, later + 600, tool: .codex)
        await observe(store, old + 60, 71, later + 600, tool: .codex)
        let samples = await store.allSamples()
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.first?.windowEnd, at(later + 600))
        XCTAssertEqual(samples.first?.lastUsedPercent, 71)
    }

    func testSameClockDecisiveDropsApplyProviderThreshold() async throws {
        for (old, new, expected) in [(20.0, 0.5, true), (31, 11, true), (31, 12, false), (15, 0.6, false)] {
            let store = SubscriptionHistoryStore(fileURL: try makeTemporaryVibeBarHome().appendingPathComponent("history.json"))
            await observe(store, 0, old, week)
            await observe(store, 300, new, week)
            await observe(store, 600, new + 0.2, week)
            let samples = await store.allSamples()
            XCTAssertEqual(samples.first?.hasEarlyResetMarker, expected)
        }
    }

    func testIntermediateDeadlineOrMissingDeadlineDoesNotDiscardCandidate() async throws {
        for intermediate in [nil, week + 600, week - 40_000] as [Int?] {
            let store = SubscriptionHistoryStore(fileURL: try makeTemporaryVibeBarHome().appendingPathComponent("history.json"))
            await observe(store, 0, 97, week - 40_000, tool: .codex)
            await observe(store, 60, 0, week + 60, tool: .codex)
            await observe(store, 120, 6, intermediate, tool: .codex)
            await observe(store, 180, 12, week + 60, tool: .codex)
            let samples = await store.allSamples()
            XCTAssertEqual(samples.filter(\.isCompleted).map(\.completedAt), [at(60)])
            XCTAssertEqual(samples.last?.peakUsedPercent, 12)
        }
    }

    func testRevokedRedemptionReusesOriginalReceiptAcrossRestart() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let store = SubscriptionHistoryStore(fileURL: file)
        let old = week - 40_000
        let credit = ResetCreditEvent(id: "synthetic", occurredAt: at(30), inferred: true, observedAfter: at(0))
        await observe(store, 0, 97, old, tool: .claude)
        await observe(store, 60, 0, week + 60, tool: .claude,
                      credits: ResetCredits(availableCount: 0, redemptions: [credit]))
        await observe(store, 120, 2, week + 60, tool: .claude)
        await observe(store, 180, 97, old, tool: .claude)
        await observe(store, 240, 97, old, tool: .claude)
        let reverted = await store.allSamples()
        XCTAssertEqual(reverted.count, 1)
        let resumed = SubscriptionHistoryStore(fileURL: file)
        await observe(resumed, 300, 12, week + 300, tool: .claude)
        await observe(resumed, 360, 15, week + 300, tool: .claude)
        let samples = await resumed.allSamples()
        XCTAssertEqual(samples.first?.creditRedemptionDate, at(30))
        XCTAssertEqual(samples.first?.creditRedemptionInferred, true)
        let receipts = await resumed.allRedemptions()
        XCTAssertEqual(receipts.map(\.credit), [credit])
    }

    func testCorroboratedLegacyPartialResetSetsCapacityBaseline() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let old = 300_000
        let next = old + 172_800
        let partial = SubscriptionWindowSample(accountId: account, tool: .codex, bucketId: bucket,
            windowEnd: at(0), rawWindowSeconds: week, peakUsedPercent: 83, lastUsedPercent: 83,
            firstSeenAt: at(-3_600), lastSeenAt: at(-60), completedAt: at(0),
            completionReason: .refillDetected, resetKind: .earlyUnclear,
            resetDetails: .init(previousResetAt: at(old), nextResetAt: at(next),
                previousUsedPercent: 83, nextUsedPercent: 63, observedAfter: at(-60), observedBefore: at(0)))
        let successor = SubscriptionWindowSample(accountId: account, tool: .codex, bucketId: bucket,
            windowEnd: at(next), rawWindowSeconds: week, peakUsedPercent: 71, lastUsedPercent: 71,
            observationCount: 300, firstSeenAt: at(0), lastSeenAt: at(3_600))
        let rows = try String(decoding: JSONEncoder().encode([partial, successor]), as: UTF8.self)
        try Data("{\"schemaVersion\":2,\"legacyTimelineImported\":true,\"samples\":\(rows)}".utf8).write(to: file)
        let store = SubscriptionHistoryStore(fileURL: file)
        await store.importLegacyTimeline([], retentionDays: 3_650)
        let samples = await store.allSamples()
        XCTAssertEqual(samples.first?.resetConfirmedAt, at(3_600))
        XCTAssertEqual(QuotaCapacityEstimator.countingStart(accountId: account, bucketId: bucket,
            windowStart: at(next - week), now: at(3_600), observations: [], cycles: samples),
            .from(at(0), baselineUsedPercent: 63))
    }

    func testSleepAcrossScheduledResetWithNonzeroUsage() async throws {
        let store = SubscriptionHistoryStore(fileURL: try makeTemporaryVibeBarHome().appendingPathComponent("history.json"))
        await observe(store, 0, 97, week, tool: .codex)
        await observe(store, week + 1_800, 12, 2 * week, tool: .codex)
        let samples = await store.allSamples()
        XCTAssertEqual(samples.first?.resetKind, .onSchedule)
        XCTAssertEqual(samples.last?.peakUsedPercent, 12)
        XCTAssertEqual(samples.last?.windowEnd, at(2 * week))
    }

}

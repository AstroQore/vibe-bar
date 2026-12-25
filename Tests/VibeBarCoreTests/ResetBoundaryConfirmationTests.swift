import XCTest
@testable import VibeBarCore

final class ResetBoundaryConfirmationTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private let week = 604_800
    private let account = "synthetic-reset-account"
    private let bucket = "gemini_weekly"

    private func at(_ offset: Int) -> Date { base.addingTimeInterval(Double(offset)) }

    private func observe(_ store: SubscriptionHistoryStore, _ offset: Int, _ used: Double, _ deadline: Int?,
                         tool: ToolType = .antigravity, credits: ResetCredits? = nil) async {
        let value = QuotaBucket(id: bucket, title: "Weekly", shortLabel: "Weekly", usedPercent: used,
                               resetAt: deadline.map(at), rawWindowSeconds: week)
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
        let reverted = await reopened.allSamples()
        XCTAssertEqual(reverted.count, 1)
        XCTAssertEqual(reverted.first?.windowEnd, at(old))
        XCTAssertEqual(reverted.first?.observationCount, 4)
        XCTAssertEqual(reverted.first?.peakUsedPercent, 40)
        XCTAssertEqual(reverted.first?.lastUsedPercent, 39)
        XCTAssertEqual(reverted.first?.isCompleted, false)
    }

    func testIdleSlidingAndDeadlineNoiseKeepAnAnchoredOpenWindow() async throws {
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
        XCTAssertEqual(cycles.first?.windowEnd, at(week + 600))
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
        await observe(store, 3_900, 0, deadline, tool: .claude, credits: spent)
        await observe(store, 4_000, 0, deadline, tool: .claude, credits: spent)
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
        XCTAssertEqual(repaired.map(\.observationCount), [25, 13, 3])
        XCTAssertEqual(repaired[1].peakUsedPercent, 32.3)
        XCTAssertEqual(repaired[1].firstSeenAt, at(0))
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

    func testRepairLeavesUnreadablePrimaryUntouched() async throws {
        let file = try makeTemporaryVibeBarHome().appendingPathComponent("history.json")
        let backup = file.appendingPathExtension("bak")
        let valid = Data(#"{"schemaVersion":2,"legacyTimelineImported":true,"samples":[]}"#.utf8)
        try valid.write(to: backup)
        let bytes = Data("unreadable synthetic history".utf8)
        try bytes.write(to: file)
        let store = SubscriptionHistoryStore(fileURL: file)
        await store.importLegacyTimeline([], retentionDays: 3_650)
        await observe(store, 0, 30, week)
        await observe(store, 3_600, 0, week + 3_600)
        await store.flushPendingWrites()
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try Data(contentsOf: backup), valid)
    }
}

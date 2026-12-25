import XCTest
@testable import VibeBarCore

final class AntigravityRefillTests: XCTestCase {
    private let account = "synthetic-antigravity"
    private let bucketID = "gemini_five_hour"
    private let window = 18_000
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var reset: Date { at(window) }

    private func at(_ seconds: Int) -> Date { start.addingTimeInterval(TimeInterval(seconds)) }

    private func point(_ seconds: Int, _ used: Double, resetAt: Date? = nil) -> FillTimelinePoint {
        FillTimelinePoint(accountId: account, tool: .antigravity, bucketId: bucketID,
                          slotStart: at(seconds), usedPercent: used, sampledAt: at(seconds),
                          resetAt: resetAt ?? reset, rawWindowSeconds: window)
    }

    private func observe(
        _ store: SubscriptionHistoryStore, _ point: FillTimelinePoint, receipt: ResetCreditEvent? = nil
    ) async {
        var quota = AccountQuota(accountId: point.accountId, tool: point.tool, buckets: [
            QuotaBucket(id: point.bucketId, title: "", shortLabel: "", usedPercent: point.usedPercent,
                        resetAt: point.resetAt, rawWindowSeconds: point.rawWindowSeconds)
        ], queriedAt: point.sampledAt)
        quota.resetCredits = receipt.map { ResetCredits(availableCount: 0, redemptions: [$0]) }
        await store.observe(quota, now: point.sampledAt)
    }

    private func fragment(
        from first: Int, to last: Int, previous: Double, next: Double,
        peak: Double, count: Int, nextReset: Date? = nil
    ) -> SubscriptionWindowSample {
        SubscriptionWindowSample(
            accountId: account, tool: .antigravity, bucketId: bucketID, windowEnd: at(last),
            windowStart: start, rawWindowSeconds: window, peakUsedPercent: peak, lastUsedPercent: previous,
            observationCount: count, firstSeenAt: at(first), lastSeenAt: at(last - 300),
            completedAt: at(last), completionReason: .refillDetected,
            resetKind: nextReset == nil ? .earlyClockUnchanged : .onSchedule, intervalSeconds: 600,
            resetDetails: QuotaResetDetails(previousResetAt: reset, nextResetAt: nextReset ?? reset,
                previousUsedPercent: previous, nextUsedPercent: next,
                observedAfter: at(last - 300), observedBefore: at(last))
        )
    }

    private func writeLegacy(_ samples: [SubscriptionWindowSample], to url: URL, repairVersion: Int? = nil) throws {
        let rows = try JSONSerialization.jsonObject(with: JSONEncoder().encode(samples))
        var file: [String: Any] = [
            "schemaVersion": 2, "legacyTimelineImported": true, "resetSignalRepairVersion": 1,
            "promotedProviderBackfillVersion": 1, "samples": rows
        ]
        file["antigravityRefillRepairVersion"] = repairVersion
        try JSONSerialization.data(withJSONObject: file).write(to: url)
    }

    func testAntigravityJitterStaysInOneCycleInLiveHistoryAndReplay() async throws {
        let directory = try makeTemporaryVibeBarHome()
        let live = SubscriptionHistoryStore(fileURL: directory.appendingPathComponent("live.json"))
        let replay = SubscriptionHistoryStore(fileURL: directory.appendingPathComponent("replay.json"))
        let weekly = SubscriptionHistoryStore(fileURL: directory.appendingPathComponent("weekly.json"))
        let jitter = [4.07, 3.92, 3.15, 4.10, 4.10, 5.60, 7.08, 6.72, 6.86, 7.08, 5.43,
                      5.43, 5.17, 4.84, 5.04, 4.57, 4.37, 3.98, 5.70, 4.98, 3.004, 0, 3.004]
        let reads = jitter.enumerated().map { point($0.offset * 300, $0.element) }
        for read in reads { await observe(live, read) }
        let current = await live.allSamples()
        XCTAssertEqual(current.count, 1)
        XCTAssertEqual(current.first?.observationCount, jitter.count)
        XCTAssertEqual(current.first?.peakUsedPercent, 7.08)

        let timedReset = FillTimelinePoint(
            accountId: account, tool: .antigravity, bucketId: bucketID,
            slotStart: reset, usedPercent: 5, sampledAt: reset, resetAt: at(window * 2), rawWindowSeconds: window
        )
        await observe(live, timedReset)
        await replay.importLegacyTimeline(reads + [timedReset], retentionDays: 3_650)
        for store in [live, replay] {
            let cycles = await store.allSamples().filter(\.isCompleted)
            XCTAssertEqual(cycles.count, 1)
            XCTAssertEqual(cycles.first?.resetKind, .onSchedule)
            XCTAssertEqual(cycles.first?.observationCount, jitter.count)
            XCTAssertEqual(cycles.filter(\.refilledEarly).count, 0)
        }

        for (index, used) in [4.39, 1.49, 1.65].enumerated() {
            let time = at(index * 300)
            await observe(weekly, FillTimelinePoint(
                accountId: account, tool: .antigravity, bucketId: "gemini_weekly",
                slotStart: time, usedPercent: used, sampledAt: time, resetAt: at(604_800), rawWindowSeconds: 604_800
            ))
        }
        let weeklyCycles = await weekly.allSamples()
        XCTAssertEqual(weeklyCycles.count, 1)
        XCTAssertEqual(weeklyCycles.first?.isCompleted, false)
    }

    func testAntigravityDecisiveDropThresholds() {
        for (before, after) in [(100.0, 25.0), (70, 15), (70, 10), (70, 50), (15, 0.3), (5.5, 0.5)] {
            XCTAssertTrue(AntigravityRefillEvidence.isDecisiveDrop(previous: before, current: after))
        }
        for (before, after) in [(70.0, 55.0), (3.004, 0), (1.2, 0.2), (0.6, 0), (5.49, 0.5), (15, 0.51)] {
            XCTAssertFalse(AntigravityRefillEvidence.isDecisiveDrop(previous: before, current: after))
        }
    }

    func testAntigravityLegacyQuarterDropIsRetainedWithoutNewConfirmation() async throws {
        let directory = try makeTemporaryVibeBarHome()
        let live = SubscriptionHistoryStore(fileURL: directory.appendingPathComponent("live.json"))
        let replay = SubscriptionHistoryStore(fileURL: directory.appendingPathComponent("replay.json"))
        let reads = [point(0, 100), point(300, 25)]
        for read in reads { await observe(live, read) }
        await replay.importLegacyTimeline(reads, retentionDays: 3_650)
        let liveCycles = await live.allSamples().filter(\.isCompleted)
        XCTAssertTrue(liveCycles.isEmpty)
        let replayCycles = await replay.allSamples().filter(\.isCompleted)
        XCTAssertEqual(replayCycles.map(\.completedAt), [at(300)])
        XCTAssertFalse(replayCycles.contains(where: \.hasEarlyResetMarker))
    }

    func testAntigravityWeakUsageDropDoesNotCorroborateClockDrift() async throws {
        let directory = try makeTemporaryVibeBarHome()
        let live = SubscriptionHistoryStore(fileURL: directory.appendingPathComponent("live.json"))
        let replay = SubscriptionHistoryStore(fileURL: directory.appendingPathComponent("replay.json"))
        let reads = [point(0, 4.39), point(300, 1.49, resetAt: at(window + 300))]
        for read in reads { await observe(live, read) }
        await replay.importLegacyTimeline(reads, retentionDays: 3_650)
        let liveSamples = await live.allSamples()
        let replaySamples = await replay.allSamples()
        XCTAssertEqual(liveSamples.count, 1)
        XCTAssertEqual(liveSamples.first?.windowEnd, at(window + 300))
        XCTAssertEqual(liveSamples.first?.isCompleted, false)
        XCTAssertTrue(replaySamples.isEmpty)
    }

    func testAntigravityDuplicateCLIDeadlineKeepsOpenCycle() async throws {
        let directory = try makeTemporaryVibeBarHome()
        let url = directory.appendingPathComponent("live.json")
        let oldStore = SubscriptionHistoryStore(fileURL: url)
        await observe(oldStore, point(0, 7))
        await oldStore.flushPendingWrites()

        let journal = ResetReadingJournal(history: url)
        journal.load()
        XCTAssertEqual(journal.rows.values.first?.count, 1)
        let date = ISO8601DateFormatter()
        let laterReset = at(window + 3_600)
        let output = """
        {"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
          {"id":"gemini-5h","window":"5h","remaining_fraction":0.93,"reset_time":"\(date.string(from: reset))"},
          {"id":"gemini-5h","window":"5h","remaining_fraction":0.97,"reset_time":"\(date.string(from: laterReset))"}
        ]}]}}}
        """
        let snapshot = try AntigravityResponseParser.parseCLIUsage(data: Data(output.utf8))
        let store = SubscriptionHistoryStore(fileURL: url)
        let quota = AccountQuota(accountId: account, tool: .antigravity, buckets: snapshot.buckets, queriedAt: at(300))
        await store.observe(quota, now: at(300))

        let samples = await store.allSamples()
        XCTAssertEqual(samples.count, 1)
        let current = try XCTUnwrap(samples.first)
        XCTAssertFalse(current.isCompleted)
        XCTAssertEqual(current.firstSeenAt, at(0))
        XCTAssertEqual(current.windowStart, start)
        XCTAssertEqual(current.windowEnd, reset)
        XCTAssertEqual(current.observationCount, 1, "a single conflicting snapshot remains tentative")
        await observe(store, point(600, 7))
        let settled = await store.allSamples()
        XCTAssertEqual(settled.count, 1)
        XCTAssertEqual(settled.first?.observationCount, 3)
    }

    func testAntigravityDeadlineAdvanceClosesOnlyAfterCrossing() async throws {
        let directory = try makeTemporaryVibeBarHome()
        let cases = [(observed: window + 60, advance: 3_600), (observed: window - 300, advance: 16_200)]
        for (index, testCase) in cases.enumerated() {
            let store = SubscriptionHistoryStore(fileURL: directory.appendingPathComponent("scheduled-\(index).json"))
            await observe(store, point(0, 7))
            let newReset = at(window + testCase.advance)
            await observe(store, point(testCase.observed, 7, resetAt: newReset))
            let samples = await store.allSamples()
            if testCase.observed >= window {
                XCTAssertEqual(samples.count, 2)
                XCTAssertEqual(samples.first?.completionReason, .scheduledReset)
                XCTAssertEqual(samples.first?.resetKind, .onSchedule)
                XCTAssertEqual(samples.last?.windowEnd, newReset)
            } else {
                XCTAssertEqual(samples.count, 1)
                XCTAssertEqual(samples.first?.windowEnd, newReset)
            }
            XCTAssertEqual(samples.last?.isCompleted, false)
        }
    }

    func testAntigravityRequiresReceiptForWeakSameClockDrop() async throws {
        let directory = try makeTemporaryVibeBarHome()
        let store = SubscriptionHistoryStore(fileURL: directory.appendingPathComponent("history.json"))
        await observe(store, point(0, 4.8))
        await observe(store, point(300, 0.3))
        await observe(store, point(600, 4.39))
        let receipt = ResetCreditEvent(id: "synthetic", occurredAt: at(750), clears: [bucketID])
        await observe(store, point(900, 1.49), receipt: receipt)
        await observe(store, point(1200, 1.65), receipt: receipt)
        let cycles = await store.allSamples().filter(\.isCompleted)
        XCTAssertEqual(cycles.map(\.resetKind), [.earlyClockUnchanged])
        XCTAssertEqual(cycles.map(\.creditRedemptionDate), [at(750)])
    }

    func testAntigravityRepairMergesChainsAndRetainsRealBoundariesAfterReopen() async throws {
        let directory = try makeTemporaryVibeBarHome()
        let url = directory.appendingPathComponent("legacy.json")
        let real = fragment(from: 0, to: 600, previous: 75, next: 0, peak: 75, count: 2)
        var redeemed = fragment(from: 3_000, to: 3_600, previous: 7, next: 5, peak: 7, count: 2)
        redeemed.creditResetAt = at(3_500)
        var falseA = fragment(from: 600, to: 1_200, previous: 4.39, next: 1.49, peak: 4.39, count: 2)
        falseA.windowStart = at(-60)
        falseA.resetDetails?.nextResetAt = at(window - 60)
        let falseB = fragment(from: 1_200, to: 2_100, previous: 5.6, next: 3, peak: 7.08, count: 3)
        let falseC = fragment(from: 2_100, to: 3_000, previous: 3.15, next: 2.15, peak: 4.1, count: 3)
        var activeJitter = fragment(from: 3_600, to: 4_200, previous: 3.004, next: 0, peak: 4.39, count: 2)
        activeJitter.resetDetails = nil
        let active = SubscriptionWindowSample(
            accountId: account, tool: .antigravity, bucketId: bucketID, windowEnd: reset,
            windowStart: start, rawWindowSeconds: window, peakUsedPercent: 1.65, lastUsedPercent: 1.65,
            observationCount: 2, firstSeenAt: at(4_200), lastSeenAt: at(4_500)
        )
        var otherLane = falseA
        otherLane.accountId = "other-account"
        try writeLegacy([falseB, real, active, falseA, otherLane, redeemed, falseC, activeJitter], to: url, repairVersion: 1)
        let store = SubscriptionHistoryStore(fileURL: url)
        await store.importLegacyTimeline([], retentionDays: 3_650)
        let all = await store.allSamples()
        otherLane.resetConfidence = .tentative
        XCTAssertTrue(all.contains(otherLane))
        let samples = all.filter { $0.accountId == account }.sorted { $0.firstSeenAt < $1.firstSeenAt }
        XCTAssertEqual(samples.count, 3)
        XCTAssertEqual(samples.filter(\.refilledEarly).count, 2)
        var corroborated = real
        corroborated.resetConfirmedAt = redeemed.lastSeenAt
        corroborated.resetConfidence = .stable
        XCTAssertEqual(samples.first, corroborated)
        let merged = try XCTUnwrap(samples.first { $0.creditRedemptionDate != nil })
        XCTAssertEqual(merged.firstSeenAt, at(600))
        XCTAssertEqual(merged.lastSeenAt, redeemed.lastSeenAt)
        XCTAssertEqual(merged.peakUsedPercent, 7.08)
        XCTAssertEqual(merged.lastUsedPercent, redeemed.lastUsedPercent)
        XCTAssertEqual(merged.observationCount, 10)
        XCTAssertEqual(merged.intervalSeconds, 3_000)
        XCTAssertEqual(merged.resetDetails, redeemed.resetDetails)
        XCTAssertEqual(samples.last?.firstSeenAt, at(3_600))
        XCTAssertEqual(samples.last?.lastSeenAt, at(4_500))
        XCTAssertEqual(samples.last?.observationCount, 4)
        XCTAssertEqual(samples.last?.peakUsedPercent, 4.39)
        XCTAssertEqual(samples.last?.isCompleted, false)

        let persisted = try Data(contentsOf: url)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: persisted) as? [String: Any])
        XCTAssertEqual(object["antigravityRefillRepairVersion"] as? Int, 1)
        let reopened = SubscriptionHistoryStore(fileURL: url)
        await reopened.importLegacyTimeline([], retentionDays: 3_650)
        let reloaded = await reopened.allSamples()
        XCTAssertEqual(reloaded, all)
        XCTAssertEqual(try Data(contentsOf: url), persisted)
    }

    func testAntigravityLegacyRepairMergesSameWindowWithoutClassifiedEvidence() async throws {
        let directory = try makeTemporaryVibeBarHome()
        let kinds: [SubscriptionWindowSample.ResetKind?] = [
            nil, .unobserved, .earlyUnclear, .earlyClockUnchanged, .onSchedule, .earlyClockRestarted
        ]
        for (index, kind) in kinds.enumerated() {
            let url = directory.appendingPathComponent("legacy-\(index).json")
            var jitter = fragment(from: 0, to: 600, previous: 4.99, next: 0, peak: 4.99, count: 2)
            jitter.resetKind = kind
            jitter.resetDetails = nil
            let successor = SubscriptionWindowSample(
                accountId: account, tool: .antigravity, bucketId: bucketID, windowEnd: at(window + 60),
                windowStart: at(60), rawWindowSeconds: window, peakUsedPercent: 1.65, lastUsedPercent: 1.65,
                observationCount: 2, firstSeenAt: at(600), lastSeenAt: at(900)
            )
            try writeLegacy([jitter, successor], to: url, repairVersion: 1)
            let store = SubscriptionHistoryStore(fileURL: url)
            await store.importLegacyTimeline([], retentionDays: 3_650)

            let samples = await SubscriptionHistoryStore(fileURL: url).allSamples()
            if kind == .onSchedule || kind == .earlyClockRestarted {
                if kind == .earlyClockRestarted { jitter.resetConfidence = .tentative }
                XCTAssertEqual(samples, [jitter, successor], "reset kind: \(String(describing: kind))")
            } else {
                XCTAssertEqual(samples.count, 1, "reset kind: \(String(describing: kind))")
                XCTAssertEqual(samples.last?.observationCount, 4)
                XCTAssertEqual(samples.last?.firstSeenAt, jitter.firstSeenAt)
                XCTAssertEqual(samples.last?.windowEnd, successor.windowEnd)
                XCTAssertEqual(samples.last?.isCompleted, false)
            }
        }
    }

    func testAntigravityLegacyRepairRetainsAmbiguousAndLargeDrops() async throws {
        let directory = try makeTemporaryVibeBarHome()
        let url = directory.appendingPathComponent("legacy.json")
        var ambiguous = fragment(from: 0, to: 600, previous: 5, next: 0, peak: 5, count: 2)
        ambiguous.resetDetails = nil
        var large = fragment(from: 600, to: 1_200, previous: 20, next: 0, peak: 20, count: 2)
        large.resetDetails = nil
        var differentWindow = fragment(from: 1_200, to: 1_800, previous: 3.004, next: 0, peak: 4, count: 2)
        differentWindow.resetDetails = nil
        var following = fragment(from: 1_800, to: 2_400, previous: 100, next: 25, peak: 100, count: 2)
        following.windowStart = at(61)
        following.resetDetails?.previousResetAt = at(window + 61)
        following.resetDetails?.nextResetAt = at(window + 61)
        let samples = [ambiguous, large, differentWindow, following]
        try writeLegacy(samples, to: url)

        let store = SubscriptionHistoryStore(fileURL: url)
        await store.importLegacyTimeline([], retentionDays: 3_650)
        let actual = await store.allSamples()
        ambiguous.resetConfidence = .tentative
        large.resetConfidence = .tentative
        differentWindow.resetConfidence = .tentative
        following.resetConfidence = .tentative
        XCTAssertEqual(actual, [ambiguous, large, differentWindow, following])
    }

    func testAntigravityHiddenBoundariesAreSkippedInRepairedAndLiveIntervals() async throws {
        let directory = try makeTemporaryVibeBarHome()
        let url = directory.appendingPathComponent("legacy.json")
        let real = fragment(from: 0, to: 600, previous: 100, next: 25, peak: 100, count: 2)
        let hidden = fragment(from: 600, to: 1_200, previous: 3.004, next: 0, peak: 4, count: 2)
        let newReset = at(window + 3_600)
        var later = fragment(from: 1_200, to: 1_800, previous: 70, next: 15, peak: 70, count: 2)
        later.windowStart = at(3_600)
        later.resetDetails?.previousResetAt = newReset
        later.resetDetails?.nextResetAt = newReset
        try writeLegacy([real, hidden, later], to: url)
        let store = SubscriptionHistoryStore(fileURL: url)
        await store.importLegacyTimeline([], retentionDays: 3_650)
        let repaired = await store.allSamples()
        XCTAssertTrue(repaired.contains { $0.resetDetails == hidden.resetDetails })
        XCTAssertEqual(repaired.last?.intervalSeconds, 1_200)

        let liveURL = directory.appendingPathComponent("live.json")
        try writeLegacy([real, hidden], to: liveURL)
        let live = SubscriptionHistoryStore(fileURL: liveURL)
        await observe(live, point(1_200, 70, resetAt: newReset))
        let nextReset = at(window + 9_000)
        await observe(live, point(1_800, 0, resetAt: nextReset))
        await observe(live, point(1_900, 1, resetAt: nextReset))
        let liveSamples = await live.allSamples()
        XCTAssertEqual(liveSamples.first { $0.completedAt == at(1_800) }?.intervalSeconds, 1_200)
    }

    @MainActor
    func testAntigravityHistoryPublishesOnlySupportedEarlyRefills() async throws {
        let home = try makeTemporaryVibeBarHome()
        let base = home.appendingPathComponent(".vibebar")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        let historyURL = base.appendingPathComponent("subscription_history.json")
        let real = fragment(from: 0, to: 600, previous: 60, next: 0, peak: 60, count: 2)
        let orphan = fragment(from: 600, to: 1200, previous: 4.39, next: 1.49, peak: 4.39, count: 2)
        try writeLegacy([real, orphan], to: historyURL)
        let service = try makeQuotaService(adapters: [:], mockProvider: { false }, homeDirectory: home)
        await service.finishPersistence()
        let key = SubscriptionHistoryKey(accountId: account, bucketId: bucketID)
        var corroborated = real
        corroborated.resetConfidence = .tentative
        var unconfirmed = orphan
        unconfirmed.resetConfidence = .tentative
        XCTAssertEqual(service.historyByAccountBucket[key], [corroborated])
        let stored = await SubscriptionHistoryStore(fileURL: historyURL).allSamples()
        XCTAssertEqual(stored, [corroborated, unconfirmed], "keep the observations when there is no neighbour to merge into")
    }

    func testAntigravityCapacityIgnoresJitterInRawReadsAndInOldCycles() {
        let reads = [point(0, 4.39), point(300, 1.49), point(600, 1.65), point(900, 7.08), point(1200, 4.98)]
        let staleCycle = fragment(from: 0, to: 300, previous: 4.39, next: 1.49, peak: 4.39, count: 1)
        func count(from observations: [FillTimelinePoint], cycles: [SubscriptionWindowSample] = []) -> QuotaCapacityEstimator.CountingStart {
            QuotaCapacityEstimator.countingStart(accountId: account, bucketId: bucketID, windowStart: start,
                now: at(1_800), observations: observations, cycles: cycles)
        }
        XCTAssertEqual(count(from: reads), .from(start))
        XCTAssertEqual(count(from: reads, cycles: [staleCycle]), .from(start))
        XCTAssertEqual(count(from: reads + [point(1500, 0)]), .from(start))
        XCTAssertEqual(count(from: [point(0, 100), point(300, 25)]), .from(start))
        XCTAssertEqual(count(from: [point(0, 70), point(300, 55)]), .from(start))
        XCTAssertEqual(count(from: [point(0, 70), point(300, 10)]), .from(start))
        let receipt = ResetCreditEvent(id: "synthetic", occurredAt: at(750), clears: [bucketID])
        var credited = staleCycle
        credited.creditResetAt = receipt.occurredAt
        XCTAssertEqual(count(from: reads, cycles: [credited]), .from(at(750)))
    }
}

import XCTest
@testable import VibeBarCore

/// A viewer draws the same forecast a Mac draws for an account another
/// device last read: same lanes, same snapshot clock, same UTC calendar.
@MainActor
final class DeviceSyncViewerForecastTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var time: Int64 { Int64(now.timeIntervalSince1970) }
    private let mac = "11111111-1111-4111-8111-111111111111"
    private let server = "22222222-2222-4222-8222-222222222222"
    private let scalar = Data(repeating: 7, count: 32)
    private let week = 7 * 86_400
    private var reset: Date { now.addingTimeInterval(2 * 86_400) }

    private func local(_ id: String, used: Double, lag: TimeInterval, offsets: [Int], slope: Double,
                       cyclesAgo: [Int]) -> DeviceSyncLocalQuota {
        let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: used,
                                 resetAt: reset, rawWindowSeconds: week)
        let samples = offsets.map { offset in
            let at = now.addingTimeInterval(Double(offset * 3_600 - 60))
            return FillTimelinePoint(accountId: id, tool: .codex, bucketId: bucket.id, slotStart: at,
                                     usedPercent: used + Double(offset) * slope, sampledAt: at, resetAt: reset,
                                     rawWindowSeconds: week)
        }
        let cycles = cyclesAgo.map { ago in
            let reportedEnd = reset.addingTimeInterval(Double(-ago * week))
            let observedEnd = reportedEnd.addingTimeInterval(60)
            let start = reportedEnd.addingTimeInterval(Double(-week))
            return SubscriptionWindowSample(accountId: id, tool: .codex, bucketId: bucket.id, windowEnd: observedEnd,
                                            windowStart: start, rawWindowSeconds: week, peakUsedPercent: 70,
                                            lastUsedPercent: 70, firstSeenAt: start, lastSeenAt: reportedEnd,
                                            completedAt: observedEnd)
        }
        return .init(identity: .init(id: id, tool: .codex, accountId: "synthetic-portable-account", source: .oauthCLI),
                     snapshot: .init(accountId: id, tool: .codex, buckets: [bucket], queriedAt: now.addingTimeInterval(lag)),
                     evidence: [bucket.id: .init(observations: samples, cycles: cycles)])
    }

    /// What `DeviceSyncQuotaService` writes for one local account: its quota
    /// record and its forecast lane.
    private func published(_ account: DeviceSyncLocalQuota, device: String) throws -> (quota: SyncJSON, lane: SyncJSON) {
        let entry = try XCTUnwrap(SyncQuota.entry(account, scalar: scalar, device: device, now: time))
        let lane = SyncQuotaForecast.Lane(tool: entry.tool, account: entry.accountHash, bucket: "weekly",
                                          evidence: try XCTUnwrap(account.evidence["weekly"]), now: time)
        XCTAssertFalse(lane.points.isEmpty)
        return (SyncQuota.Record(publishedAt: time, entries: [entry]).wire, lane.wire)
    }

    /// The Mac's remote path: decode the winning record and every lane, then
    /// ask `QuotaService` for the bar's forecast.
    private func macForecast(quota: SyncJSON, lanes: [SyncJSON], wall: Date,
                             grace: Bool = false) throws -> QuotaPaceForecast? {
        let entry = try XCTUnwrap(SyncQuota.Record(quota, now: time)?.entries.first)
        let snapshot = entry.snapshot(source: .init(deviceID: mac, isRemote: true))
        let decoded = lanes.compactMap { SyncQuotaForecast.Lane($0, now: time) }
        let accountID = "mac-local-account"
        let key = SubscriptionHistoryKey(accountId: accountID, bucketId: "weekly")
        let service = try makeQuotaService(adapters: [:], mockProvider: { false })
        service.applyDeviceSyncQuota(.init(
            sharedSnapshots: [accountID: snapshot],
            forecastEvidence: [key: SyncQuotaForecast.Lane.merged(decoded, accountID: accountID, now: time)]))
        let placeholder = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 0)
        return service.paceForecast(accountId: accountID, bucket: placeholder, now: wall, allowsPostResetGrace: grace)
    }

    func testViewerForecastMatchesTheMacRemotePathForPublishedLanes() throws {
        let first = try published(local("first", used: 55, lag: -20, offsets: [-10, -8, -6, -4, -2, 0], slope: 0.1,
                                        cyclesAgo: [1, 2]), device: mac)
        let second = try published(local("second", used: 54, lag: -40, offsets: [-9, -7, -5, -3, -1], slope: 2,
                                         cyclesAgo: [1, 3]), device: server)

        let accounts = SyncViewerPayloads.quota([mac: [first.quota], server: [second.quota]], now: time)
        let account = try XCTUnwrap(accounts.first)
        XCTAssertEqual(accounts.count, 1, "both devices name one portable account")
        XCTAssertEqual(account.device, mac, "the newer read wins")
        let bucket = try XCTUnwrap(account.buckets.first)
        let lanes = SyncViewerPayloads.quotaForecastLanes([mac: [first.lane], server: [second.lane]], now: time)
        XCTAssertEqual(lanes.laneCount, 2)

        let viewer = SyncViewerPayloads.quotaForecast(account: account, bucket: bucket, lanes: lanes, now: now)
        let expected = try XCTUnwrap(try macForecast(quota: first.quota, lanes: [first.lane, second.lane], wall: now))
        XCTAssertEqual(viewer.forecast, expected)
        XCTAssertEqual(viewer.evaluatedAt, now.addingTimeInterval(-20))
        XCTAssertEqual(viewer.evidence.observations.count, 11)
        XCTAssertEqual(viewer.evidence.cycles.count, 3)
        XCTAssertEqual(viewer.bucket.usedPercent, 55)
        XCTAssertEqual(viewer.forecast?.completedCycleCount, 3)
        XCTAssertFalse(viewer.forecast?.resetSummary.isEmpty ?? true)

        // The prediction describes the snapshot, not the viewer's clock.
        let later = SyncViewerPayloads.quotaForecast(account: account, bucket: bucket, lanes: lanes,
                                                     now: now.addingTimeInterval(3_600))
        XCTAssertEqual(later.forecast, viewer.forecast)

        // After the reset the bar has no forecast, except within the grace.
        let ended = reset.addingTimeInterval(60)
        XCTAssertNil(SyncViewerPayloads.quotaForecast(account: account, bucket: bucket, lanes: lanes, now: ended).forecast)
        XCTAssertNil(try macForecast(quota: first.quota, lanes: [first.lane, second.lane], wall: ended))
        let graced = SyncViewerPayloads.quotaForecast(account: account, bucket: bucket, lanes: lanes, now: ended,
                                                      allowsPostResetGrace: true)
        XCTAssertEqual(graced.forecast, try macForecast(quota: first.quota, lanes: [first.lane, second.lane],
                                                        wall: ended, grace: true))
        XCTAssertNotNil(graced.forecast)

        // Without any lane the estimator still runs on the snapshot alone.
        let bare = SyncViewerPayloads.quotaForecast(account: account, bucket: bucket, lanes: .empty, now: now)
        XCTAssertEqual(bare.forecast, try macForecast(quota: first.quota, lanes: [], wall: now))
        XCTAssertEqual(bare.forecast?.completedCycleCount, 0)
    }

    func testBucketWithoutPercentageHasNoForecast() {
        let bucket = SyncViewQuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: nil,
                                         resetAt: reset, windowSeconds: week)
        XCTAssertFalse(bucket.quotaBucket.hasPercentage)
        let account = SyncViewQuotaAccount(tool: .codex, account: SyncCrypto.b64(Data(repeating: 3, count: 32)),
                                           plan: nil, fetchedAt: now, buckets: [bucket], device: mac)
        XCTAssertNil(SyncViewerPayloads.quotaForecast(account: account, bucket: bucket, lanes: .empty, now: now).forecast)

        // A caller-supplied percentage goes through QuotaBucket's sanitising.
        let nan = SyncViewQuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: .nan,
                                      resetAt: reset, windowSeconds: week)
        XCTAssertEqual(nan.quotaBucket.usedPercent, 0)
        XCTAssertTrue(nan.quotaBucket.hasPercentage)
        let over = SyncViewQuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 250)
        XCTAssertEqual(over.quotaBucket.usedPercent, 100)
    }

    func testViewerAdmitsClockSkewWithinFiveMinutes() throws {
        let ahead = try published(local("ahead", used: 60, lag: 30, offsets: [-4, -2, 0], slope: 1, cyclesAgo: [1]),
                                  device: mac)
        let behind = try published(local("behind", used: 54, lag: -20, offsets: [-9, -7, -5, -3, -1], slope: 2,
                                         cyclesAgo: [1, 3]), device: server)
        let accounts = SyncViewerPayloads.quota([mac: [ahead.quota], server: [behind.quota]], now: time)
        XCTAssertEqual(accounts.map(\.device), [mac])
        XCTAssertEqual(accounts.first?.fetchedAt, now.addingTimeInterval(30))

        let winner = try XCTUnwrap(accounts.first)
        let winningBucket = try XCTUnwrap(winner.buckets.first)
        let winningLanes = SyncViewerPayloads.quotaForecastLanes([server: [behind.lane]], now: time)
        let winningForecast = SyncViewerPayloads.quotaForecast(account: winner, bucket: winningBucket,
                                                               lanes: winningLanes, now: now)
        XCTAssertEqual(winningForecast.evaluatedAt, now)
        XCTAssertNotNil(winningForecast.forecast)

        let aheadAccount = try XCTUnwrap(ahead.quota["accounts"]?.items?.first)
        let tooFarAhead = ahead.quota.setting("accounts", .array([aheadAccount.setting("fetched_at", .int(time + 301))]))
        let fallback = SyncViewerPayloads.quota([mac: [tooFarAhead], server: [behind.quota]], now: time)
        let account = try XCTUnwrap(fallback.first)
        XCTAssertEqual(fallback.map(\.device), [server])
        XCTAssertEqual(account.fetchedAt, now.addingTimeInterval(-20))
        let bucket = try XCTUnwrap(account.buckets.first)
        let lanes = SyncViewerPayloads.quotaForecastLanes([mac: [ahead.lane], server: [behind.lane]], now: time)
        let viewer = SyncViewerPayloads.quotaForecast(account: account, bucket: bucket, lanes: lanes, now: now)
        let expected = try XCTUnwrap(try macForecast(quota: behind.quota, lanes: [ahead.lane, behind.lane], wall: now))
        XCTAssertEqual(viewer.forecast, expected)
    }

    /// A Mac accepts a device only while it holds exactly one quota record.
    func testDeviceWithMoreThanOneQuotaRecordContributesNothing() throws {
        let first = try published(local("first", used: 55, lag: -20, offsets: [-2, 0], slope: 1, cyclesAgo: []),
                                  device: mac)
        let other = try published(local("other", used: 40, lag: -60, offsets: [-2, 0], slope: 1, cyclesAgo: []),
                                  device: server)
        XCTAssertEqual(SyncViewerPayloads.quota([mac: [first.quota, first.quota]], now: time), [])
        let accounts = SyncViewerPayloads.quota([mac: [first.quota, other.quota], server: [other.quota]], now: time)
        XCTAssertEqual(accounts.map(\.device), [server])
        XCTAssertEqual(accounts.first?.fetchedAt, now.addingTimeInterval(-60))
    }

    /// Extreme wall times are held to the wire's range instead of trapping.
    func testExtremeWallTimesDoNotTrap() throws {
        let valid = try published(local("first", used: 55, lag: -20, offsets: [-4, -2, 0], slope: 1, cyclesAgo: [1]),
                                  device: mac).lane
        let account = try XCTUnwrap(valid["account"]?.text)
        for extreme in [Int64.max, Int64.min] {
            let lanes = SyncViewerPayloads.quotaForecastLanes([mac: [valid]], now: extreme)
            _ = lanes.evidence(tool: .codex, account: account, bucketID: "weekly", now: extreme)
            let decoded = SyncViewerPayloads.quotaForecastLanes([mac: [valid]], now: time)
            _ = decoded.evidence(tool: .codex, account: account, bucketID: "weekly", now: extreme)
        }
        // Both ends behave as the wire's first and last instant.
        XCTAssertEqual(SyncViewerPayloads.quotaForecastLanes([mac: [valid]], now: .max),
                       SyncViewerPayloads.quotaForecastLanes([mac: [valid]], now: 32_503_680_000))
        XCTAssertEqual(SyncViewerPayloads.quotaForecastLanes([mac: [valid]], now: .min),
                       SyncViewerPayloads.quotaForecastLanes([mac: [valid]], now: 1))
    }

    func testMalformedAndOversizedLanesAreRejected() throws {
        let valid = try published(local("first", used: 55, lag: -20, offsets: [-4, -2, 0], slope: 1, cyclesAgo: [1]),
                                  device: mac).lane
        let invalidPoint: SyncJSON = .array([.int(time + 1), .int(999_999), .int(0), .int(Int64(week))])
        let rejected: [SyncJSON] = [
            valid.setting("points", .array(Array(repeating: invalidPoint, count: 578))),
            valid.setting("schema", .int(2)),
            valid.setting("kind", .string("quota_snapshot")),
            valid.setting("provider", .string("not-a-provider")),
            valid.setting("account", .string("short")),
            valid.setting("bucket", .string("someone@example.com")),
            valid.setting("cycles", .array(Array(repeating: .array([.int(1)]), count: 65))),
            // Every row invalid: the future, an out-of-range percentage, a reset outside the window.
            valid.setting("points", .array([
                invalidPoint,
                .array([.int(time - 100), .int(1_000_001), .int(0), .int(Int64(week))]),
                .array([.int(time - 200), .int(100_000), .int(32_504_000_000), .int(Int64(week))])
            ])).setting("cycles", .array([])),
            valid.setting("points", .array([.string("x")])).setting("cycles", .array([])),
            valid.setting("padding", .string(String(repeating: "a", count: 49 * 1024)))
        ]
        for wire in rejected {
            XCTAssertEqual(SyncViewerPayloads.quotaForecastLanes([server: [wire]], now: time).laneCount, 0, "\(wire)")
        }

        // Two records naming one lane cancel out; the other device still counts.
        let doubled = SyncViewerPayloads.quotaForecastLanes([server: [valid, valid], mac: [valid]], now: time)
        XCTAssertEqual(doubled.byDevice.keys.sorted(), [mac])

        // A device over the record cap contributes nothing at all.
        let flood = (0...SyncQuotaForecast.maximumLanes).map { valid.setting("bucket", .string("bucket-\($0)")) }
        XCTAssertEqual(flood.count, SyncQuotaForecast.maximumLanes + 1)
        XCTAssertEqual(SyncViewerPayloads.quotaForecastLanes([server: flood], now: time).laneCount, 0)
        XCTAssertEqual(SyncViewerPayloads.quotaForecastLanes([server: Array(flood.dropLast())], now: time).laneCount,
                       SyncQuotaForecast.maximumLanes)

        // A lane is only ever read for its own account and bucket.
        let lanes = SyncViewerPayloads.quotaForecastLanes([mac: [valid]], now: time)
        let account = try XCTUnwrap(valid["account"]?.text)
        XCTAssertFalse(lanes.evidence(tool: .codex, account: account, bucketID: "weekly", now: time).observations.isEmpty)
        XCTAssertTrue(lanes.evidence(tool: .codex, account: account, bucketID: "five_hour", now: time).observations.isEmpty)
        XCTAssertTrue(lanes.evidence(tool: .claude, account: account, bucketID: "weekly", now: time).observations.isEmpty)
    }
}

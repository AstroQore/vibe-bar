import Foundation
import XCTest
@testable import VibeBarSyncKit

final class SyncQuotaLayoutFoldTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let fiveHours = 18_000

    private func bucket(_ id: String = "weekly", reset: TimeInterval? = 10_000, window: Int? = nil,
                        rolling: Bool = false, notStarted: Bool = false, used: Double = 35) -> SyncViewQuotaBucket {
        SyncViewQuotaBucket(id: id, title: "Limit", shortLabel: "lim", groupTitle: "Models",
                            usedPercent: used, resetAt: reset.map { now.addingTimeInterval($0) },
                            windowSeconds: window, notStarted: notStarted, hasRollingReset: rolling,
                            shares: [.init(label: "Other", usedPercent: 5)])
    }

    private func reading(_ tag: String, on device: String, at fetched: TimeInterval = -100,
                         tool: ToolType = .gemini, plan: String? = "Pro", local: Bool = true,
                         buckets: [SyncViewQuotaBucket]) -> SyncViewQuotaAccount {
        SyncViewQuotaAccount(tool: tool, account: tag, plan: plan, fetchedAt: now.addingTimeInterval(fetched),
                             buckets: buckets, device: device, planLabel: "Custom Pro", state: .refreshFailed,
                             lastAttemptAt: now.addingTimeInterval(fetched + 1), isDeviceLocal: local)
    }

    private func lane(for reading: SyncViewQuotaAccount) throws -> SyncQuotaForecast.Lane {
        let input = try XCTUnwrap(reading.buckets.first)
        let used = try XCTUnwrap(input.usedPercent)
        let point = FillTimelinePoint(accountId: reading.account, tool: reading.tool, bucketId: input.id,
                                      slotStart: reading.fetchedAt, usedPercent: used, sampledAt: reading.fetchedAt,
                                      resetAt: input.resetAt, rawWindowSeconds: input.windowSeconds)
        return SyncQuotaForecast.Lane(tool: reading.tool, account: reading.account, bucket: input.id,
                                      evidence: .init(observations: [point]), now: Int64(now.timeIntervalSince1970))
    }

    private func snapshot(_ accounts: [SyncViewQuotaAccount], annotatingDevices: Set<String>) -> SyncViewQuota {
        SyncViewQuota(accounts: accounts, annotatingDevices: annotatingDevices,
                      readingDevicesByAccountID: Dictionary(grouping: accounts, by: \.id).mapValues { Set($0.map(\.device)) })
    }

    func testDistinctPortableTagsNeverFoldEvenWithAnAgreeingLocalCopy() {
        let a = reading("portable-a", on: "A", local: false, buckets: [bucket()])
        let b = reading("portable-b", on: "B", local: false, buckets: [bucket()])
        let c = reading("local", on: "C", buckets: [bucket()])
        let devices: Set<String> = ["A", "B"]
        XCTAssertEqual(SyncQuotaLayout.folded(snapshot([a, b], annotatingDevices: devices)).map(\.readings), [[a], [b]])
        XCTAssertEqual(SyncQuotaLayout.folded(snapshot([a, b, c], annotatingDevices: devices)).map(\.readings), [[c], [a], [b]])
    }

    func testWholeGroupRequiresEveryPairAndIncludesTheSixtySecondBoundary() {
        let a = reading("a", on: "A", buckets: [bucket()])
        let b = reading("b", on: "B", buckets: [bucket(reset: 10_050)])
        let c = reading("c", on: "C", buckets: [bucket(reset: 10_100)])
        XCTAssertEqual(SyncQuotaLayout.folded([a, b]).count, 1)
        XCTAssertEqual(SyncQuotaLayout.folded([b, c]).count, 1)
        XCTAssertEqual(SyncQuotaLayout.folded([a, b, c]).count, 3)
        XCTAssertEqual(SyncQuotaLayout.folded([c, a, b]).count, 3)
        XCTAssertEqual(SyncQuotaLayout.folded([a, b, c.with(buckets: [bucket(reset: 10_060)])]).count, 1)
    }

    func testDifferentPlansProvidersOrBucketSetsStaySeparate() {
        let a = reading("a", on: "A", buckets: [bucket()])
        let different = [
            reading("b", on: "B", plan: "Free", buckets: [bucket()]),
            reading("b", on: "B", plan: nil, buckets: [bucket()]),
            reading("b", on: "B", tool: .zai, buckets: [bucket()]),
            reading("b", on: "B", buckets: [bucket(), bucket("monthly")]),
        ]
        for b in different { XCTAssertEqual(SyncQuotaLayout.folded([a, b]).count, 2) }
        let c = reading("b", on: "B", buckets: [bucket("extra"), bucket()])
        XCTAssertEqual(SyncQuotaLayout.folded([a.with(buckets: [bucket(), bucket("extra")]), c]).count, 1)
    }

    func testRollingAndNotStartedBucketsAreNeitherAgreementNorConflicts() {
        let a = reading("a", on: "A", buckets: [bucket(), bucket("five_hour"), bucket("monthly", rolling: true)])
        let b = reading("b", on: "B", buckets: [bucket(), bucket("five_hour", reset: 20_000, notStarted: true),
                                                bucket("monthly", reset: 50_000)])
        XCTAssertEqual(SyncQuotaLayout.folded([a, b]).count, 1)
        XCTAssertEqual(SyncQuotaLayout.folded([a, b.with(buckets: [bucket(reset: 11_000)] + b.buckets.dropFirst())]).count, 2)
        let withoutWeekly = [a, b].map { $0.with(buckets: Array($0.buckets.dropFirst())) }
        XCTAssertEqual(SyncQuotaLayout.folded(withoutWeekly).count, 2)
    }

    func testMixedFoldUsesPortableIdentityAndKeepsOriginalReadings() throws {
        let portable = reading("z-portable", on: "A", local: false, buckets: [bucket(window: 604_800)])
        let olderLocal = reading("b-local", on: "B", at: -200, buckets: [bucket(reset: 10_010)])
        let newest = reading("a-local", on: "C", at: -10, buckets: [bucket(reset: 10_040, window: 604_800, used: 90)])
        let quota = snapshot([olderLocal, portable, newest], annotatingDevices: ["A"])
        let rows = SyncQuotaLayout.folded(quota)
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.id, portable.id)
        XCTAssertEqual(row.readings, [newest, portable, olderLocal])
        XCTAssertEqual(row.identityReading, portable)
        XCTAssertEqual(row.account.device, newest.device)
        XCTAssertEqual(row.account.fetchedAt, newest.fetchedAt)
        XCTAssertEqual(row.account.buckets, newest.buckets)
        XCTAssertEqual(row.account.planLabel, newest.planLabel)
        XCTAssertEqual(row.account.state, newest.state)
        XCTAssertEqual(row.account.lastAttemptAt, newest.lastAttemptAt)
        let member = try XCTUnwrap(SyncQuotaLayout.make(quota, now: now).primary.first?.members.first)
        XCTAssertEqual(member.foldedAccount, row)
        XCTAssertEqual(member.collapsedCopies, 2)

        let portableLane = try lane(for: portable)
        let localLane = try lane(for: newest)
        let lanes = SyncViewQuotaForecastLanes(byDevice: [
            portable.device: [portableLane.id: portableLane],
            newest.device: [localLane.id: localLane],
        ])
        let portableBucket = try XCTUnwrap(row.identityReading.buckets.first)
        let forecast = SyncViewerPayloads.quotaForecast(account: row.identityReading, bucket: portableBucket,
                                                         lanes: lanes, now: now)
        XCTAssertEqual(forecast.account, portable.account)
        XCTAssertEqual(forecast.evaluatedAt, portable.fetchedAt)
        XCTAssertEqual(forecast.bucket.usedPercent, 35)
        XCTAssertEqual(forecast.evidence.observations.map(\.usedPercent), [35])
    }

    func testMixedFoldRequiresAnnotationAndCorroborationFromDifferentDevices() {
        let portable = reading("portable", on: "A", local: false, buckets: [bucket()])
        let local = reading("local", on: "B", buckets: [bucket()])
        XCTAssertEqual(SyncQuotaLayout.folded(snapshot([portable, local], annotatingDevices: ["B"])).count, 2)
        let conflicting = local.with(buckets: [bucket(reset: 10_061)])
        XCTAssertEqual(SyncQuotaLayout.folded(snapshot([portable, conflicting], annotatingDevices: ["A"])).count, 2)
        let sameDevice = reading("other", on: "A", buckets: [bucket()])
        XCTAssertEqual(SyncQuotaLayout.folded(snapshot([portable, sameDevice, local], annotatingDevices: ["A"])).count, 3)
    }

    func testDisplayIDStaysStableAcrossFreshnessAndInputOrderChanges() {
        for portable in [false, true] {
            let tag = portable ? "z" : "a"
            for (aTime, bTime) in [(-10.0, -50.0), (-50, -10), (-10, -10)] {
                let a = reading(tag, on: "A", at: aTime, local: !portable, buckets: [bucket()])
                let b = reading("b", on: "B", at: bTime, buckets: [bucket()])
                let input = aTime < bTime ? [b, a] : [a, b]
                let rows = SyncQuotaLayout.folded(snapshot(input, annotatingDevices: ["A"]))
                XCTAssertEqual(rows.map(\.id), [a.id])
                XCTAssertEqual(rows.first?.account.device, aTime >= bTime ? "A" : "B")
            }
        }
    }

    func testCrossedWindowCanBeSkippedButCannotCorroborate() {
        let weekly = bucket()
        let ended = bucket("five_hour", reset: -21_000, window: fiveHours)
        let missing = bucket("five_hour", reset: nil)
        let began = bucket("five_hour", reset: 17_900, window: fiveHours)
        func fold(_ before: SyncViewQuotaBucket, _ after: SyncViewQuotaBucket, weeklyAgrees: Bool = true) -> Int {
            let a = reading("a", on: "A", at: -22_000, buckets: (weeklyAgrees ? [weekly] : []) + [before])
            let b = reading("b", on: "B", at: -60, buckets: (weeklyAgrees ? [weekly] : []) + [after])
            return SyncQuotaLayout.folded([b, a]).count
        }
        XCTAssertEqual(fold(ended, missing), 1)
        XCTAssertEqual(fold(missing, began), 1)
        XCTAssertEqual(fold(ended, began), 1, "The Mac slept through a full five-hour window")
        XCTAssertEqual(fold(ended, began, weeklyAgrees: false), 2)
        XCTAssertEqual(fold(bucket("five_hour", reset: 20), missing), 2, "Still active when the later Mac read")
        XCTAssertEqual(fold(missing, bucket("five_hour", reset: -10_000, window: fiveHours)), 2,
                       "The window had already started on the first read")
        let unknownStart = bucket("five_hour", reset: 17_900)
        XCTAssertEqual(fold(ended, unknownStart), 1, "The weekly bucket provides independent evidence")
        XCTAssertEqual(fold(ended, unknownStart, weeklyAgrees: false), 2, "Unknown new window start")
        XCTAssertEqual(fold(bucket("five_hour", reset: -80, window: fiveHours), bucket("five_hour", reset: 17_850, window: fiveHours)), 2, "The two windows overlap")
    }

    func testUnrelatedPortableAccountDoesNotBlockLocalComponent() {
        let x = reading("x", on: "A", local: false, buckets: [bucket(reset: 20_000)])
        let b = reading("b", on: "B", buckets: [bucket()])
        let c = reading("c", on: "C", buckets: [bucket()])
        let rows = SyncQuotaLayout.folded(snapshot([x, b, c], annotatingDevices: ["A"]))
        XCTAssertEqual(rows.map(\.id), [b.id, x.id])
        XCTAssertEqual(rows.map(\.allAccountIDs), [[b.id, c.id], [x.id]])
    }

    func testSameSecondTieProducesTheSameRowsForEveryPermutation() {
        let a = reading("a", on: "A", buckets: [bucket(), bucket("short", reset: nil)])
        let b = reading("b", on: "B", buckets: [bucket(), bucket("short", reset: 100, window: 200)])
        let c = reading("c", on: "C", buckets: [bucket(reset: 20_000), bucket("short", reset: nil)])
        let expected = SyncQuotaLayout.folded([a, b, c])
        XCTAssertEqual(expected.map(\.id), [a.id, c.id])
        for permutation in [[a, b, c], [a, c, b], [b, a, c], [b, c, a], [c, a, b], [c, b, a]] {
            XCTAssertEqual(SyncQuotaLayout.folded(permutation), expected)
        }
    }

    func testShortRolloverIsNotEvidenceAndRoundedBoundaryCanBeSkipped() {
        let before = bucket("short", reset: -90, window: 60)
        let after = bucket("short", reset: -30, window: 60)
        let a = reading("a", on: "A", at: -91, buckets: [before])
        let b = reading("b", on: "B", at: -89, buckets: [after])
        XCTAssertEqual(SyncQuotaLayout.folded([a, b]).count, 2)
        XCTAssertEqual(SyncQuotaLayout.folded([a.with(buckets: [before, bucket()]),
                                               b.with(buckets: [after, bucket()])]).count, 1)

        let old = bucket("long", reset: -60, window: fiveHours)
        let new = bucket("long", reset: 17_900, window: fiveHours)
        let c = reading("c", on: "C", at: -70, buckets: [old, bucket()])
        let d = reading("d", on: "D", at: -10, buckets: [new, bucket()])
        XCTAssertEqual(SyncQuotaLayout.folded([c, d]).count, 1, "The inferred start is 30 seconds before the older read")
        let roundedAhead = bucket("long", reset: 18_020, window: fiveHours)
        XCTAssertEqual(SyncQuotaLayout.folded([c, d.with(buckets: [roundedAhead, bucket()])]).count, 1,
                       "The inferred start is 30 seconds after the newer read")
    }

    func testSavedLimitIDsResolveAcrossLocalAndPortableIDChanges() throws {
        let b = reading("b", on: "B", buckets: [bucket()])
        let c = reading("c", on: "C", buckets: [bucket()])
        let a = reading("a", on: "A", buckets: [bucket()])
        let portable = reading("p", on: "D", local: false, buckets: [bucket()])
        for (readings, chosen) in [([b, c], b), ([b, c, a], a), ([b, c, a, portable], portable)] {
            let row = try XCTUnwrap(SyncQuotaLayout.folded(snapshot(readings, annotatingDevices: ["D"])).first)
            XCTAssertEqual(row.allAccountIDs, Set(readings.map(\.id)))
            for reading in readings { XCTAssertEqual(row.resolveLimitID(reading.id + "/weekly"), chosen.id + "/weekly") }
            XCTAssertNil(row.resolveLimitID(b.id + "/missing"))
        }
    }

    func testPrefoldedLayoutPreservesAliasesPoolAndForecastInput() throws {
        let portable = reading("portable", on: "A", tool: .grok, local: false,
                               buckets: [bucket(window: 604_800), bucket("extra")])
        let local = reading("local", on: "B", at: -10, tool: .grok,
                            buckets: [bucket(window: 604_800, used: 90), bucket("extra")])
        let cursor = reading("cursor", on: "B", tool: .cursor, buckets: [bucket("models")])
        let pool = try XCTUnwrap(SyncQuotaSharedPool(name: SyncQuotaSharedPool.xSubscriptionName,
            row: .init(tool: .grok, account: local.account, bucket: "weekly"),
            members: [.init(tool: .cursor, account: cursor.account)])).published(by: "B")
        let folds = SyncQuotaLayout.folded(snapshot([portable, local, cursor], annotatingDevices: ["A"])).map { row in
            row.withDisplayedBuckets(row.account.buckets.filter { $0.id != "extra" })
        }
        let layout = SyncQuotaLayout.make(foldedAccounts: folds, presentation: nil, sharedPools: [pool], now: now)
        let member = try XCTUnwrap(layout.primary.first { $0.representative == .grok }?.members.first)
        XCTAssertEqual(member.sharedPool, pool)
        XCTAssertTrue(member.matchesAccountID(pool.row.accountID))
        XCTAssertEqual(member.rows.map(\.id), [portable.id + "/weekly"])
        XCTAssertEqual(layout.resolveLimitID(local.id + "/weekly"), portable.id + "/weekly")
        XCTAssertNil(layout.resolveLimitID(local.id + "/extra"))
        XCTAssertNil(layout.resolveLimitID(cursor.id + "/models"))
        XCTAssertEqual(member.collapsedCopies, 1)
        XCTAssertEqual(member.forecastInput(forBucketID: "weekly")?.account, portable)
        XCTAssertEqual(member.forecastInput(forBucketID: "weekly")?.bucket.usedPercent, 35)
        XCTAssertNil(member.forecastInput(forBucketID: "extra"))
    }

    func testExpiredIdentityForecastFallsBackToDisplayedBucketWithoutLanes() throws {
        let portable = reading("portable", on: "A", at: -200, local: false,
                               buckets: [bucket("short", reset: -100, window: fiveHours), bucket()])
        let local = reading("local", on: "B", at: -10,
                            buckets: [bucket("short", reset: 17_900, window: fiveHours, used: 90), bucket()])
        let primaryLane = try lane(for: portable)
        let localLane = try lane(for: local)
        let lanes = SyncViewQuotaForecastLanes(byDevice: [
            "A": [primaryLane.id: primaryLane], "B": [localLane.id: localLane],
        ])
        let layout = SyncQuotaLayout.make(snapshot([local, portable], annotatingDevices: ["A"]), now: now)
        let member = try XCTUnwrap(layout.primary.first?.members.first)
        XCTAssertEqual(member.collapsedCopies, 1)
        let heatmap = UsageHeatmap(tool: .gemini, cells: Array(repeating: Array(repeating: 1, count: 24), count: 7),
                                   totalTokens: 168)
        let activity = QuotaActivityContext(heatmap: heatmap)
        let result = try XCTUnwrap(member.forecast(forBucketID: "short", lanes: lanes, activity: activity,
                                                   now: now, allowsPostResetGrace: true))
        let expected = SyncViewerPayloads.quotaForecast(account: member.account, bucket: local.buckets[0],
                                                        lanes: .empty, activity: activity, now: now,
                                                        allowsPostResetGrace: true)
        XCTAssertNotNil(expected.forecast)
        XCTAssertEqual(result, expected)
        XCTAssertEqual(result.forecast?.diagnostics.activityCoveragePercent, 100)
        XCTAssertTrue(result.evidence.observations.isEmpty)
    }

    func testExpiredSameDeviceAccountBlocksOtherwiseAgreeingComponent() {
        let month = 30 * 86_400
        let expired = bucket("mimo.month", reset: -120, window: month)
        let current = bucket("mimo.month", reset: Double(month) - 120, window: month)
        let x = reading("x", on: "A", at: -100, tool: .mimo, buckets: [current])
        let oldY = reading("y-old", on: "A", at: -200, tool: .mimo, buckets: [expired])
        let newY = reading("y-new", on: "B", at: -20, tool: .mimo, buckets: [current])
        XCTAssertEqual(SyncQuotaLayout.folded([x, newY]).count, 1)
        XCTAssertEqual(SyncQuotaLayout.folded([x, oldY, newY]).count, 3)
    }

    func testExpiredSecondPortableAccountBlocksMixedComponent() {
        let primary = reading("p1", on: "A", at: -90, local: false, buckets: [bucket(window: fiveHours)])
        let expired = reading("p2", on: "B", at: -250, local: false,
                              buckets: [bucket(reset: -100, window: fiveHours)])
        let local = reading("local", on: "C", at: -20, buckets: [bucket(window: fiveHours)])
        XCTAssertEqual(SyncQuotaLayout.folded(snapshot([primary, local], annotatingDevices: ["A"])).count, 1)
        XCTAssertEqual(SyncQuotaLayout.folded(snapshot([primary, expired, local], annotatingDevices: ["A", "B"])).count, 3)
    }

    func testUnrelatedLiveConflictsAndAnUnrelatedStaleReadingDoNotBlockLocalPair() {
        let a = reading("a", on: "A", at: -90, buckets: [bucket(window: fiveHours)])
        let b = reading("b", on: "B", at: -20, buckets: [bucket(window: fiveHours)])
        let sameDevice = reading("p", on: "A", local: false, buckets: [bucket(reset: 20_000, window: fiveHours)])
        let other = reading("q", on: "D", local: false, buckets: [bucket(reset: 30_000, window: fiveHours)])
        let stale = reading("c", on: "C", at: -250, buckets: [bucket(reset: -100, window: fiveHours)])
        for outsiders in [[sameDevice], [sameDevice, other], [stale]] {
            let rows = SyncQuotaLayout.folded(snapshot([a, b] + outsiders, annotatingDevices: ["A", "D"]))
            XCTAssertEqual(rows.count, 1 + outsiders.count)
            XCTAssertEqual(rows.first?.allAccountIDs, [a.id, b.id])
        }
    }

    func testMixedFoldRequiresProvenanceAndFilteringPreservesIt() {
        let portable = reading("portable", on: "B", local: false, buckets: [bucket()])
        let local = reading("local", on: "A", buckets: [bucket()])
        let missing = SyncViewQuota(accounts: [portable, local], annotatingDevices: ["B"])
        XCTAssertEqual(SyncQuotaLayout.folded(missing).count, 2)
        XCTAssertEqual(SyncQuotaLayout.folded(missing.accounts, annotatingDevices: missing.annotatingDevices).count, 2)
        XCTAssertEqual(SyncQuotaLayout.make(accounts: missing.accounts, presentation: nil, now: now,
                                            annotatingDevices: ["B"]).primary.first?.members.count, 2)
        let connected = snapshot(missing.accounts, annotatingDevices: ["B"]).with(accounts: [local, portable])
        XCTAssertEqual(SyncQuotaLayout.folded(connected).count, 1)
        let overlap = SyncViewQuota(accounts: missing.accounts, annotatingDevices: ["B"],
                                    readingDevicesByAccountID: [portable.id: ["A", "B"]])
        XCTAssertEqual(SyncQuotaLayout.folded(overlap.with(accounts: missing.accounts)).count, 2)
    }

    func testMatchingAlreadyExpiredResetsCorroborateAloneAndWithLiveBucket() {
        let month = 30 * 86_400
        let expired = bucket("mimo.month", reset: -86_400, window: month)
        let a = reading("a", on: "A", at: -200, tool: .mimo, buckets: [expired])
        let b = reading("b", on: "B", at: -20, tool: .mimo, buckets: [expired])

        XCTAssertEqual(SyncQuotaLayout.folded([a, b]).count, 1)
        XCTAssertEqual(SyncQuotaLayout.folded([a.with(buckets: [expired, bucket()]),
                                               b.with(buckets: [expired, bucket()])]).count, 1)

        let rounded = bucket("short", reset: -200, window: 60)
        let earlierReset = bucket("short", reset: -260, window: 60)
        XCTAssertEqual(SyncQuotaLayout.folded([a.with(buckets: [earlierReset]), b.with(buckets: [rounded])]).count, 1)
    }

    func testRolloverWithEitherWindowLengthMissingIsNotEvidence() {
        for (beforeLength, afterLength) in [(nil, 60), (60, nil), (nil, nil)] as [(Int?, Int?)] {
            let a = reading("a", on: "A", at: -91, buckets: [bucket("short", reset: -90, window: beforeLength)])
            let b = reading("b", on: "B", at: -89, buckets: [bucket("short", reset: -30, window: afterLength)])
            XCTAssertEqual(SyncQuotaLayout.folded([a, b]).count, 2)
            XCTAssertEqual(SyncQuotaLayout.folded([a.with(buckets: a.buckets + [bucket()]),
                                                   b.with(buckets: b.buckets + [bucket()])]).count, 1)
        }
    }

    func testKnownWindowLengthStillExposesAConflictWhenTheOtherReadingOmitsIt() {
        // The older reset fell between the reads, but the newer window began long
        // before it: not a rollover, so the weekly agreement must not fold the pair.
        for (beforeLength, afterLength) in [(nil, 18_000), (18_000, nil)] as [(Int?, Int?)] {
            let a = reading("a", on: "A", at: -91, buckets: [bucket("short", reset: -90, window: beforeLength), bucket()])
            let b = reading("b", on: "B", at: -89, buckets: [bucket("short", reset: 9_000, window: afterLength), bucket()])
            XCTAssertEqual(SyncQuotaLayout.folded([a, b]).count, 2)
        }
    }

    func testDisplayedNotStartedWindowHasNoForecastDespiteTheIdentityReading() throws {
        let portable = reading("portable", on: "A", at: -200, local: false,
                               buckets: [bucket("short", reset: -100, window: fiveHours, used: 60), bucket()])
        let local = reading("local", on: "B", at: -10,
                            buckets: [bucket("short", reset: nil, window: fiveHours, notStarted: true, used: 0), bucket()])
        let primaryLane = try lane(for: portable)
        let layout = SyncQuotaLayout.make(snapshot([local, portable], annotatingDevices: ["A"]), now: now)
        let member = try XCTUnwrap(layout.primary.first?.members.first)
        XCTAssertEqual(member.collapsedCopies, 1)
        let result = try XCTUnwrap(member.forecast(forBucketID: "short",
            lanes: .init(byDevice: ["A": [primaryLane.id: primaryLane]]), now: now, allowsPostResetGrace: true))
        XCTAssertNil(result.forecast)
    }

    func testLocalFoldForecastUsesNewestDisplayedReadingWithoutLanes() throws {
        let a = reading("a", on: "A", at: -3600, buckets: [bucket(window: 604_800, used: 20)])
        let b = reading("b", on: "B", at: -10, buckets: [bucket(window: 604_800, used: 85)])
        let injectedLane = try lane(for: a)
        let member = try XCTUnwrap(SyncQuotaLayout.make(SyncViewQuota(accounts: [a, b]), now: now)
            .primary.first?.members.first)
        let forecast = try XCTUnwrap(member.forecast(forBucketID: "weekly",
            lanes: .init(byDevice: ["A": [injectedLane.id: injectedLane]]), now: now))
        XCTAssertEqual(member.account.id, a.id)
        XCTAssertEqual(forecast.bucket.usedPercent, 85)
        XCTAssertEqual(forecast.evaluatedAt, b.fetchedAt)
        XCTAssertNotNil(forecast.forecast)
        XCTAssertTrue(forecast.evidence.observations.isEmpty)
    }

    func testFailedColdStartPreservesPortableEvidenceForPoolDetails() throws {
        let grok = reading("grok", on: "A", at: -500, tool: .grok, local: false,
                           buckets: [bucket(reset: -200, window: fiveHours, used: 40)])
        let cursor = reading("cursor", on: "A", tool: .cursor, buckets: [bucket(used: 42.5)])
        let pool = try XCTUnwrap(SyncQuotaSharedPool(name: SyncQuotaSharedPool.xSubscriptionName,
            row: .init(tool: .grok, account: grok.account, bucket: "weekly"),
            percentFrom: .init(tool: .cursor, account: cursor.account, bucket: "weekly"), members: []))
        let member = try XCTUnwrap(SyncQuotaLayout.make(accounts: [grok, cursor], presentation: nil,
                                                       sharedPools: [pool], now: now)
            .primary.first { $0.representative == .grok }?.members.first)
        let history = try lane(for: grok)
        let forecast = try XCTUnwrap(member.forecast(forBucketID: "weekly",
            lanes: .init(byDevice: ["A": [history.id: history]]), now: now))
        XCTAssertEqual(member.rows.first?.bucket.usedPercent, 42.5)
        XCTAssertEqual(forecast.bucket.usedPercent, 40)
        XCTAssertNil(forecast.forecast)
        XCTAssertEqual(forecast.evidence.observations.map(\.usedPercent), [40])
    }

    func testDisplayCopiesPreserveNotStartedRollingAndShareFields() {
        let source = bucket("five_hour", window: fiveHours, rolling: true, notStarted: true)
        let copy = source.with(usedPercent: 80)
        XCTAssertEqual(copy.with(usedPercent: 35), source)
        let account = reading("a", on: "A", buckets: [source])
        XCTAssertEqual(account.with(buckets: []).with(buckets: [source]), account)
    }
}

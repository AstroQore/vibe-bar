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

    func testDistinctPortableTagsNeverFoldEvenWithAnAgreeingLocalCopy() {
        let a = reading("portable-a", on: "A", local: false, buckets: [bucket()])
        let b = reading("portable-b", on: "B", local: false, buckets: [bucket()])
        let c = reading("local", on: "C", buckets: [bucket()])
        let devices: Set<String> = ["A", "B"]
        XCTAssertEqual(SyncQuotaLayout.folded([a, b], annotatingDevices: devices).map(\.readings), [[a], [b]])
        XCTAssertEqual(SyncQuotaLayout.folded([a, b, c], annotatingDevices: devices).map(\.readings), [[a], [b], [c]])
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
        let quota = SyncViewQuota(accounts: [olderLocal, portable, newest], annotatingDevices: ["A"])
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

        func lane(for reading: SyncViewQuotaAccount) throws -> SyncQuotaForecast.Lane {
            let input = try XCTUnwrap(reading.buckets.first)
            let used = try XCTUnwrap(input.usedPercent)
            let point = FillTimelinePoint(accountId: reading.account, tool: reading.tool, bucketId: input.id,
                                          slotStart: reading.fetchedAt, usedPercent: used, sampledAt: reading.fetchedAt,
                                          resetAt: input.resetAt, rawWindowSeconds: input.windowSeconds)
            return SyncQuotaForecast.Lane(tool: reading.tool, account: reading.account, bucket: input.id,
                                          evidence: .init(observations: [point]), now: Int64(now.timeIntervalSince1970))
        }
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
        XCTAssertEqual(SyncQuotaLayout.folded([portable, local], annotatingDevices: ["B"]).count, 2)
        let conflicting = local.with(buckets: [bucket(reset: 10_061)])
        XCTAssertEqual(SyncQuotaLayout.folded([portable, conflicting], annotatingDevices: ["A"]).count, 2)
        let sameDevice = reading("other", on: "A", buckets: [bucket()])
        XCTAssertEqual(SyncQuotaLayout.folded([portable, sameDevice, local], annotatingDevices: ["A"]).count, 3)
    }

    func testDisplayIDStaysStableAcrossFreshnessAndInputOrderChanges() {
        for portable in [false, true] {
            let tag = portable ? "z" : "a"
            for (aTime, bTime) in [(-10.0, -50.0), (-50, -10), (-10, -10)] {
                let a = reading(tag, on: "A", at: aTime, local: !portable, buckets: [bucket()])
                let b = reading("b", on: "B", at: bTime, buckets: [bucket()])
                let input = aTime < bTime ? [b, a] : [a, b]
                let rows = SyncQuotaLayout.folded(input, annotatingDevices: ["A"])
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
        XCTAssertEqual(fold(ended, bucket("five_hour", reset: 17_900)), 2, "Unknown new window start")
        XCTAssertEqual(fold(bucket("five_hour", reset: -90), began), 2, "The two windows overlap")
    }

    func testDisplayCopiesPreserveNotStartedRollingAndShareFields() {
        let source = bucket("five_hour", window: fiveHours, rolling: true, notStarted: true)
        let copy = source.with(usedPercent: 80)
        XCTAssertEqual(copy.with(usedPercent: 35), source)
        let account = reading("a", on: "A", buckets: [source])
        XCTAssertEqual(account.with(buckets: []).with(buckets: [source]), account)
    }
}

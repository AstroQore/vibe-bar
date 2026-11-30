import XCTest
@testable import VibeBarCore

final class QuotaProductLocalUsageTests: XCTestCase {
    private let reset = Date(timeIntervalSince1970: 1_800_000_000)
    private var start: Date { reset.addingTimeInterval(-604_800) }

    private func bucket(
        _ id: String = "weekly",
        used: Double = 40,
        window: Int? = 604_800,
        notStarted: Bool = false,
        rolling: Bool = false,
        shares: [QuotaBucketShare]? = nil
    ) -> QuotaBucket {
        QuotaBucket(id: id, title: "Weekly", shortLabel: id, usedPercent: used, resetAt: reset,
                    rawWindowSeconds: window, hasRollingReset: rolling, shares: shares, notStarted: notStarted)
    }

    private func usage(
        requests: Int = 12,
        unpriced: Int = 0,
        tokens: Int64 = 3_000_000,
        costMicros: Int64 = 4_500_000,
        earliest: Date? = nil,
        floor: String? = nil
    ) -> QuotaWindowLedgerUsage {
        QuotaWindowLedgerUsage(
            requests: requests, unpricedRequests: unpriced, tokens: tokens, costMicros: costMicros,
            earliestUsageAt: earliest ?? start.addingTimeInterval(-86_400), detailFloorDay: floor,
            windowStartDay: "2027-01-08"
        )
    }

    // MARK: - Which products have a harness

    func testOnlyExactProductHarnessPairsMatch() {
        XCTAssertEqual(QuotaProductHarnessTable.harness(tool: .claude, bucketId: "weekly", product: "Claude Code"), .claudeCode)
        XCTAssertEqual(QuotaProductHarnessTable.harness(tool: .grok, bucketId: "weekly", product: "grok build"), .grokBuild)
        // A product the provider names but no local harness is.
        XCTAssertNil(QuotaProductHarnessTable.harness(tool: .claude, bucketId: "weekly", product: "Claude Duet"))
        XCTAssertNil(QuotaProductHarnessTable.harness(tool: .grok, bucketId: "weekly", product: "Grok Bot"))
        XCTAssertNil(QuotaProductHarnessTable.harness(tool: .grok, bucketId: "weekly", product: "Bugbot"))
        XCTAssertNil(QuotaProductHarnessTable.harness(tool: .grok, bucketId: "weekly", product: "Cursor"))
        // The right name on the wrong pool.
        XCTAssertNil(QuotaProductHarnessTable.harness(tool: .claude, bucketId: "five_hour", product: "Claude Code"))
        XCTAssertNil(QuotaProductHarnessTable.harness(tool: .grok, bucketId: "weekly", product: "Claude Code"))
    }

    func testMatchesFollowTheSplitAndReadLegacyLabels() {
        let grok = bucket(shares: [
            QuotaBucketShare(label: "Grok Bot", usedPercent: 15),
            QuotaBucketShare(label: "Build", usedPercent: 22),
            QuotaBucketShare(label: "Grok Build", usedPercent: 1),
            QuotaBucketShare(label: "Bugbot", usedPercent: 7),
        ])
        let matches = QuotaProductHarnessTable.matches(tool: .grok, bucket: grok)
        XCTAssertEqual(matches.map(\.product), ["Grok Build"])
        XCTAssertEqual(matches.map(\.harness), [.grokBuild])

        let unused = bucket(shares: [QuotaBucketShare(label: "Claude Code", usedPercent: 0)])
        XCTAssertTrue(QuotaProductHarnessTable.matches(tool: .claude, bucket: unused).isEmpty)
        XCTAssertTrue(QuotaProductHarnessTable.matches(tool: .claude, bucket: bucket()).isEmpty)
    }

    // MARK: - When a local figure can be given

    func testCountingFromFollowsTheEstimateGates() {
        func from(_ b: QuotaBucket, privacy: Bool = false, shared: Bool = false,
                  counting: QuotaCapacityEstimator.CountingStart? = nil) -> Date? {
            QuotaProductLocalUsage.countingFrom(
                bucket: b, privacyMode: privacy, sharedWithOtherAccount: shared,
                countingStart: counting ?? .from(start)
            )
        }
        XCTAssertEqual(from(bucket()), start)
        // A refill a day in moves the start; one recorded before the window does not.
        XCTAssertEqual(from(bucket(), counting: .from(start.addingTimeInterval(86_400))), start.addingTimeInterval(86_400))
        XCTAssertEqual(from(bucket(), counting: .from(start.addingTimeInterval(-3_600))), start)
        // Dividing is not involved, so neither low use nor a full window stops it.
        XCTAssertEqual(from(bucket(used: 1)), start)
        XCTAssertEqual(from(bucket(used: 100)), start)

        XCTAssertNil(from(bucket(), privacy: true))
        XCTAssertNil(from(bucket(), shared: true))
        XCTAssertNil(from(bucket(), counting: .refillTimeUnknown))
        XCTAssertNil(from(bucket(used: 0, notStarted: true)))
        XCTAssertNil(from(bucket(window: nil)))
        XCTAssertNil(from(bucket(rolling: true)))
    }

    func testMakeKeepsTheLedgerFigureUnscaled() {
        let local = QuotaProductLocalUsage.make(usage: usage(), countingFrom: start)
        XCTAssertEqual(local?.tokens, 3_000_000)
        XCTAssertEqual(local?.costUSD ?? 0, 4.5, accuracy: 1e-9)

        XCTAssertNil(QuotaProductLocalUsage.make(usage: usage(unpriced: 2), countingFrom: start)?.costUSD)
        XCTAssertNotNil(QuotaProductLocalUsage.make(usage: usage(unpriced: 2), countingFrom: start)?.tokens)
    }

    func testMakeSaysNothingWithoutCoverageOrUsage() {
        XCTAssertNil(QuotaProductLocalUsage.make(usage: nil, countingFrom: start))
        XCTAssertNil(QuotaProductLocalUsage.make(usage: usage(requests: 0, tokens: 0), countingFrom: start))
        // The ledger begins after the counting start.
        XCTAssertNil(QuotaProductLocalUsage.make(usage: usage(earliest: start.addingTimeInterval(3_600)), countingFrom: start))
        // Within the slack a first request is the window's own start.
        XCTAssertNotNil(QuotaProductLocalUsage.make(usage: usage(earliest: start.addingTimeInterval(60)), countingFrom: start))
        // The start falls in days already folded into rollups.
        XCTAssertNil(QuotaProductLocalUsage.make(usage: usage(floor: "2027-01-08"), countingFrom: start))
        XCTAssertNotNil(QuotaProductLocalUsage.make(usage: usage(floor: "2027-01-07"), countingFrom: start))
    }
}

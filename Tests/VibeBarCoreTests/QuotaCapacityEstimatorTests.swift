import XCTest
@testable import VibeBarCore

final class QuotaCapacityEstimatorTests: XCTestCase {
    private let reset = Date(timeIntervalSince1970: 1_800_000_000)

    private func bucket(
        _ id: String = "weekly",
        used: Double = 20,
        resetAt: Date? = nil,
        window: Int? = 604_800,
        notStarted: Bool = false
    ) -> QuotaBucket {
        QuotaBucket(id: id, title: "Weekly", shortLabel: id, usedPercent: used,
                    resetAt: resetAt ?? reset, rawWindowSeconds: window, notStarted: notStarted)
    }

    private var start: Date { reset.addingTimeInterval(-604_800) }

    private func usage(
        requests: Int = 10,
        unpriced: Int = 0,
        tokens: Int64 = 1_000_000,
        costMicros: Int64 = 2_000_000,
        earliest: Date? = nil,
        floor: String? = nil,
        startDay: String = "2027-01-08"
    ) -> QuotaWindowLedgerUsage {
        QuotaWindowLedgerUsage(
            requests: requests, unpricedRequests: unpriced, tokens: tokens, costMicros: costMicros,
            earliestUsageAt: earliest ?? start.addingTimeInterval(-86_400), detailFloorDay: floor,
            windowStartDay: startDay
        )
    }

    func testWindowStartIsResetMinusWindow() {
        XCTAssertEqual(QuotaCapacityEstimator.windowStart(for: bucket()), start)
        XCTAssertNil(QuotaCapacityEstimator.windowStart(for: bucket(window: nil)))
    }

    func testReliableEstimateScalesByUsedShare() {
        let estimate = QuotaCapacityEstimator.estimate(tool: .codex, bucket: bucket(used: 20), usage: usage(), privacyMode: false)
        XCTAssertTrue(estimate.isReliable)
        XCTAssertEqual(estimate.tokens, 4_761_904)
        XCTAssertEqual(estimate.costUSD ?? 0, 200.0 / 21, accuracy: 1e-9)
        XCTAssertEqual(estimate.windowStart, start)
    }

    func testUnpricedRowsDropTheCostOnly() {
        let estimate = QuotaCapacityEstimator.estimate(
            tool: .codex, bucket: bucket(), usage: usage(unpriced: 1), privacyMode: false
        )
        XCTAssertNotNil(estimate.tokens)
        XCTAssertNil(estimate.costUSD)
    }

    func testEveryUnreliableReason() {
        func reason(_ b: QuotaBucket, _ u: QuotaWindowLedgerUsage?, tool: ToolType = .codex, privacy: Bool = false)
            -> QuotaCapacityEstimate.UnreliableReason? {
            QuotaCapacityEstimator.estimate(tool: tool, bucket: b, usage: u, privacyMode: privacy).unreliableReason
        }
        XCTAssertEqual(reason(bucket(used: 4.9), usage()), .lowUsage)
        XCTAssertEqual(reason(bucket(used: 100), usage()), .limitReached)
        XCTAssertEqual(reason(bucket(window: nil), usage()), .windowStartUnknown)
        XCTAssertEqual(reason(QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "w", usedPercent: 20,
                                          resetAt: nil, rawWindowSeconds: 604_800), usage()), .windowStartUnknown)
        XCTAssertEqual(reason(bucket(used: 0, notStarted: true), usage()), .notStarted)
        XCTAssertEqual(reason(bucket("gpt_5_3_codex_spark_weekly"), usage(), tool: .codex), .attributionUnknown)
        XCTAssertEqual(reason(bucket("weekly_design"), usage(), tool: .claude), .attributionUnknown)
        XCTAssertEqual(reason(bucket(), usage(), privacy: true), .privacyMode)
        XCTAssertEqual(reason(bucket(), nil), .ledgerUnavailable)
        XCTAssertEqual(reason(bucket(), usage(requests: 0, tokens: 0)), .noAttributedUsage)
    }

    func testLedgerCoverage() {
        // The ledger begins after the window did.
        XCTAssertEqual(
            QuotaCapacityEstimator.estimate(tool: .codex, bucket: bucket(),
                                            usage: usage(earliest: start.addingTimeInterval(3_600)),
                                            privacyMode: false).unreliableReason,
            .ledgerCoverage
        )
        // A window started by this Mac's first request is covered.
        XCTAssertTrue(
            QuotaCapacityEstimator.estimate(tool: .codex, bucket: bucket(),
                                            usage: usage(earliest: start.addingTimeInterval(30)),
                                            privacyMode: false).isReliable
        )
        // Nothing ever ingested.
        var none = usage()
        none.earliestUsageAt = nil
        XCTAssertEqual(
            QuotaCapacityEstimator.estimate(tool: .codex, bucket: bucket(), usage: none, privacyMode: false).unreliableReason,
            .ledgerCoverage
        )
        // The start falls in a day already folded into daily rollups.
        XCTAssertEqual(
            QuotaCapacityEstimator.estimate(tool: .codex, bucket: bucket(),
                                            usage: usage(floor: "2027-01-08", startDay: "2027-01-08"),
                                            privacyMode: false).unreliableReason,
            .ledgerCoverage
        )
        XCTAssertTrue(
            QuotaCapacityEstimator.estimate(tool: .codex, bucket: bucket(),
                                            usage: usage(floor: "2027-01-07", startDay: "2027-01-08"),
                                            privacyMode: false).isReliable
        )
    }

    func testAttributionTable() {
        let codex = QuotaCapacityAttributionTable.attribution(tool: .codex, bucketId: "weekly")
        XCTAssertEqual(codex?.ledgerTool, .codex)
        XCTAssertEqual(Set(codex?.harnesses ?? []), [.codex, .chatgptWork])
        XCTAssertNil(codex?.modelSubstrings)
        XCTAssertEqual(QuotaCapacityAttributionTable.attribution(tool: .claude, bucketId: "weekly_opus")?.modelSubstrings, ["opus"])
        XCTAssertEqual(QuotaCapacityAttributionTable.attribution(tool: .antigravity, bucketId: "claude_gpt_weekly")?.modelSubstrings,
                       ["claude", "gpt"])
        XCTAssertNil(QuotaCapacityAttributionTable.attribution(tool: .gemini, bucketId: "weekly"))
        // Every attributed harness draws on the tool the row names.
        for entry in QuotaCapacityAttributionTable.entries {
            for harness in entry.attribution.harnesses {
                XCTAssertEqual(harness.quotaTool, entry.attribution.ledgerTool, "\(entry.tool) \(entry.bucketId)")
            }
        }
    }

    // MARK: - Ledger query

    func testLedgerQueryAttributesByHarnessModelAndWindow() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("Capacity")
        defer { try? FileManager.default.removeItem(at: directory) }
        let windowStart = Date(timeIntervalSince1970: 1_700_000_000)
        let early = UsageLedgerFixtures.event(date: windowStart.addingTimeInterval(-600), model: "claude-opus-4-8",
                                              input: 1, output: 1, messageId: "m0", harness: .claudeCode)
        let opus = UsageLedgerFixtures.event(date: windowStart.addingTimeInterval(60), model: "claude-opus-4-8",
                                             input: 100, output: 50, messageId: "m1", harness: .claudeCode)
        let sonnet = UsageLedgerFixtures.event(date: windowStart.addingTimeInterval(120), model: "claude-sonnet-4-6",
                                               input: 1_000, output: 500, messageId: "m2", harness: .claudeCowork)
        try await ledger.ingest(UsageLedgerFixtures.batch(
            tool: .claude,
            path: "/Users/example/.claude/projects/a/session.jsonl",
            events: [early, opus, sonnet].map { UsageLedgerFixtures.priced($0, costUSD: 1) }
        ))
        let end = windowStart.addingTimeInterval(604_800)
        let all = try await ledger.quotaWindowUsage(tool: .claude, harnesses: [.claudeCode, .claudeCowork],
                                                    modelSubstrings: nil, from: windowStart, to: end)
        XCTAssertEqual(all.requests, 2)
        XCTAssertEqual(all.tokens, 1_650)
        XCTAssertEqual(all.costMicros, 2_000_000)
        XCTAssertEqual(all.earliestUsageAt, windowStart.addingTimeInterval(-600))

        let opusOnly = try await ledger.quotaWindowUsage(tool: .claude, harnesses: [.claudeCode, .claudeCowork],
                                                         modelSubstrings: ["opus"], from: windowStart, to: end)
        XCTAssertEqual(opusOnly.requests, 1)
        XCTAssertEqual(opusOnly.tokens, 150)

        let codeOnly = try await ledger.quotaWindowUsage(tool: .claude, harnesses: [.claudeCode],
                                                         modelSubstrings: nil, from: windowStart, to: end)
        XCTAssertEqual(codeOnly.requests, 1)

        let otherTool = try await ledger.quotaWindowUsage(tool: .codex, harnesses: [.codex],
                                                          modelSubstrings: nil, from: windowStart, to: end)
        XCTAssertEqual(otherTool.requests, 0)
        XCTAssertNil(otherTool.earliestUsageAt)
    }

    // MARK: - Several accounts of one provider

    private func account(_ id: String, tool: ToolType = .codex, buckets: [QuotaBucket], queriedAt: Date? = nil) -> AccountQuota {
        AccountQuota(accountId: id, tool: tool, buckets: buckets, queriedAt: queriedAt ?? reset.addingTimeInterval(-3_600))
    }

    private func shared(_ id: String, among accounts: [AccountQuota], bucket b: QuotaBucket? = nil) -> Bool {
        let target = b ?? bucket()
        return QuotaCapacityEstimator.hasOverlappingAccount(
            accountId: id, tool: .codex,
            windowStart: QuotaCapacityEstimator.windowStart(for: target)!, windowEnd: target.resetAt!,
            accounts: accounts
        )
    }

    func testSingleAccountStillEstimates() {
        let accounts = [account("a", buckets: [bucket()])]
        let isShared = shared("a", among: accounts)
        XCTAssertFalse(isShared)
        XCTAssertTrue(QuotaCapacityEstimator.estimate(tool: .codex, bucket: bucket(), usage: usage(),
                                                      privacyMode: false, sharedWithOtherAccount: isShared).isReliable)
    }

    func testTwoAccountsWithOverlappingWindowsBothGetNoEstimate() {
        let other = bucket(resetAt: reset.addingTimeInterval(2 * 86_400))
        let accounts = [account("a", buckets: [bucket()]), account("b", buckets: [other])]
        XCTAssertTrue(shared("a", among: accounts))
        XCTAssertTrue(shared("b", among: accounts, bucket: other))
        let estimate = QuotaCapacityEstimator.estimate(tool: .codex, bucket: bucket(), usage: usage(),
                                                       privacyMode: false, sharedWithOtherAccount: true)
        XCTAssertEqual(estimate.unreliableReason, .multipleAccounts)
        XCTAssertNil(estimate.tokens)
    }

    func testAnotherAccountWithoutARunningWindowDoesNotCount() {
        let unstarted = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "w", usedPercent: 0,
                                    resetAt: reset, rawWindowSeconds: 604_800, notStarted: true)
        let noReset = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "w", usedPercent: 0,
                                  rawWindowSeconds: 604_800)
        let disjoint = bucket(resetAt: start.addingTimeInterval(-3_600))
        XCTAssertFalse(shared("a", among: [account("a", buckets: [bucket()]), account("b", buckets: [unstarted])]))
        XCTAssertFalse(shared("a", among: [account("a", buckets: [bucket()]), account("b", buckets: [noReset])]))
        XCTAssertFalse(shared("a", among: [account("a", buckets: [bucket()]), account("b", buckets: [])]))
        XCTAssertFalse(shared("a", among: [account("a", buckets: [bucket()]),
                                           account("b", buckets: [disjoint], queriedAt: start.addingTimeInterval(-7_200))]))
        // Read before this window began: not in use alongside it.
        XCTAssertFalse(shared("a", among: [account("a", buckets: [bucket()]),
                                           account("b", buckets: [bucket()], queriedAt: start.addingTimeInterval(-60))]))
        // Another provider's account never counts.
        XCTAssertFalse(shared("a", among: [account("a", buckets: [bucket()]), account("b", tool: .claude, buckets: [bucket()])]))
    }
}

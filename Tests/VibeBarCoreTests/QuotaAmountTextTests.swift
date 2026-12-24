import XCTest
@testable import VibeBarCore

final class QuotaAmountTextTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var restoreLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        restoreLanguage = AppLocalization.languageOverride
        AppLocalization.languageOverride = .english
    }

    override func tearDown() {
        AppLocalization.languageOverride = restoreLanguage
        super.tearDown()
    }

    private func bucket(_ amount: QuotaAmount?, percent: Double = 33, group: String? = nil,
                        quantity: QuotaQuantity? = nil) -> QuotaBucket {
        QuotaBucket(id: "b", title: "Monthly", shortLabel: "Monthly", usedPercent: percent,
                    resetAt: now, groupTitle: group, quantity: quantity, amount: amount)
    }

    private func caption(_ bucket: QuotaBucket, _ mode: DisplayMode, hidesMoney: Bool = false) -> String? {
        QuotaAmountText.caption(for: bucket, mode: mode, hidesMoney: hidesMoney)
    }

    // MARK: Wording

    func testMoneyFollowsTheDisplayModeAndTheLanguage() throws {
        let spend = bucket(QuotaAmount(used: 164.84, limit: 500, currencyCode: "USD"))
        XCTAssertEqual(caption(spend, .remaining), "$335.16 / $500.00 remaining")
        XCTAssertEqual(caption(spend, .used), "$164.84 / $500.00 used")

        AppLocalization.languageOverride = .simplifiedChinese
        let left = try XCTUnwrap(caption(spend, .remaining))
        let used = try XCTUnwrap(caption(spend, .used))
        XCTAssertTrue(left.hasPrefix("剩余 ") && left.contains("335.16") && left.hasSuffix("500.00"), left)
        XCTAssertTrue(used.hasPrefix("已用 ") && used.contains("164.84") && used.hasSuffix("500.00"), used)
    }

    func testCountsAreGroupedAndLongTokenBudgetsShortened() {
        let requests = bucket(QuotaAmount(used: 1_234, limit: 18_000))
        let tokens = bucket(QuotaAmount(used: 1_500_000_000, limit: 4_100_000_000))
        XCTAssertEqual(caption(requests, .used), "1,234 / 18,000 used")
        XCTAssertEqual(caption(tokens, .remaining), "2.6B / 4.1B remaining")
        AppLocalization.languageOverride = .simplifiedChinese
        XCTAssertEqual(caption(requests, .remaining), "剩余 16,766 / 18,000")
        XCTAssertEqual(caption(tokens, .remaining), "剩余 26亿 / 41亿")
    }

    func testPercentageOnlyBucketHasNoCaption() {
        XCTAssertNil(caption(bucket(nil), .remaining))
        XCTAssertNil(caption(bucket(nil), .used))
        XCTAssertNil(QuotaAmount(used: nil, limit: 100), "A missing count is unknown, not zero")
        XCTAssertNil(QuotaAmount(used: 1, limit: 0))
        XCTAssertNil(QuotaAmount(used: .nan, limit: 10))
    }

    func testExhaustedAndOverspentAllowances() {
        let empty = bucket(QuotaAmount(used: 100, limit: 100), percent: 100)
        XCTAssertEqual(caption(empty, .remaining), "0 / 100 remaining")
        XCTAssertEqual(caption(empty, .used), "100 / 100 used")

        let over = bucket(QuotaAmount(used: 520, limit: 500, currencyCode: "USD"), percent: 100)
        XCTAssertEqual(caption(over, .remaining), "$0.00 / $500.00 remaining")
        XCTAssertEqual(caption(over, .used), "$520.00 / $500.00 used", "The overage itself stays visible")
    }

    func testCountedQuantityFeedsTheSameCaption() {
        let estimated = bucket(nil, quantity: .init(used: 6, remaining: 194, limit: 200, isEstimated: true))
        XCTAssertEqual(caption(estimated, .remaining), "≈194 / 200 remaining")
        XCTAssertNil(caption(bucket(nil, quantity: .init(remaining: 30)), .remaining), "No total yet")
        XCTAssertNil(caption(bucket(nil, quantity: .init(used: 7, limit: 40, coverageComplete: false)), .used))
    }

    func testCostPrivacyWithholdsMoneyOnly() {
        XCTAssertNil(caption(bucket(QuotaAmount(used: 1, limit: 5, currencyCode: "USD")), .used, hidesMoney: true))
        XCTAssertEqual(caption(bucket(QuotaAmount(used: 1, limit: 5)), .used, hidesMoney: true), "1 / 5 used")
    }

    @MainActor
    func testLanguageSwitchRerendersPreparedCaptions() {
        let row = bucket(QuotaAmount(used: 3, limit: 8))
        QuotaAmountText.prepare([row])
        XCTAssertEqual(caption(row, .remaining), "5 / 8 remaining")
        AppLocalization.languageOverride = .simplifiedChinese
        QuotaAmountText.languageDidChange()
        XCTAssertEqual(caption(row, .remaining), "剩余 5 / 8")
    }

    // MARK: Group titles

    func testGroupTitleDropsOnlyWhatTheCaptionRepeats() {
        func detail(_ group: String, _ amount: QuotaAmount?) -> String? {
            QuotaAmountText.groupDetail(for: bucket(amount, group: group))
        }
        XCTAssertNil(detail("600 / 1500 credits", QuotaAmount(used: 600, limit: 1500)))
        XCTAssertNil(detail("$74.50 left", QuotaAmount(used: 25.5, limit: 100, currencyCode: "USD")))
        XCTAssertEqual(detail("900/1500 · 5 hours", QuotaAmount(used: 600, limit: 1500)), "5 hours")
        XCTAssertEqual(detail("$3 / $19 (+ $9.50 bonus)", QuotaAmount(used: 3, limit: 28.5)), "$3 / $19 (+ $9.50 bonus)")
        XCTAssertEqual(detail("Team · Standard", QuotaAmount(used: 3, limit: 5)), "Team · Standard")
        XCTAssertEqual(detail("12 / 100 credits", nil), "12 / 100 credits")
    }

    // MARK: Model

    func testAmountSurvivesTheCacheAndOldEntriesDecodeWithoutOne() throws {
        let amount = QuotaAmount(used: 1.5, limit: 5, currencyCode: "USD")
        let data = try JSONEncoder().encode(bucket(amount))
        XCTAssertEqual(try JSONDecoder().decode(QuotaBucket.self, from: data).amount, amount)
        let old = try JSONEncoder().encode(bucket(nil))
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("amount"))
        XCTAssertNil(try JSONDecoder().decode(QuotaBucket.self, from: old).amount)
    }

    func testAnotherDevicesReadingDropsThisMacsFigures() throws {
        let mine = AccountQuota(accountId: "a", tool: .kimi, buckets: [
            bucket(QuotaAmount(used: 33, limit: 100))
        ], queriedAt: now)
        func drawn(_ percent: Double, resetAt: Date) throws -> QuotaBucket {
            let snapshot = DeviceSyncQuotaSnapshot(accountHash: "h", tool: .kimi, plan: nil, buckets: [
                .init(id: "b", title: "Monthly", shortLabel: "Monthly", usedPercent: percent, resetAt: resetAt)
            ], fetchedAt: now, source: .init(deviceID: "peer", isRemote: true))
            return try XCTUnwrap(snapshot.overlay(on: mine, accountID: "a").buckets.first)
        }
        XCTAssertNotNil(try drawn(33, resetAt: now).amount, "The same reading keeps them")
        XCTAssertNil(try drawn(40, resetAt: now).amount)
        XCTAssertNil(try drawn(33, resetAt: now.addingTimeInterval(86_400)).amount)
    }

    // MARK: Adapters

    func testOpenRouterCarriesDollars() throws {
        let credits = try OpenRouterResponseParser.parseCredits(
            data: Data(#"{"data":{"total_credits":100.0,"total_usage":25.5}}"#.utf8))
        let key = try OpenRouterResponseParser.parseKeyStats(
            data: Data(#"{"data":{"label":"Personal","limit":50.0,"usage":60.0}}"#.utf8))
        let buckets = OpenRouterResponseParser.snapshot(credits: credits, keyStats: key).buckets
        XCTAssertEqual(buckets.map { caption($0, .remaining) },
                       ["$0.00 / $50.00 remaining", "$74.50 / $100.00 remaining"])
        XCTAssertEqual(caption(buckets[0], .used), "$60.00 / $50.00 used")
    }

    func testCopilotNeedsBothFigures() throws {
        func amount(_ premium: String) throws -> QuotaAmount? {
            let json = #"{"copilot_plan":"pro","quota_snapshots":{"premium_interactions":\#(premium)}}"#
            return try XCTUnwrap(CopilotResponseParser.parse(data: Data(json.utf8), now: now).buckets.first).amount
        }
        XCTAssertEqual(try amount(#"{"entitlement":300,"remaining":120,"percent_remaining":40,"quota_id":"p"}"#),
                       QuotaAmount(used: 180, limit: 300))
        XCTAssertNil(try amount(#"{"entitlement":300,"percent_remaining":40,"quota_id":"p"}"#))
    }

    func testCursorAttachesOnlyTheFiguresItsPercentageCameFrom() throws {
        func bucket(_ plan: String) throws -> QuotaBucket {
            let summary = try JSONDecoder().decode(
                CursorUsageSummary.self, from: Data(#"{"individualUsage":{"plan":\#(plan)}}"#.utf8))
            return try XCTUnwrap(CursorResponseParser.parseSummary(
                summary: summary, userInfo: nil, requestUsage: nil, now: now).buckets.first)
        }
        XCTAssertEqual(try bucket(#"{"used":500,"limit":2000}"#).amount,
                       QuotaAmount(used: 5, limit: 20, currencyCode: "USD"))
        XCTAssertNil(try bucket(#"{"used":500,"limit":2000,"totalPercentUsed":12}"#).amount)
        XCTAssertNil(try bucket(#"{"used":500,"limit":2000,"autoPercentUsed":12}"#).amount)
    }

    func testWarpKiroAndMiniMaxCounts() throws {
        let warp = WarpResponseParser.buckets(from: .init(
            requestLimit: 1500, requestsUsed: 600, nextRefreshTime: nil, isUnlimited: false,
            bonusCreditsRemaining: 50, bonusCreditsTotal: 150,
            bonusNextExpiration: nil, bonusNextExpirationRemaining: 0, updatedAt: now
        )).buckets
        XCTAssertEqual(warp.map(\.amount), [QuotaAmount(used: 600, limit: 1500), QuotaAmount(used: 100, limit: 150)])
        XCTAssertEqual(warp.map { QuotaAmountText.groupDetail(for: $0) }, [nil, nil])

        let kiro = try KiroResponseParser.parse(output: "(12.5 of 50 covered in plan) 25%", now: now).buckets
        XCTAssertEqual(kiro.first?.amount, QuotaAmount(used: 12.5, limit: 50))

        func miniMax(_ row: String) throws -> QuotaAmount? {
            let json = #"{"base_resp":{"status_code":0},"model_remains":[\#(row)]}"#
            return try MiniMaxResponseParser.parse(data: Data(json.utf8), now: now).buckets.first?.amount
        }
        XCTAssertEqual(try miniMax(#"{"model_name":"MiniMax-M2","current_interval_total_count":1500,"current_interval_usage_count":300}"#),
                       QuotaAmount(used: 300, limit: 1500))
        XCTAssertEqual(try miniMax(#"{"model_name":"MiniMax-M2","current_interval_total_count":1500,"current_interval_remaining_percent":60}"#),
                       QuotaAmount(used: 600, limit: 1500, isEstimated: true))
    }
}

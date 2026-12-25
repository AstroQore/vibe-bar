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

    /// ChatGPT Chat's allowances are counted or learned on this Mac; the
    /// provider reports no total, so no sentence claims one.
    func testLocallyCountedAllowanceHasNoCaption() {
        for estimated in [true, false] {
            let counted = bucket(nil, quantity: .init(used: 6, remaining: 194, limit: 200, isEstimated: estimated))
            XCTAssertNil(caption(counted, .remaining))
            XCTAssertNil(caption(counted, .used))
        }
        let chat = MockDataProvider.sampleQuota(for: .init(id: "chat", tool: .chatgptChat, source: .oauthCLI))
        XCTAssertTrue(chat.buckets.contains { $0.quantity?.limit != nil })
        XCTAssertTrue(chat.buckets.allSatisfy { caption($0, .remaining) == nil })
    }

    func testCostPrivacyWithholdsMoneyOnly() {
        XCTAssertNil(caption(bucket(QuotaAmount(used: 1, limit: 5, currencyCode: "USD")), .used, hidesMoney: true))
        XCTAssertEqual(caption(bucket(QuotaAmount(used: 1, limit: 5)), .used, hidesMoney: true), "1 / 5 used")
    }

    /// Nothing but the language moves here: no notification, no new reading.
    func testCaptionsFollowTheLanguageWithNothingToInvalidate() throws {
        let count = bucket(QuotaAmount(used: 3, limit: 8))
        let money = try XCTUnwrap(QuotaAmount(used: 1, limit: 5, currencyCode: "USD"))
        QuotaAmountText.prepare(AccountQuota(accountId: "a", tool: .kimi, buckets: [count, bucket(money)]))
        for _ in 0..<2 {
            AppLocalization.languageOverride = .english
            XCTAssertEqual(caption(count, .remaining), "5 / 8 remaining")
            XCTAssertEqual(QuotaAmountText.text(money, mode: .used), "$1.00 / $5.00 used")
            XCTAssertEqual(AppLocale.quantity(4_100_000_000), "4.1B")
            AppLocalization.languageOverride = .simplifiedChinese
            XCTAssertEqual(caption(count, .remaining), "剩余 5 / 8")
            XCTAssertTrue(QuotaAmountText.text(money, mode: .used).hasPrefix("已用 "))
            XCTAssertEqual(AppLocale.quantity(4_100_000_000), "41亿")
        }
    }

    func testFormatStylesAreKeptApartByCurrency() {
        XCTAssertEqual(["USD", "EUR", "USD"].map { AppLocale.currency(2, code: $0) }, ["$2.00", "€2.00", "$2.00"])
    }

    // MARK: Group titles

    func testGroupTitleDropsOnlyWhatTheCaptionRepeats() {
        func detail(_ group: String, _ amount: QuotaAmount?) -> String? {
            QuotaAmountText.groupDetail(for: bucket(amount, group: group), hidesMoney: false)
        }
        XCTAssertNil(detail("600 / 1500 credits", QuotaAmount(used: 600, limit: 1500)))
        XCTAssertNil(detail("$74.50 left", QuotaAmount(used: 25.5, limit: 100, currencyCode: "USD")))
        XCTAssertEqual(detail("900/1500 · 5 hours", QuotaAmount(used: 600, limit: 1500)), "5 hours")
        XCTAssertEqual(detail("$3 / $19 (+ $9.50 bonus)", QuotaAmount(used: 3, limit: 28.5)), "$3 / $19 (+ $9.50 bonus)")
        XCTAssertEqual(detail("Team · Standard", QuotaAmount(used: 3, limit: 5)), "Team · Standard")
        XCTAssertEqual(detail("12 / 100 credits", nil), "12 / 100 credits")
    }

    func testCostPrivacyWithholdsMoneyInGroupTitles() {
        func detail(_ group: String, _ amount: QuotaAmount?) -> String? {
            QuotaAmountText.groupDetail(for: bucket(amount, group: group), hidesMoney: true)
        }
        XCTAssertNil(detail("$5 / $50 (+ $10 bonus)", QuotaAmount(used: 5, limit: 60, currencyCode: "USD")))
        XCTAssertNil(detail("7/90 credits", QuotaAmount(used: 5, limit: 60, currencyCode: "USD")))
        XCTAssertNil(detail("$74.50 left", nil), "Averaged copies have no amount, only the first copy's title")
        XCTAssertEqual(detail("$74.50 left · Team", nil), "Team")
        XCTAssertEqual(detail("12 / 100 credits", nil), "12 / 100 credits", "Counts stay")
        XCTAssertEqual(detail("Team · Standard", nil), "Team · Standard")
        XCTAssertEqual(QuotaAmountText.planLabel("Pro · Auto top-up: $50", hidesMoney: true), "Pro")
        XCTAssertEqual(QuotaAmountText.planLabel("Pro · Auto top-up: $50", hidesMoney: false), "Pro · Auto top-up: $50")
    }

    func testAveragedCopiesShowNoMoneyUnderCostPrivacy() throws {
        let copies = [25.5, 60].map { used in
            AccountQuota(accountId: "a", tool: .openRouter, buckets: [
                bucket(QuotaAmount(used: used, limit: 100, currencyCode: "USD"), percent: used, group: "$\(100 - used) left")
            ], queriedAt: now)
        }
        let average = try XCTUnwrap(MiscQuotaAggregator.aggregate(
            tool: .openRouter, account: .init(id: "a", tool: .openRouter, source: .apiToken),
            results: copies.map { .init(slotID: nil, sourceLabel: "copy", outcome: .success($0)) }, queriedAt: now
        ).buckets.first)
        XCTAssertNil(average.amount)
        XCTAssertNil(QuotaAmountText.groupDetail(for: average, hidesMoney: true))
    }

    func testOllamaWalletUnderCostPrivacy() {
        let wallet = OllamaCreditUsage(balanceUSD: 12, monthlyUsedUSD: 8, refillText: "Refills in 3 days")
        XCTAssertEqual(wallet.displayed(hidesMoney: false), wallet)
        XCTAssertEqual(wallet.displayed(hidesMoney: true),
                       OllamaCreditUsage(balanceUSD: nil, monthlyUsedUSD: nil, refillText: "Refills in 3 days"))
        XCTAssertNil(OllamaCreditUsage(balanceUSD: 12, monthlyUsedUSD: 8, refillText: "Refills $20 soon")
            .displayed(hidesMoney: true))
    }

    // MARK: Cache

    func testAFullCacheForgetsOnlyWhatNothingAsksFor() {
        var cache = RecentValues<Int, Int>(limit: 4)
        var made: [Int] = []
        func value(_ key: Int) -> Int { cache.value(for: key) { made.append(key); return key * 10 } }
        for key in 0..<40 {
            XCTAssertEqual(value(key), key * 10)
            XCTAssertEqual(value(0), 0)
        }
        XCTAssertEqual(made, Array(0..<40), "A row still on screen is never worked out twice")
        XCTAssertEqual(value(1), 10)
        XCTAssertEqual(made.last, 1, "An old figure is")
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
        let local = bucket(QuotaAmount(used: 50, limit: 100), percent: 50, group: "50/100 · 5 hours",
                           quantity: .init(used: 50, remaining: 50, limit: 100))
        let mine = AccountQuota(accountId: "a", tool: .kimi, buckets: [local], queriedAt: now)
        func drawn(_ percent: Double, resetAt: Date, group: String?) throws -> [QuotaBucket] {
            let snapshot = DeviceSyncQuotaSnapshot(accountHash: "h", tool: .kimi, plan: nil, buckets: [
                .init(id: "b", title: "Monthly", shortLabel: "Monthly", groupTitle: group,
                      usedPercent: percent, resetAt: resetAt)
            ], fetchedAt: now, source: .init(deviceID: "peer", isRemote: true))
            return try [XCTUnwrap(snapshot.overlay(on: mine, accountID: "a").buckets.first),
                        XCTUnwrap(DeviceSyncQuotaOverlay.buckets(mine.buckets, remote: snapshot).first)]
        }
        // 100 of 200 is the same 50% in the same cycle.
        for (percent, reset) in [(50.0, now), (40, now), (50, now.addingTimeInterval(86_400))] {
            for row in try drawn(percent, resetAt: reset, group: "100/200 · 5 hours") {
                XCTAssertEqual(row.usedPercent, percent)
                XCTAssertNil(row.amount)
                XCTAssertNil(row.quantity)
                XCTAssertNil(caption(row, .remaining))
                XCTAssertEqual(row.groupTitle, "100/200 · 5 hours", "The figures published with that percentage")
            }
            XCTAssertTrue(try drawn(percent, resetAt: reset, group: nil).allSatisfy { $0.groupTitle == nil })
        }
    }

    func testAnotherDevicesReadingKeepsAModelGroupsName() throws {
        for name in ["GPT-5.3 Codex Spark", "Team · Standard", "Sonnet"] {
            var row = bucket(QuotaAmount(used: 1, limit: 2), group: name)
            row.dropLocalFigures(publishedGroupTitle: nil)
            XCTAssertEqual(row.groupTitle, name)
        }
        for figures in ["$5 / $50 (+ $10 bonus)", "50% left · weekly", "50 bonus credits left", "12 / 100 credits"] {
            XCTAssertTrue(QuotaFigureTitle.carriesFigures(figures), figures)
        }
    }

    func testThisMacsOwnPublishedReadingKeepsItsAmount() throws {
        let mine = AccountQuota(accountId: "a", tool: .kimi, buckets: [bucket(QuotaAmount(used: 33, limit: 100))],
                                queriedAt: now)
        func amount(_ percent: Double) throws -> QuotaAmount? {
            let own = DeviceSyncQuotaSnapshot(accountHash: "h", tool: .kimi, plan: nil, buckets: [
                .init(id: "b", title: "Monthly", shortLabel: "Monthly", usedPercent: percent, resetAt: now)
            ], fetchedAt: now, source: .init(deviceID: "me", isRemote: false))
            return try XCTUnwrap(own.overlay(on: mine, accountID: "a").buckets.first).amount
        }
        XCTAssertNotNil(try amount(33))
        XCTAssertNil(try amount(40))
    }

    /// The popover and the provider page draw `DeviceSyncQuotaOverlay`'s
    /// buckets, everything else the quota service's; the row decides, however
    /// the reading reached it.
    func testDuetDollarsAreNotShownUnderAnotherDevicesPercentage() throws {
        let weekly = SubscriptionCredits.Promotion(kind: .duetWeekly, limitUSD: 100, remainingUSD: 50,
                                                   resetsAt: now.addingTimeInterval(86_400), expiresAt: nil)
        let credits = SubscriptionCredits.claude(prepaid: .unread(.notRequested), promotions: [weekly])
        let row = try XCTUnwrap(weekly.bucket)
        let mine = AccountQuota(accountId: "a", tool: .claude, buckets: [row], queriedAt: now)
        func synced(_ id: String, percent: Double? = 50, remote: Bool = true) -> DeviceSyncQuotaSnapshot {
            .init(accountHash: "h", tool: .claude, plan: nil, buckets: [
                .init(id: id, title: "Weekly", shortLabel: "W", usedPercent: percent, resetAt: row.resetAt)
            ], fetchedAt: now, source: .init(deviceID: "d", isRemote: remote))
        }
        func drawnByService(_ snapshot: DeviceSyncQuotaSnapshot) throws -> QuotaBucket {
            try XCTUnwrap(snapshot.overlay(on: mine, accountID: "a").buckets.first { $0.id == row.id })
        }
        func drawnByCard(_ snapshot: DeviceSyncQuotaSnapshot, over buckets: [QuotaBucket]) throws -> QuotaBucket {
            try XCTUnwrap(DeviceSyncQuotaOverlay.buckets(buckets, remote: snapshot).first { $0.id == row.id })
        }
        XCTAssertEqual(credits.promotion(for: row, at: now), weekly)

        // The same 50% in the same cycle, so only its origin tells them apart.
        let theirs = synced("duet_weekly")
        for drawn in [try drawnByService(theirs), try drawnByCard(theirs, over: [row])] {
            XCTAssertEqual(drawn.usedPercent, row.usedPercent)
            XCTAssertTrue(drawn.showsAnotherDevicesReading)
            XCTAssertNil(credits.promotion(for: drawn, at: now))
        }

        // The service drew this Mac's own reading, the card another device's.
        let own = try drawnByService(synced("duet_weekly", remote: false))
        XCTAssertEqual(credits.promotion(for: own, at: now), weekly)
        XCTAssertNil(credits.promotion(for: try drawnByCard(theirs, over: [own]), at: now))

        // A peer without Duet, or without a figure for it, leaves this Mac's row.
        for snapshot in [synced("weekly"), synced("duet_weekly", percent: nil)] {
            XCTAssertEqual(credits.promotion(for: try drawnByService(snapshot), at: now), weekly)
            XCTAssertEqual(credits.promotion(for: try drawnByCard(snapshot, over: [row]), at: now), weekly)
        }
    }

    func testTheReadingsOriginIsNotStored() throws {
        var row = bucket(nil)
        row.dropLocalFigures(publishedGroupTitle: nil)
        let data = try JSONEncoder().encode(row)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("AnotherDevice"))
        XCTAssertFalse(try JSONDecoder().decode(QuotaBucket.self, from: data).showsAnotherDevicesReading)
    }

    func testAmountStaysOffTheSyncWireAndOutOfMCP() throws {
        let row = bucket(QuotaAmount(used: 12_345, limit: 67_890, currencyCode: "USD"))
        let quota = AccountQuota(accountId: "a", tool: .kimi, buckets: [row], queriedAt: now)
        let stamp = Int64(now.timeIntervalSince1970)
        let entry = try XCTUnwrap(SyncQuota.entry(
            .init(identity: .init(id: "a", tool: .kimi, source: .apiToken), snapshot: quota),
            scalar: Data(repeating: 7, count: 32), device: "peer", now: stamp))
        let wire = try SyncQuota.Record(publishedAt: stamp, entries: [entry]).wire.encoded()
        let mcp = try JSONEncoder().encode(MCPQuotaAccountDTO(
            quota: quota, lastUpdated: now, lastAttempted: now, inFlight: false, error: nil))
        for output in [wire, mcp] {
            let text = String(decoding: output, as: UTF8.self)
            XCTAssertTrue(text.contains("Monthly"), text)
            for leak in ["amount", "12345", "67890", "USD"] { XCTAssertFalse(text.contains(leak), leak) }
        }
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

    func testKiloMicroDollarsAreMoneyAndPlainKeysAreCounts() throws {
        func buckets(_ credits: String, pass: String = "null") throws -> [QuotaBucket] {
            let json = #"[{"result":{"data":\#(credits)}},{"result":{"data":{"subscription":\#(pass)}}},{"result":{"data":null}}]"#
            return try KiloResponseParser.parse(data: Data(json.utf8), now: now).buckets
        }
        let blocks = #"{"creditBlocks":[{"balance_mUsd":75000000,"amount_mUsd":100000000}]}"#
        let pass = #"{"tier":"tier_49","currentPeriodUsageUsd":5,"currentPeriodBaseCreditsUsd":50,"currentPeriodBonusCreditsUsd":10}"#
        let money = try buckets(blocks, pass: pass)
        XCTAssertEqual(money.map { caption($0, .remaining) }, ["$75.00 / $100.00 remaining", "$55.00 / $60.00 remaining"])
        XCTAssertEqual(money.map { QuotaAmountText.groupDetail(for: $0, hidesMoney: false) }, [nil, "$5 / $50 (+ $10 bonus)"])
        for row in money + (try buckets(#"{"totalBalance_mUsd":5000000}"#)) {
            XCTAssertEqual(row.amount?.currencyCode, "USD")
            XCTAssertNil(caption(row, .remaining, hidesMoney: true))
            XCTAssertNil(QuotaAmountText.groupDetail(for: row, hidesMoney: true))
        }
        let plain = try XCTUnwrap(try buckets(#"{"used":25,"total":100}"#).first)
        XCTAssertEqual(plain.amount, QuotaAmount(used: 25, limit: 100, unit: .other, observedAt: now))
        XCTAssertEqual(caption(plain, .used, hidesMoney: true), "25 / 100 used")
        let named = try XCTUnwrap(try buckets(#"{"usedCredits":25,"totalCredits":100}"#).first)
        XCTAssertEqual(named.amount?.unit, .credits)
        let mixed = try XCTUnwrap(try buckets(#"{"used":25,"totalCredits":100}"#).first)
        XCTAssertEqual(mixed.amount?.unit, .other)
        let badBonus = try XCTUnwrap(try buckets(blocks,
            pass: #"{"currentPeriodUsageUsd":5,"currentPeriodBaseCreditsUsd":50,"currentPeriodBonusCreditsUsd":"invalid"}"#).last)
        XCTAssertFalse(try XCTUnwrap(badBonus.amount).isPublishableReading)
        let over = try XCTUnwrap(try buckets(#"{"creditBlocks":[{"balance_mUsd":110000000,"amount_mUsd":100000000}]}"#).first)
        XCTAssertEqual(caption(over, .used), "$0.00 / $100.00 used")
        let stamp = try XCTUnwrap(SyncQuota.seconds(now))
        XCTAssertNil(SyncQuota.money(over.amount, usedPPM: 0, now: stamp))
    }

    func testMimoCarriesReportedTokens() throws {
        let usage = #"{"code":0,"data":{"usage":{"items":[{"name":"plan_total_token","used":1000,"limit":4000}]}}}"#
        let row = try XCTUnwrap(MimoResponseParser.parse(usageData: Data(usage.utf8), detailData: nil, now: now).buckets.first)
        XCTAssertEqual(row.amount, QuotaAmount(used: 1000, limit: 4000, unit: .other, observedAt: now))
    }

    func testCopilotNeedsBothFigures() throws {
        func amount(_ premium: String) throws -> QuotaAmount? {
            let json = #"{"copilot_plan":"pro","quota_snapshots":{"premium_interactions":\#(premium)}}"#
            return try XCTUnwrap(CopilotResponseParser.parse(data: Data(json.utf8), now: now).buckets.first).amount
        }
        XCTAssertEqual(try amount(#"{"entitlement":300,"remaining":120,"percent_remaining":40,"quota_id":"p"}"#),
                       QuotaAmount(used: 180, limit: 300, unit: .other, observedAt: now))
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
                       QuotaAmount(used: 5, limit: 20, currencyCode: "USD", unit: .currency("USD"), observedAt: now))
        XCTAssertNil(try bucket(#"{"used":500,"limit":2000,"totalPercentUsed":12}"#).amount)
        XCTAssertNil(try bucket(#"{"used":500,"limit":2000,"autoPercentUsed":12}"#).amount)
    }

    func testWarpKiroAndMiniMaxCounts() throws {
        let warp = WarpResponseParser.buckets(from: .init(
            requestLimit: 1500, requestsUsed: 600, nextRefreshTime: nil, isUnlimited: false,
            bonusCreditsRemaining: 50, bonusCreditsTotal: 150,
            bonusNextExpiration: nil, bonusNextExpirationRemaining: 0, updatedAt: now, bonusAmountsAreValid: true
        )).buckets
        XCTAssertEqual(warp.map(\.amount), [
            QuotaAmount(used: 600, limit: 1500, unit: .other, observedAt: now),
            QuotaAmount(used: 100, limit: 150, unit: .credits, observedAt: now)
        ])
        XCTAssertEqual(warp.map { QuotaAmountText.groupDetail(for: $0, hidesMoney: false) }, [nil, nil])

        let kiro = try KiroResponseParser.parse(output: "(12.5 of 50 covered in plan) 25%", now: now).buckets
        XCTAssertEqual(kiro.first?.amount, QuotaAmount(used: 12.5, limit: 50, unit: .credits, observedAt: now))

        func miniMax(_ row: String) throws -> QuotaAmount? {
            let json = #"{"base_resp":{"status_code":0},"model_remains":[\#(row)]}"#
            return try MiniMaxResponseParser.parse(data: Data(json.utf8), now: now).buckets.first?.amount
        }
        XCTAssertEqual(try miniMax(#"{"model_name":"MiniMax-M2","current_interval_total_count":1500,"current_interval_usage_count":300}"#),
                       QuotaAmount(used: 300, limit: 1500, unit: .other, observedAt: now))
        XCTAssertEqual(try miniMax(#"{"model_name":"MiniMax-M2","current_interval_total_count":1500,"current_interval_remaining_percent":60}"#),
                       QuotaAmount(used: 600, limit: 1500, isEstimated: true, unit: .other, observedAt: now))
    }
}

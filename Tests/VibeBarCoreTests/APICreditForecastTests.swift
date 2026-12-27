import XCTest
@testable import VibeBarCore

final class APICreditForecastTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400

    @MainActor
    func testKindTitlesUseGrantLabels() {
        let cases: [(APICreditGrant.Kind, String)] = [
            (.promotional, L10n.Quota.Grant.promotional), (.subscriptionGrant, L10n.Quota.Grant.subscription),
            (.purchased, L10n.Quota.Grant.purchased), (.monthly, L10n.Quota.Grant.monthly),
            (.other, L10n.Quota.Grant.other),
        ]
        for (kind, title) in cases {
            XCTAssertEqual(kind.localizedTitle, title)
            XCTAssertNotEqual(title, L10n.ResetJournal.creditGranted)
        }
    }

    @MainActor
    func testGrantsFoldByExpiryAndPrivacyKeepsOnlyPercentages() throws {
        let grants = (1...11).reversed().map { index in
            grant("fixture-\(index)", remaining: 75, limit: index == 1 ? nil : 100,
                  expiry: now.addingTimeInterval(day * Double(index)))
        }
        let rows = rows(APICredits(wallets: [.init(unit: "USD", observedAt: now, total: 1, grants: grants)], source: .officialAPI))
        XCTAssertEqual(rows.regular.initial.count, 4)
        XCTAssertEqual(rows.regular.more.count, 8)
        XCTAssertEqual(rows.regular.expanded.first?.rows.count, 12)
        XCTAssertEqual((rows.regular.initial + rows.regular.more).compactMap(expiry), grants.compactMap(\.expiresAt).sorted())
        guard case .amount(let balance) = rows.regular.initial[0].content,
              case .amount(let untotalled) = rows.regular.initial[1].content else { return XCTFail("Expected value rows") }
        XCTAssertNil(balance.kind)
        XCTAssertEqual(untotalled.kind, .promotional)

        XCTAssertEqual(rows.hidden.initial.count + rows.hidden.more.count, 10)
        let hidden = try XCTUnwrap(quota(rows.hidden.initial.first))
        XCTAssertEqual(hidden.bucket.remainingPercent, 75)
        XCTAssertNil(hidden.bucket.amount)
    }

    /// Each field of the standard row, from the grant it stands for.
    @MainActor
    func testGrantBecomesAStandardQuotaRow() throws {
        let expiry = now.addingTimeInterval(25 * day + 3_600)
        let grant = APICreditGrant(provider: .claude, providerID: "fixture", kind: .promotional, state: .available,
                                   remaining: 54, limit: 200, issuedAt: now.addingTimeInterval(-5 * day), expiresAt: expiry)
        let credits = APICredits(wallets: [.init(unit: "USD", observedAt: now, grants: [grant])], source: .consoleSession)

        let forecasts = [grant.id: try XCTUnwrap(project(grant, []))]
        let row = try XCTUnwrap(quota(rows(credits, forecasts: forecasts).regular.initial.first))
        XCTAssertEqual(row.title, L10n.Quota.Grant.promotional)
        XCTAssertEqual(row.bucket.usedPercent, 73, accuracy: 1e-9)
        XCTAssertEqual(row.bucket.resetAt, expiry)
        XCTAssertEqual(row.bucket.rawWindowSeconds, Int(30 * day + 3_600))
        XCTAssertEqual(QuotaAmountText.caption(for: row.bucket, mode: .remaining, hidesMoney: false),
                       L10n.Quota.Amount.remaining(amount: AppLocale.currency(54, code: "USD"), total: AppLocale.currency(200, code: "USD")))
        XCTAssertNotNil(UsagePace.compute(bucket: row.bucket, now: now))
        guard case .reset(let status) = row.deadline(now: now) else { return XCTFail("Expected an expiry") }
        XCTAssertTrue(status.label.hasPrefix(L10n.Settings.DeviceSync.Add.expiresIn(time: L10n.Common.Duration.daysHours(days: 25, hours: 1))))
        XCTAssertTrue(status.label.hasSuffix(ResetCountdownFormatter.absoluteTime(for: expiry, now: now)))

        // A misc card's row, or one whose balance is too old, carries no pace and no forecast.
        let misc = try XCTUnwrap(quota(rows(credits, tracksForecast: false).regular.initial.first))
        XCTAssertNil(UsagePace.compute(bucket: misc.bucket, now: now))
        XCTAssertNil(misc.forecast)
        XCTAssertEqual(misc.bucket.usedPercent, row.bucket.usedPercent)
    }

    /// What tells the row its credit is over, from the expiry on.
    func testCreditIsExpiredFromItsExpiry() throws {
        let cloud = SubscriptionCredits.Promotion(kind: .cloud, limitUSD: 50, remainingUSD: 30, resetsAt: nil, expiresAt: now)
        let row = try XCTUnwrap(CreditQuotaRow(cloud: cloud))
        for (offset, expired) in [(-1.0, false), (0, true), (1, true)] {
            guard case .reset(let status) = row.deadline(now: now.addingTimeInterval(offset)) else { return XCTFail("Expected an expiry") }
            XCTAssertEqual(status.isExpired, expired, "\(offset)")
        }
    }

    func testCloudCreditIsAStandardRow() throws {
        let cloud = SubscriptionCredits.Promotion(kind: .cloud, limitUSD: 50, remainingUSD: 30, resetsAt: nil,
                                                  expiresAt: now.addingTimeInterval(day))
        let row = try XCTUnwrap(CreditQuotaRow(cloud: cloud))
        XCTAssertEqual(row.title, "Claude Cloud")
        XCTAssertEqual(row.bucket.usedPercent, 40, accuracy: 1e-9)
        XCTAssertEqual(row.bucket.resetAt, cloud.expiresAt)
        XCTAssertNil(row.forecast)
    }

    @MainActor
    func testGroupsPerAccountAndCurrenciesNamedInside() throws {
        let organizations = APICredits(wallets: [
            .init(unit: "USD", observedAt: now, total: 114, grants: [grant("first", remaining: 20)]),
            .init(unit: "USD", observedAt: now, total: 54, grants: [grant("second", remaining: 30)]),
        ], source: .consoleSession, organizations: .init(total: 3, walletNumbers: [1, 3], denied: 1, failed: 0))
        let perAccount = rows(organizations)
        XCTAssertEqual(perAccount.regular.collapsed.map(\.accountNumber), [1, 3])
        XCTAssertEqual(perAccount.regular.collapsed.map(\.rows.count), [2, 2])
        XCTAssertEqual(perAccount.hidden.collapsed.map(\.rows.count), [1, 1])

        let oneOfFour = rows(APICredits(wallets: [
            .init(unit: "TWD", observedAt: now, grants: [grant("only", remaining: 20)]),
            .init(unit: "TWD", observedAt: now),
        ], source: .consoleSession, organizations: .init(total: 4, walletNumbers: [1, 3], denied: 0, failed: 0)))
        XCTAssertEqual(oneOfFour.regular.collapsed.map(\.accountNumber), [nil])
        XCTAssertEqual(oneOfFour.regular.expanded.map(\.accountNumber), [nil])

        let currencies = APICredits(wallets: [
            .init(unit: "CNY", observedAt: now, total: 60, toppedUp: 50, granted: 10),
            .init(unit: "USD", observedAt: now, total: 0, toppedUp: 0, granted: 0),
        ], source: .officialAPI)
        let oneAccount = rows(currencies)
        XCTAssertEqual(oneAccount.regular.collapsed.map(\.accountNumber), [nil])
        XCTAssertEqual(oneAccount.regular.collapsed.first?.rows.map(currency), ["CNY", "USD"])
        XCTAssertTrue(oneAccount.hidden.collapsed.isEmpty)
        let single = APICredits(wallets: [currencies.wallets[0]], source: .officialAPI)
        XCTAssertEqual(rows(single).regular.initial.map(currency), [nil])
    }

    /// Same figures, same verdict as a quota window of the same length.
    func testDatedGrantUsesTheQuotaForecast() throws {
        let start = now.addingTimeInterval(-10 * day)
        let grant = APICreditGrant(provider: .claude, providerID: "fixture", kind: .promotional, state: .available,
                                   remaining: 40, limit: 100, issuedAt: start, expiresAt: now.addingTimeInterval(10 * day))
        let forecast = try XCTUnwrap(project(grant, []))
        let bucket = QuotaBucket(id: "window", title: "", shortLabel: "", usedPercent: 60,
                                 resetAt: grant.expiresAt, rawWindowSeconds: Int(20 * day))
        let point = FillTimelinePoint(accountId: "", tool: .claude, bucketId: "window", slotStart: now, usedPercent: 60, sampledAt: now)
        XCTAssertEqual(forecast, QuotaPaceForecast.compute(bucket: bucket, observations: [point], cycles: [], now: now))
        XCTAssertEqual(forecast.verdict, .atRisk)
        let runOut = try XCTUnwrap(forecast.runOutAt)
        XCTAssertLessThan(runOut, try XCTUnwrap(grant.expiresAt))
    }

    func testBalanceUnreadForADayHasNoForecast() throws {
        let grant = APICreditGrant(provider: .claude, providerID: "fixture", kind: .promotional, state: .available, remaining: 40,
                                   limit: 100, issuedAt: now.addingTimeInterval(-10 * day), expiresAt: now.addingTimeInterval(10 * day))
        func forecast(age: TimeInterval) -> QuotaPaceForecast? {
            APICreditForecast.project(grant, samples: [], observedAt: now.addingTimeInterval(-age), now: now)
        }
        XCTAssertNotNil(forecast(age: day - 1))
        XCTAssertNil(forecast(age: day))
        XCTAssertNil(forecast(age: -1))
    }

    /// The card drops the forecast the moment its balance is a day old.
    @MainActor
    func testReadingChangesWhenItsBalanceTurnsADayOld() throws {
        let grant = grant(remaining: 40, expiry: now.addingTimeInterval(10 * day))
        let credits = APICredits(wallets: [.init(unit: "USD", observedAt: now.addingTimeInterval(60 - day), grants: [grant])],
                                 source: .consoleSession)
        let forecast = try XCTUnwrap(project(grant, [sample(-day, 50)]))
        let reading = APICreditDisplayCache().reading(for: credits, tracksForecast: true, now: now, forecasts: [grant.id: forecast])
        XCTAssertEqual(reading.nextChangeAt, now.addingTimeInterval(60))
    }

    func testGrantStatusSpeaksOfExpiry() throws {
        let expiry = now.addingTimeInterval(10 * day)
        let atRisk = try XCTUnwrap(project(grant(remaining: 40, expiry: expiry), [sample(-day, 50)]))
        XCTAssertEqual(atRisk.grantStatus, L10n.Quota.Forecast.Verdict.atRisk + " · " + L10n.Quota.Grant.Forecast.runsOut)
        let idle = try XCTUnwrap(project(grant(remaining: 40, expiry: expiry), [sample(-2 * day, 40)]))
        XCTAssertEqual(idle.grantStatus, idle.verdictLabel + " · "
            + L10n.Quota.Grant.Forecast.remaining(remaining: L10n.Common.percent(value: 40)))
    }

    /// Privacy mode withholds the balances, never how the last read went.
    @MainActor
    func testStatusNotesOutliveThePrivateRows() {
        let rows = rows(APICredits(wallets: [.init(unit: "USD", observedAt: now, total: 12)], source: .consoleSession))
        func state(_ rows: APICreditDisplayCache.Rows, hidesMoney: Bool, hasNotes: Bool) -> APICreditDisplayCache.EmptyState? {
            rows.emptyState(hidesMoney: hidesMoney, source: .consoleSession, hasNotes: hasNotes)
        }
        XCTAssertNil(state(rows.regular, hidesMoney: false, hasNotes: true))
        XCTAssertEqual(state(rows.hidden, hidesMoney: true, hasNotes: true), .notesOnly)
        XCTAssertEqual(state(rows.hidden, hidesMoney: true, hasNotes: false), .nothing)
        let empty = self.rows(APICredits(wallets: [], source: .consoleSession))
        XCTAssertEqual(state(empty.regular, hidesMoney: false, hasNotes: true), .noData)
    }

    func testUndatedGrantNeedsADayOfReadingsThenFollowsTheirPace() throws {
        let current = grant(remaining: 40, expiry: now.addingTimeInterval(10 * day))
        XCTAssertNil(project(current, []))
        XCTAssertNil(project(current, [sample(-day + 1, 50)]))
        // Ten points a day against forty left over ten days.
        XCTAssertEqual(try XCTUnwrap(project(current, [sample(-day, 50)])).verdict, .atRisk)
        // One point a day leaves about thirty.
        let slow = try XCTUnwrap(project(current, [sample(-2 * day, 42)]))
        XCTAssertEqual(slow.projectedRemainingPercent, 30, accuracy: 1)
        let idle = try XCTUnwrap(project(current, [sample(-2 * day, 40)]))
        XCTAssertEqual(idle.projectedRemainingPercent, 40, accuracy: 0.5)
        XCTAssertNil(project(grant(remaining: 30, expiry: now), [sample(-day, 40)]))
        XCTAssertNil(project(grant(remaining: 30, limit: nil), [sample(-day, 40)]))
    }

    func testForecastAfterTopUpUsesOnlyNewBaseline() throws {
        let history = [sample(-3 * day, 90), sample(-2 * day, 50)]
        XCTAssertNil(project(grant(remaining: 85), history))
        let restarted = try XCTUnwrap(project(grant(remaining: 75), history + [sample(-day, 80)]))
        XCTAssertEqual(restarted.projectedRemainingPercent, 65, accuracy: 1)
    }

    func testSamplesReloadAndCorruptPrimaryIsPreserved() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = APICreditForecastStore(base: base)
        let latest = credits(remaining: 40, offset: 0)
        await store.observe(credits(remaining: 55, offset: -2 * day), now: now)
        await store.observe(latest, now: now)
        let reopened = APICreditForecastStore(base: base)
        let reloaded = await reopened.forecasts(for: latest, now: now)
        XCTAssertEqual(try XCTUnwrap(reloaded.values.first).projectedRemainingPercent, 25, accuracy: 1)

        let url = VibeBarLocalStore.QuotaPaths(base: base).apiCreditHistoryURL
        let broken = Data("fixture-corrupt".utf8)
        try broken.write(to: url, options: .atomic)
        let backup = url.appendingPathExtension("bak")
        try FileManager.default.removeItem(at: backup)
        let damaged = APICreditForecastStore(base: base)
        await damaged.observe(latest, now: now)
        let damagedResult = await damaged.forecasts(for: latest, now: now)
        XCTAssertTrue(damagedResult.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), broken)
        await reopened.observe(credits(remaining: 35, offset: 1), now: now.addingTimeInterval(1))
        XCTAssertEqual(try Data(contentsOf: url), broken)
    }

    func testPersistedTopUpWithinSamplingHourBreaksContinuity() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = APICreditForecastStore(base: base)
        await store.observe(credits(remaining: 90, offset: -2 * day), now: now)
        await store.observe(credits(remaining: 0, offset: -30), now: now)
        await store.observe(credits(remaining: 60, offset: -20), now: now)
        let latest = credits(remaining: 44, offset: 0)
        await store.observe(latest, now: now)
        let reopened = APICreditForecastStore(base: base)
        let result = await reopened.forecasts(for: latest, now: now)
        XCTAssertTrue(result.isEmpty)
    }

    @MainActor
    private func rows(
        _ credits: APICredits, tracksForecast: Bool = true, forecasts: [String: QuotaPaceForecast] = [:]
    ) -> (regular: APICreditDisplayCache.Rows, hidden: APICreditDisplayCache.Rows) {
        let reading = APICreditDisplayCache().reading(for: credits, tracksForecast: tracksForecast, now: now, forecasts: forecasts)
        return (reading.displayed(hidesMoney: false), reading.displayed(hidesMoney: true))
    }

    private func quota(_ row: APICreditDisplayCache.Row?) -> CreditQuotaRow? {
        guard case .quota(let quota)? = row?.content else { return nil }
        return quota
    }

    private func expiry(_ row: APICreditDisplayCache.Row) -> Date? {
        switch row.content {
        case .amount(let amount): amount.expiresAt
        case .quota(let quota): quota.bucket.resetAt
        }
    }

    private func currency(_ row: APICreditDisplayCache.Row) -> String? {
        guard case .amount(let amount) = row.content else { return nil }
        return amount.currency
    }

    private func grant(
        _ id: String = "fixture", remaining: Decimal, limit: Decimal? = 100, expiry: Date? = nil
    ) -> APICreditGrant {
        .init(provider: .typeSafe, providerID: id, kind: .promotional, state: .available,
              remaining: remaining, limit: limit, expiresAt: expiry ?? now.addingTimeInterval(2 * day))
    }

    private func sample(_ offset: TimeInterval, _ remaining: Decimal) -> APICreditBalanceSample {
        .init(at: now.addingTimeInterval(offset), remaining: remaining)
    }

    private func project(_ grant: APICreditGrant, _ samples: [APICreditBalanceSample]) -> QuotaPaceForecast? {
        APICreditForecast.project(grant, samples: samples, observedAt: now, now: now)
    }

    private func credits(remaining: Decimal, offset: TimeInterval) -> APICredits {
        .init(wallets: [.init(unit: "USD", observedAt: now.addingTimeInterval(offset),
                              grants: [grant(remaining: remaining)])], source: .consoleSession)
    }
}

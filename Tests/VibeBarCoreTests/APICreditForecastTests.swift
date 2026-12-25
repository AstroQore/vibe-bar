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
            XCTAssertEqual(APICreditCopy.title(for: kind), title)
            XCTAssertNotEqual(title, L10n.ResetJournal.creditGranted)
        }
    }

    @MainActor
    func testProgressPrivacyAndSoonestGrantsFirst() {
        let grants = (1...11).reversed().map { index in
            grant("fixture-\(index)", remaining: 75, limit: index == 1 ? nil : 100,
                  expiry: now.addingTimeInterval(day * Double(index)))
        }
        let credits = APICredits(wallets: [.init(unit: "USD", observedAt: now, total: 1, grants: grants)],
                                 source: .officialAPI)
        let reading = APICreditDisplayCache().reading(for: credits, locale: Locale(identifier: "en_US"), now: now)
        let regular = reading.displayed(hidesMoney: false)
        XCTAssertEqual(regular.initial.count, 4)
        XCTAssertEqual(regular.more.count, 8)
        XCTAssertNil(regular.initial[0].remainingPercent)
        XCTAssertNil(regular.initial[1].remainingPercent)
        XCTAssertEqual(regular.initial[2].percent(for: .remaining), 75)
        XCTAssertEqual(regular.initial[2].percent(for: .used), 25)
        XCTAssertEqual((regular.initial + regular.more).compactMap { $0.model.grant?.expiresAt },
                       grants.compactMap(\.expiresAt).sorted())
        let hidden = reading.displayed(hidesMoney: true)
        XCTAssertEqual(hidden.initial.count + hidden.more.count, 10)
        XCTAssertEqual(hidden.initial.first?.remainingPercent, 75)
    }

    func testForecastMinimumSpanExhaustionAndExpiry() throws {
        let current = grant(remaining: 30, expiry: now.addingTimeInterval(2 * day))
        XCTAssertNil(project(current, []))
        XCTAssertNil(project(current, [point(-day + 1, 50)]))
        let exact = try XCTUnwrap(project(current, [point(-day, 40)]))
        XCTAssertEqual(exact.remainingAtExpiry, 10)
        XCTAssertFalse(exact.runsOutBeforeExpiry)
        let exhausted = try XCTUnwrap(project(current, [point(-day, 50)]))
        XCTAssertEqual(exhausted.remainingAtExpiry, 0)
        XCTAssertEqual(exhausted.usedPercentAtExpiry, 100)
        XCTAssertTrue(exhausted.runsOutBeforeExpiry)
        XCTAssertNil(project(grant(remaining: 30, expiry: now), [point(-day, 40)]))
        XCTAssertNil(project(grant(remaining: 30, limit: nil), [point(-day, 40)]))
    }

    func testForecastAfterTopUpUsesOnlyNewBaseline() throws {
        let beforeTopUp = point(-3 * day, 90)
        let lastBeforeTopUp = point(-2 * day, 50)
        let topUp = point(-day, 80)
        XCTAssertNil(project(grant(remaining: 85), [beforeTopUp, lastBeforeTopUp]))
        let restarted = try XCTUnwrap(project(grant(remaining: 75), [beforeTopUp, lastBeforeTopUp, topUp]))
        XCTAssertEqual(restarted.remainingAtExpiry, 65)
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
        XCTAssertEqual(reloaded.values.first?.remainingAtExpiry, 25)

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

    private func grant(
        _ id: String = "fixture", remaining: Decimal, limit: Decimal? = 100, expiry: Date? = nil
    ) -> APICreditGrant {
        .init(provider: .typeSafe, providerID: id, kind: .promotional, state: .available,
              remaining: remaining, limit: limit, expiresAt: expiry ?? now.addingTimeInterval(2 * day))
    }

    private func point(_ offset: TimeInterval, _ remaining: Decimal) -> APICreditBalanceSample {
        .init(at: now.addingTimeInterval(offset), remaining: remaining)
    }

    private func project(_ grant: APICreditGrant, _ samples: [APICreditBalanceSample]) -> APICreditForecast? {
        APICreditForecast.project(grant, samples: samples, observedAt: now, now: now)
    }

    private func credits(remaining: Decimal, offset: TimeInterval) -> APICredits {
        .init(wallets: [.init(unit: "USD", observedAt: now.addingTimeInterval(offset),
                              grants: [grant(remaining: remaining)])], source: .consoleSession)
    }
}

import Foundation
import XCTest
@testable import VibeBarCore

final class SubscriptionCreditsTests: XCTestCase {
    func testCodexBalanceIsNeitherDollarsNorResets() throws {
        let data = Data(#"{"credits":{"balance":"12345.6789","unlimited":false},"rate_limit_reset_credits":{"available_count":1}}"#.utf8)
        let extras = try XCTUnwrap(CodexResponseParser.parseCredits(data: data))
        XCTAssertEqual(extras.subscriptionCredits, .codex(balance: 12345.6789))
        XCTAssertNil(extras.creditsRemainingUSD)
        XCTAssertEqual(CodexResponseParser.parseResetCreditsAvailableCount(data: data), 1)
        let zero = Data(#"{"credits":{"balance":0,"has_credits":false}}"#.utf8)
        XCTAssertEqual(CodexResponseParser.parseCredits(data: zero)?.subscriptionCredits, .codex(balance: 0))
        for raw in ["null", "true", "-1", #""NaN""#, #""inf""#, #""invalid""#] {
            XCTAssertNil(CodexResponseParser.parseCredits(data: Data(#"{"credits":{"balance":\#(raw)}}"#.utf8)))
        }
        XCTAssertNil(CodexResponseParser.parseCredits(data: Data(#"{"credits":{"unlimited":true,"balance":0}}"#.utf8)))
        XCTAssertNil(CodexResponseParser.parseCredits(data: Data("{}".utf8)))
    }

    private let usage = """
    {"seven_day":{"utilization":40},"extra_usage":{"is_enabled":false},
     "maple_sundial":{"started":true,"limit_dollars":500,"remaining_dollars":320.75,
       "resets_at":"2030-01-08T00:00:00Z","ends_at":"2030-01-15T00:00:00Z",
       "daily_limit_dollars":75,"daily_remaining_dollars":0,
       "daily_resets_at":"2030-01-02T13:15:00.149067+00:00","daily_limit_unsure":false},
     "iguana_necktie":{"limit_dollars":100,"used_dollars":15.5,"resets_at":"2030-01-20T00:00:00Z"}}
    """

    private func promotions(_ json: String) throws -> [SubscriptionCredits.Promotion] {
        let extras = ClaudeResponseParser.parseExtraUsage(data: Data(json.utf8))
        guard case .claude(_, let rows) = extras?.subscriptionCredits else {
            XCTFail("Expected Claude credits")
            return []
        }
        return rows
    }

    func testDailyExhaustionDoesNotConsumeWeeklyOrCloudBalances() throws {
        let rows = try promotions(usage)
        XCTAssertEqual(rows.map(\.kind), [.duetDaily, .duetWeekly, .cloud])
        XCTAssertEqual(rows.map(\.remainingUSD), [0, 320.75, 84.5])
        XCTAssertEqual(rows.map(\.limitUSD), [75, 500, 100])
        let daily = try XCTUnwrap(rows.first { $0.kind == .duetDaily })
        let reset = try XCTUnwrap(daily.resetsAt)
        XCTAssertTrue(daily.isCurrent(at: reset.addingTimeInterval(-1)))
        XCTAssertEqual(rows.filter { $0.isCurrent(at: reset) }.map(\.kind), [.duetWeekly, .cloud])
        XCTAssertNil(rows.last?.resetsAt)
        let overlapping = try promotions(usage.replacingOccurrences(of: "2030-01-02", with: "2030-01-09"))
        let weeklyReset = try XCTUnwrap(overlapping.first { $0.kind == .duetWeekly }?.resetsAt)
        XCTAssertEqual(SubscriptionCredits.currentPromotions(overlapping, at: weeklyReset).map(\.kind), [.cloud])
        XCTAssertFalse(rows.contains { $0.isCurrent(at: .distantFuture) })
        XCTAssertEqual(try ClaudeResponseParser.parse(data: Data(usage.utf8), now: reset).map(\.id),
                       ["weekly", "duet_weekly"])
    }

    func testDuetUsesTwoNativeWindowsAndSharesOneGroup() throws {
        let now = try Date("2030-01-02T10:00:00Z", strategy: .iso8601)
        let buckets = try ClaudeResponseParser.parse(data: Data(usage.utf8), now: now)
        let split = QuotaBucketGroups.split(buckets)
        XCTAssertEqual(split.primary.map(\.id), ["weekly"])
        XCTAssertEqual(split.groups.map(\.title), ["Duet"])
        let duet = try XCTUnwrap(split.groups.first).buckets
        XCTAssertEqual(duet.map(\.id), ["duet_daily", "duet_weekly"])
        XCTAssertEqual(duet.map(\.title), ["Daily", "Weekly"])
        XCTAssertEqual(duet.map(\.rawWindowSeconds), [86_400, 604_800])
        XCTAssertEqual(duet.first?.remainingPercent, 0)
        XCTAssertEqual(try XCTUnwrap(duet.last?.usedPercent), 35.85, accuracy: 0.00001)
        XCTAssertNotEqual(duet.first?.resetAt, duet.last?.resetAt)
        XCTAssertTrue(duet.allSatisfy { UsagePace.compute(bucket: $0, now: now) != nil })
        XCTAssertTrue(ClaudeResetCreditsParser.bucketIDsCleared(by: "seven_day_overage_included",
                                                               in: duet.map(\.id)).isEmpty)
        let fields = MenuBarFieldCatalog.claudeFields.filter { duet.map(\.id).contains($0.bucketId) }
        XCTAssertEqual(fields.map(\.bucketId), duet.map(\.id))
        XCTAssertEqual(MenuBarFieldCatalog.runs(fields, merging: true).map(\.groupKey), ["claude.duet"])
    }

    func testSyncedQuotaPreservesOlderPeerCompatibilityWithoutStaleDollarCaptions() throws {
        let now = try Date("2030-01-02T10:00:00Z", strategy: .iso8601)
        let data = Data(usage.utf8)
        let local = AccountQuota(accountId: "demo", tool: .claude,
            buckets: try ClaudeResponseParser.parse(data: data, now: now),
            providerExtras: ClaudeResponseParser.parseExtraUsage(data: data))
        let weekly = try XCTUnwrap(try promotions(usage).first { $0.kind == .duetWeekly })
        let source = DeviceSyncOrigin(deviceID: "peer", isRemote: true)
        func overlay(_ buckets: [DeviceSyncQuotaBucket]) -> AccountQuota {
            DeviceSyncQuotaSnapshot(accountHash: "h", tool: .claude, plan: nil, buckets: buckets,
                                    fetchedAt: now, source: source).overlay(on: local, accountID: "demo")
        }
        let older = overlay([.init(id: "weekly", title: "Weekly", shortLabel: "W", usedPercent: 20)])
        XCTAssertEqual(older.buckets.map(\.id), ["weekly", "duet_daily", "duet_weekly"])
        XCTAssertTrue(weekly.matches(try XCTUnwrap(older.bucket(id: "duet_weekly"))))
        let newer = overlay([.init(id: "duet_weekly", title: "Weekly", shortLabel: "W", groupTitle: "Duet",
                                   usedPercent: 85, resetAt: weekly.resetsAt)])
        XCTAssertNil(newer.bucket(id: "duet_daily"))
        XCTAssertFalse(weekly.matches(try XCTUnwrap(newer.bucket(id: "duet_weekly"))))
        XCTAssertTrue(newer.removingExpiredGrants(at: .distantFuture).buckets.isEmpty)
    }

    func testSyncedFinalDuetWindowExpiresWithoutLocalWallet() throws {
        let now = try Date("2030-01-02T10:00:00Z", strategy: .iso8601)
        let end = try Date("2030-01-03T00:00:00Z", strategy: .iso8601)
        let data = Data(usage.replacingOccurrences(of: "2030-01-15", with: "2030-01-03").utf8)
        let identity = AccountIdentity(id: "sample", tool: .claude, source: .oauthCLI)
        let quota = AccountQuota(accountId: identity.id, tool: .claude,
            buckets: try ClaudeResponseParser.parse(data: data, now: now), queriedAt: now)
        let stamp = Int64(now.timeIntervalSince1970)
        let entry = try XCTUnwrap(SyncQuota.entry(.init(identity: identity, snapshot: quota),
            scalar: Data(repeating: 7, count: 32), device: "peer", now: stamp))
        let wire = SyncQuota.Record(publishedAt: stamp, entries: [entry]).wire
        let decoded = try XCTUnwrap(SyncQuota.Record(wire, now: stamp)?.entries.first)
        let received = decoded.snapshot(source: .init(deviceID: "peer", isRemote: true))
            .overlay(on: nil, accountID: identity.id)
        let window = try XCTUnwrap(received.bucket(id: "duet_weekly"))
        XCTAssertNil(window.resetAt)
        XCTAssertEqual(window.grantExpiresAt, end)
        XCTAssertNil(received.providerExtras)
        XCTAssertNotNil(received.removingExpiredGrants(at: end.addingTimeInterval(-1)).bucket(id: "duet_weekly"))
        XCTAssertEqual(received.removingExpiredGrants(at: end).buckets.map(\.id), ["weekly"])
    }

    func testDuetExpiryAndUncertainDailyLimit() throws {
        let end = try Date("2030-01-03T00:00:00Z", strategy: .iso8601)
        let modified = usage.replacingOccurrences(of: "2030-01-15", with: "2030-01-03")
            .replacingOccurrences(of: "\"daily_limit_unsure\":false", with: "\"daily_limit_unsure\":true")
        let data = Data(modified.utf8)
        let before = try ClaudeResponseParser.parse(data: data, now: end.addingTimeInterval(-43_200))
        XCTAssertEqual(before.map(\.id), ["weekly", "duet_weekly"])
        XCTAssertNil(before.last?.resetAt)
        let cached = AccountQuota(accountId: "demo", tool: .claude, buckets: before,
                                  providerExtras: ClaudeResponseParser.parseExtraUsage(data: data))
        XCTAssertEqual(cached.removingExpiredGrants(at: end.addingTimeInterval(-1)).buckets, before)
        XCTAssertEqual(cached.removingExpiredGrants(at: end).buckets.map(\.id), ["weekly"])
        XCTAssertEqual(try ClaudeResponseParser.parse(data: data, now: end).map(\.id), ["weekly"])
    }

    func testInvalidAndInactiveGrantsAreIndependent() throws {
        let inactive = usage.replacingOccurrences(of: "\"started\":true", with: "\"started\":false")
        XCTAssertEqual(try promotions(inactive).map(\.kind), [.cloud])
        let partial = usage.replacingOccurrences(of: "\"daily_remaining_dollars\":0", with: "\"daily_remaining_dollars\":null")
        XCTAssertEqual(try promotions(partial).map(\.kind), [.duetWeekly, .cloud])
        let locked = usage.replacingOccurrences(of: "\"used_dollars\":15.5", with: "\"locked_reason\":\"locked\",\"remaining_dollars\":50")
        XCTAssertEqual(try promotions(locked).map(\.kind), [.duetDaily, .duetWeekly])
        let ended = usage.replacingOccurrences(of: "2030-01-15", with: "2029-12-31")
        let now = try Date("2030-01-01T00:00:00Z", strategy: .iso8601)
        XCTAssertEqual(try promotions(ended).filter { $0.isCurrent(at: now) }.map(\.kind), [.cloud])
    }

    func testWalletAndEnabledMonthlySpendUseCents() {
        let prepaid = ClaudeResponseParser.prepaidCredits(data: Data(#"{"currency":"usd","amount":1290}"#.utf8))
        XCTAssertEqual(prepaid, .available(usd: 12.9))
        let data = Data(#"{"extra_usage":{"currency":"USD","used_credits":50,"monthly_limit":5000,"is_enabled":true}}"#.utf8)
        let extras = ClaudeResponseParser.parseExtraUsage(data: data, prepaid: prepaid)
        XCTAssertEqual(extras?.subscriptionCredits, .claude(prepaid: .available(usd: 12.9), promotions: []))
        XCTAssertEqual(extras?.extraUsageSpendUSD, 0.5)
        XCTAssertEqual(extras?.extraUsageLimitUSD, 50)
    }

    func testCacheKeepsNumericObservationsAndToleratesUnknownCreditShape() throws {
        let extras = try XCTUnwrap(ClaudeResponseParser.parseExtraUsage(data: Data(usage.utf8)))
        let quota = AccountQuota(accountId: "private-id", tool: .claude,
            buckets: try ClaudeResponseParser.parse(data: Data(usage.utf8)), providerExtras: extras)
        let data = try JSONEncoder().encode(QuotaCacheStore.StoredQuota(quota))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private-id"))
        let stored = try JSONDecoder().decode(QuotaCacheStore.StoredQuota.self, from: data)
        XCTAssertEqual(stored.quota(accountId: "a").providerExtras?.subscriptionCredits, extras.subscriptionCredits)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["subscriptionCredits"] = "unknown"
        let copy = try JSONDecoder().decode(QuotaCacheStore.StoredQuota.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(copy.subscriptionCredits)
        XCTAssertEqual(copy.buckets, quota.buckets)
    }

    func testPrepaidWalletTellsEmptyFromUnread() {
        func wallet(_ json: String) -> PrepaidCredits {
            ClaudeResponseParser.prepaidCredits(data: Data(json.utf8))
        }
        for currency in [#""USD""#, "null", #""EUR""#] {
            XCTAssertEqual(wallet(#"{"currency":\#(currency),"amount":0}"#), .empty)
        }
        for json in ["{}", "[]", "", #"{"currency":"USD"}"#, #"{"currency":"USD","amount":null}"#,
                     #"{"currency":"USD","amount":false}"#, #"{"currency":"USD","amount":-5}"#,
                     #"{"currency":"EUR","amount":500}"#, #"{"currency":null,"amount":500}"#] {
            XCTAssertEqual(wallet(json), .unread(.unrecognized), json)
        }
    }

    func testEmptyAndFailedWalletsSurviveWithoutAnyOtherCredits() {
        let data = Data(#"{"seven_day":{"utilization":40}}"#.utf8)
        for state in [PrepaidCredits.empty, .unread(.http(403))] {
            XCTAssertEqual(ClaudeResponseParser.parseExtraUsage(data: data, prepaid: state)?.subscriptionCredits,
                           .claude(prepaid: state, promotions: []))
        }
        XCTAssertNil(ClaudeResponseParser.parseExtraUsage(data: data))
    }

    func testUnreadWalletExplainsOnlyFailuresWorthShowing() {
        let expected: [(PrepaidCredits.UnreadReason, String?)] = [
            (.notRequested, nil), (.http(401), nil), (.http(403), nil), (.http(404), nil),
            (.timedOut, L10n.Settings.Models.Error.timeout), (.network, L10n.Error.network),
            (.http(429), L10n.Error.rateLimited), (.http(503), L10n.Settings.Models.Error.server(status: 503)),
            (.http(400), L10n.Settings.Models.Error.http(status: 400)), (.unrecognized, L10n.Error.parseFailure),
        ]
        for (reason, text) in expected { XCTAssertEqual(reason.failureText, text, "\(reason)") }
    }

    @MainActor
    func testLastWalletReadingSurvivesAFailureAnOAuthRefreshAndAReload() async throws {
        let account = AccountIdentity(id: "wallet", tool: .claude, source: .webCookie)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func quota(_ minutes: Double, _ prepaid: PrepaidCredits?) -> AccountQuota {
            let at = start.addingTimeInterval(minutes * 60)
            return AccountQuota(accountId: account.id, tool: .claude, buckets: [], queriedAt: at,
                                providerExtras: ProviderExtras(tool: .claude, updatedAt: at, subscriptionCredits: prepaid
                                    .map { .claude(prepaid: $0, promotions: []) }))
        }
        func wallet(_ quota: AccountQuota?) -> PrepaidCredits? {
            guard case let .claude(prepaid, _) = quota?.providerExtras?.subscriptionCredits else { return nil }
            return prepaid
        }
        for (read, usd) in [(PrepaidCredits.available(usd: 12.9), 12.9), (.empty, 0)] {
            let home = try makeTemporaryVibeBarHome()
            let last = PrepaidCredits.Reading(usd: usd, readAt: start)
            let service = try makeQuotaService(
                adapters: [.claude: WalletSequenceAdapter([quota(0, read), quota(5, .unread(.http(503))), quota(10, nil)])],
                mockProvider: { false }, homeDirectory: home)
            let first = await service.refresh(account)
            XCTAssertEqual(wallet(first), read)
            let failed = await service.refresh(account)
            XCTAssertEqual(wallet(failed), .unread(.http(503), last: last))
            XCTAssertEqual(failed.queriedAt, start.addingTimeInterval(300))
            let oauth = await service.refresh(account)
            XCTAssertEqual(wallet(oauth), .unread(.notRequested, last: last))
            await service.finishPersistence()

            // A restart, then another failure and a real reading.
            let reloaded = try makeQuotaService(
                adapters: [.claude: WalletSequenceAdapter([quota(15, .unread(.timedOut)), quota(20, .available(usd: 3))])],
                mockProvider: { false }, initialAccountIds: [account.id], homeDirectory: home)
            XCTAssertEqual(wallet(reloaded.cachedQuota(for: account.id)), .unread(.notRequested, last: last))
            let again = await reloaded.refresh(account)
            XCTAssertEqual(wallet(again), .unread(.timedOut, last: last))
            let fresh = await reloaded.refresh(account)
            XCTAssertEqual(wallet(fresh), .available(usd: 3))
        }
    }

    @MainActor
    func testWalletReadTimeSurvivesABucketReplacementAndAReload() async throws {
        let account = AccountIdentity(id: "wallet", tool: .claude, source: .webCookie)
        let read = Date(timeIntervalSince1970: 1_700_000_000)
        let routines = QuotaBucket(id: "daily_routines", title: "Today", shortLabel: "Routines", usedPercent: 10)
        func quota(_ prepaid: PrepaidCredits, at: Date) -> AccountQuota {
            AccountQuota(accountId: account.id, tool: .claude, buckets: [routines], queriedAt: at,
                         providerExtras: ProviderExtras(tool: .claude, updatedAt: at, subscriptionCredits:
                            .claude(prepaid: prepaid, promotions: [])))
        }
        func readAt(_ quota: AccountQuota) throws -> MCPJSON? {
            try MCPJSON.encoding(MCPQuotaAccountDTO(
                quota: quota, lastUpdated: nil, lastAttempted: nil, inFlight: false, error: nil
            ))["prepaidCredits"]?["readAt"]
        }
        for (prepaid, usd) in [(PrepaidCredits.available(usd: 12.9), 12.9), (.empty, 0)] {
            let home = try makeTemporaryVibeBarHome()
            let service = try makeQuotaService(
                adapters: [.claude: WalletSequenceAdapter([quota(prepaid, at: read)])],
                mockProvider: { false }, homeDirectory: home)
            _ = await service.refresh(account)
            service.replaceBucket(routines, for: account.id, readingID: service.readingID(for: account.id))
            await service.finishPersistence()

            let missed = quota(.unread(.timedOut), at: read.addingTimeInterval(900))
            let reloaded = try makeQuotaService(
                adapters: [.claude: WalletSequenceAdapter([missed])],
                mockProvider: { false }, initialAccountIds: [account.id], homeDirectory: home)
            let restored = try XCTUnwrap(reloaded.cachedQuota(for: account.id))
            XCTAssertGreaterThan(restored.queriedAt, read, "the replacement was not saved")
            XCTAssertEqual(restored.providerExtras?.updatedAt, read)
            XCTAssertEqual(try readAt(restored), .string("2023-11-14T22:13:20Z"))

            // The time the card's "updated … ago" line draws.
            let failed = await reloaded.refresh(account)
            XCTAssertEqual(failed.providerExtras?.subscriptionCredits, .claude(
                prepaid: .unread(.timedOut, last: .init(usd: usd, readAt: read)), promotions: []))
        }
    }

    func testCacheWithoutAWalletReadTimeFallsBackToTheQuotaTime() throws {
        let read = Date(timeIntervalSince1970: 1_800_000_000)
        let queried = read.addingTimeInterval(600)
        let quota = AccountQuota(accountId: "a", tool: .claude, buckets: [], queriedAt: queried, providerExtras:
            ProviderExtras(tool: .claude, updatedAt: read, subscriptionCredits: .claude(prepaid: .empty, promotions: [])))
        let data = try JSONEncoder().encode(QuotaCacheStore.StoredQuota(quota))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        func restoredTime() throws -> Date? {
            try JSONDecoder().decode(QuotaCacheStore.StoredQuota.self, from: JSONSerialization.data(withJSONObject: json))
                .quota(accountId: "a").providerExtras?.updatedAt
        }
        XCTAssertEqual(try restoredTime(), read)
        XCTAssertNotNil(json.removeValue(forKey: "subscriptionCreditsReadAt"))
        XCTAssertEqual(try restoredTime(), queried)
    }

    func testMissedWalletKeepsThisRefreshsOtherExtras() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let row = SubscriptionCredits.Promotion(kind: .cloud, limitUSD: 100, remainingUSD: 84.5,
                                                resetsAt: nil, expiresAt: nil)
        let previous = ProviderExtras(tool: .claude, updatedAt: start, subscriptionCredits:
            .claude(prepaid: .available(usd: 12.9), promotions: []))
        let current = ProviderExtras(tool: .claude, extraUsageSpendUSD: 0.5, subscriptionCredits:
            .claude(prepaid: .unread(.network), promotions: [row]))
        let kept = ProviderExtras.keepingPrepaidReading(current, previous: previous)
        XCTAssertEqual(kept?.extraUsageSpendUSD, 0.5)
        XCTAssertEqual(kept?.subscriptionCredits, .claude(
            prepaid: .unread(.network, last: .init(usd: 12.9, readAt: start)), promotions: [row]))
        XCTAssertEqual(ProviderExtras.keepingPrepaidReading(current, previous: nil), current)
        XCTAssertEqual(ProviderExtras.keepingPrepaidReading(nil, previous: previous)?.subscriptionCredits, .claude(
            prepaid: .unread(.notRequested, last: .init(usd: 12.9, readAt: start)), promotions: []))
    }

    func testMCPReportsTheThreeWalletStates() throws {
        let read = Date(timeIntervalSince1970: 1_800_000_000)
        func wallet(_ credits: SubscriptionCredits?, tool: ToolType = .claude,
                    amounts: Bool = true) throws -> MCPJSON? {
            // `queriedAt` is later, as under a peer's synced reading.
            let quota = AccountQuota(accountId: "a", tool: tool, buckets: [], queriedAt: read.addingTimeInterval(600),
                                     providerExtras: ProviderExtras(tool: tool, updatedAt: read, subscriptionCredits: credits))
            return try MCPJSON.encoding(MCPQuotaAccountDTO(
                quota: quota, lastUpdated: nil, lastAttempted: nil, inFlight: false, error: nil,
                includeCreditAmounts: amounts))["prepaidCredits"]
        }
        func claude(_ prepaid: PrepaidCredits) -> SubscriptionCredits { .claude(prepaid: prepaid, promotions: []) }
        let time = MCPJSON.string("2027-01-15T08:00:00Z")
        XCTAssertEqual(try wallet(claude(.available(usd: 12.9)))?.objectValue,
                       ["state": .string("available"), "balanceUSD": .double(12.9), "readAt": time])
        XCTAssertEqual(try wallet(claude(.available(usd: 12.9)), amounts: false)?.objectValue,
                       ["state": .string("available"), "readAt": time])
        XCTAssertEqual(try wallet(claude(.empty))?.objectValue, ["state": .string("empty"), "readAt": time])

        // Both internal shapes of "never asked" read the same.
        let unasked: [String: MCPJSON] = ["state": .string("unread"), "unreadReason": .string("notRequested")]
        XCTAssertEqual(try wallet(nil)?.objectValue, unasked)
        XCTAssertEqual(try wallet(claude(.unread(.notRequested)))?.objectValue, unasked)

        let failed = try wallet(claude(.unread(.http(403), last: .init(usd: 12.9, readAt: read))))
        XCTAssertEqual(failed?["state"], .string("unread"))
        XCTAssertNil(failed?["balanceUSD"])
        XCTAssertEqual(failed?["unreadReason"], .string("http"))
        XCTAssertEqual(failed?["httpStatus"]?.intValue, 403)
        XCTAssertEqual(failed?["lastReading"]?.objectValue,
                       ["state": .string("available"), "balanceUSD": .double(12.9), "readAt": time])

        XCTAssertNil(try wallet(.codex(balance: 4), tool: .codex))
        XCTAssertTrue(MCPToolCatalog.quotaGet.description.contains("accounts[].prepaidCredits"))
    }

    func testWalletRequestOutcomes() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WalletStubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        func read(_ path: String, timeout: Double = 30) async -> PrepaidCredits {
            await ClaudeQuotaAdapter.prepaidCredits(
                for: URLRequest(url: URL(string: "https://wallet.invalid/\(path)")!), session: session, timeout: timeout)
        }
        let balance = await read("200")
        XCTAssertEqual(balance, .available(usd: 12.9))
        let refused = await read("403")
        XCTAssertEqual(refused, .unread(.http(403)))
        let offline = await read("offline")
        XCTAssertEqual(offline, .unread(.network))
        let slow = await read("slow")
        XCTAssertEqual(slow, .unread(.timedOut))
        let stalled = await read("stalled", timeout: 0.05)
        XCTAssertEqual(stalled, .unread(.timedOut))
    }

    func testWalletStateRoundTripsThroughTheQuotaCache() throws {
        let states: [PrepaidCredits] = [
            .available(usd: 12.9), .empty, .unread(.notRequested), .unread(.timedOut),
            .unread(.network), .unread(.http(403)), .unread(.unrecognized),
            .unread(.http(503), last: .init(usd: 12.9, readAt: Date(timeIntervalSince1970: 1_800_000_000))),
        ]
        for state in states {
            let quota = AccountQuota(accountId: "a", tool: .claude, buckets: [], providerExtras: ProviderExtras(
                tool: .claude, subscriptionCredits: .claude(prepaid: state, promotions: [])))
            let data = try JSONEncoder().encode(QuotaCacheStore.StoredQuota(quota))
            let stored = try JSONDecoder().decode(QuotaCacheStore.StoredQuota.self, from: data)
            XCTAssertEqual(stored.subscriptionCredits, .claude(prepaid: state, promotions: []))
        }
        let codex = SubscriptionCredits.codex(balance: 400.25)
        XCTAssertEqual(try JSONDecoder().decode(SubscriptionCredits.self, from: JSONEncoder().encode(codex)), codex)
    }

    func testOlderAndInvalidCachedWalletsDecodeWithoutInventingABalance() throws {
        func decode(_ json: String) throws -> SubscriptionCredits {
            try JSONDecoder().decode(SubscriptionCredits.self, from: Data(json.utf8))
        }
        let promotion = #"{"kind":"cloud","limitUSD":100,"remainingUSD":84.5}"#
        let row = SubscriptionCredits.Promotion(kind: .cloud, limitUSD: 100, remainingUSD: 84.5,
                                                resetsAt: nil, expiresAt: nil)
        XCTAssertEqual(try decode(#"{"claude":{"prepaidUSD":12.9,"promotions":[\#(promotion)]}}"#),
                       .claude(prepaid: .available(usd: 12.9), promotions: [row]))
        XCTAssertEqual(try decode(#"{"claude":{"prepaidUSD":0,"promotions":[\#(promotion)]}}"#),
                       .claude(prepaid: .empty, promotions: [row]))
        for wallet in ["", #""prepaidUSD":-5,"#, #""prepaid":{"state":"later"},"#, #""prepaid":7,"#,
                       #""prepaid":{"state":"available"},"#, #""prepaid":{"state":"available","usd":-5},"#,
                       #""prepaid":{"state":"unread","last":{"usd":-5,"readAt":0}},"#] {
            XCTAssertEqual(try decode(#"{"claude":{\#(wallet)"promotions":[\#(promotion)]}}"#),
                           .claude(prepaid: .unread(.notRequested), promotions: [row]), wallet)
        }
        XCTAssertEqual(try decode(#"{"codex":{"balance":400.25}}"#), .codex(balance: 400.25))
    }
}

/// Answers by path, so no state is shared between tests.
private final class WalletStubURLProtocol: URLProtocol {
    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        switch url.lastPathComponent {
        case "offline": client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case "slow": client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
        case "stalled": break
        case let status:
            guard let code = Int(status),
                  let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)
            else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"currency":"USD","amount":1290}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

private final class WalletSequenceAdapter: QuotaAdapter, @unchecked Sendable {
    let tool = ToolType.claude
    private var quotas: [AccountQuota]
    init(_ quotas: [AccountQuota]) { self.quotas = quotas }
    func fetch(for _: AccountIdentity) async throws -> AccountQuota { quotas.removeFirst() }
}

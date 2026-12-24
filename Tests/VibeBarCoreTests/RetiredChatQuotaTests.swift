import XCTest
@testable import VibeBarCore

final class RetiredChatQuotaTests: XCTestCase {
    private let ids = ["image_gen", "deep_research", "gpt6_pro_weekly", "sol_pro_daily", "pro_daily", "pro_weekly"]

    private var chatBuckets: [QuotaBucket] {
        ids.map { QuotaBucket(id: $0, title: $0, shortLabel: $0, usedPercent: 97) }
    }

    func testRetiredLogoWithOnlyDecorationsFallsBackToIcon() {
        for decoration: MenuBarToken.Kind in [.space(width: 2), .separator("·")] {
            let composition = MenuBarComposition(isEnabled: true, tokens: [
                .init(kind: .logo(.chatgptChat)), .init(kind: decoration)
            ])
            let plan = composition.plan(quotas: [], displayMode: .remaining, colorBasis: .actual)
            XCTAssertFalse(plan.columns.isEmpty)
            XCTAssertTrue(plan.needsIconFallback(for: composition))
        }

        let intentionalSpace = MenuBarComposition(isEnabled: true, tokens: [.init(kind: .space(width: 2))])
        let plan = intentionalSpace.plan(quotas: [], displayMode: .remaining, colorBasis: .actual)
        XCTAssertFalse(plan.needsIconFallback(for: intentionalSpace))
    }

    func testTemporarilyUnavailableActiveQuotaKeepsNormalRendering() {
        let active = MenuBarToken(kind: .quota(fieldId: "codex.weekly", metric: .displayPercent))
        let separator = MenuBarToken(kind: .separator("·"))
        let available = MenuBarQuotaSnapshot(
            fieldId: "codex.five_hour", tool: .codex, label: "5 Hours", usedPercent: 10, displayPercent: 90
        )
        for tokens in [[active], [active, separator]] {
            let composition = MenuBarComposition(isEnabled: true, tokens: tokens)
            let plan = composition.plan(quotas: [available], displayMode: .remaining, colorBasis: .actual)
            XCTAssertEqual(plan.rows.flatMap(\.tokens).compactMap(\.text), tokens.count == 1 ? [] : ["·"])
            XCTAssertFalse(plan.needsIconFallback(for: composition))
        }
    }

    func testStartupWithoutQuotaDataKeepsDashPlaceholder() {
        let composition = MenuBarComposition(isEnabled: true, tokens: [
            .init(kind: .quota(fieldId: "codex.five_hour", metric: .displayPercent)),
            .init(kind: .quota(fieldId: "claude.weekly", metric: .displayPercent))
        ])
        let plan = composition.plan(quotas: [], displayMode: .remaining, colorBasis: .actual)
        XCTAssertTrue(plan.isEmpty) // The native renderer draws “—” for an empty plan.
        XCTAssertFalse(plan.needsIconFallback(for: composition))
    }

    func testRetiredQuotaMixedWithUnavailableActiveQuotaKeepsDashPlaceholder() {
        let active = MenuBarToken(kind: .quota(fieldId: "codex.weekly", metric: .displayPercent))
        let retired = MenuBarToken(kind: .quota(fieldId: "chatgptChat.image_gen", metric: .displayCount))
        let composition = MenuBarComposition(isEnabled: true, tokens: [retired, active])
        let activeOnly = MenuBarComposition(isEnabled: true, tokens: [active])
        let plan = composition.plan(quotas: [], displayMode: .remaining, colorBasis: .actual)
        XCTAssertEqual(plan, activeOnly.plan(quotas: [], displayMode: .remaining, colorBasis: .actual))
        XCTAssertTrue(plan.isEmpty)
        XCTAssertFalse(plan.needsIconFallback(for: composition))
    }

    func testEInkKeepsOneActiveFieldAndPreservesRetiredSlots() {
        let retired = "chatgptChat.image_gen"
        let weekly = "codex.weekly"
        let hourly = "codex.five_hour"
        var slide = EInkSlide(kind: .preset(.quotaLedger), quotaFieldIDs: [weekly, retired])
        slide.options.slotOrder = [retired, weekly]
        XCTAssertEqual(slide.activeOrderedQuotaFieldIDs, [weekly])
        slide.removeQuotaField(weekly)
        XCTAssertEqual(slide.orderedQuotaFieldIDs, [retired, weekly])

        slide.quotaFieldIDs.append(hourly)
        slide.removeQuotaField(weekly)
        XCTAssertEqual(slide.orderedQuotaFieldIDs, [retired, hourly])
        XCTAssertEqual(slide.activeOrderedQuotaFieldIDs, [hourly])
    }

    func testNewStudioQuotaSlotUsesFirstActiveFieldInSlideOrder() {
        let retired = "chatgptChat.image_gen"
        let weekly = "codex.weekly"
        let hourly = "codex.five_hour"
        let fallback = "claude.weekly"
        var slide = EInkSlide(kind: .preset(.quotaLedger), quotaFieldIDs: [hourly, weekly, retired])
        slide.options.slotOrder = [retired, weekly, hourly]

        XCTAssertEqual(EInkStudioModules.defaultQuotaSlotFieldID(for: slide, fallback: fallback), weekly)
        XCTAssertEqual(slide.orderedQuotaFieldIDs, [retired, weekly, hourly])

        slide.quotaFieldIDs = [retired]
        XCTAssertEqual(EInkStudioModules.defaultQuotaSlotFieldID(for: slide, fallback: fallback), fallback)
        XCTAssertNil(EInkStudioModules.defaultQuotaSlotFieldID(for: slide, fallback: nil))
    }

    func testMalformedQuotaBucketDoesNotTriggerLegacyCacheMigration() throws {
        let home = try makeTemporaryVibeBarHome()
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let directory = VibeBarLocalStore.QuotaPaths(base: base).quotaDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let account = "fixture"
        let legacy = directory.appendingPathComponent(account + ".json")
        let modern = directory.appendingPathComponent(QuotaCacheStore.cacheFileComponent(for: account) + ".json")
        let quota = AccountQuota(accountId: account, tool: .codex, buckets: [
            .init(id: "weekly", title: "Weekly", shortLabel: "wk", usedPercent: 42)
        ])
        var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(quota)) as? [String: Any])
        var buckets = try XCTUnwrap(stored["buckets"] as? [[String: Any]])
        buckets.append(["id": "futureBucket"])
        stored["buckets"] = buckets
        let bytes = try JSONSerialization.data(withJSONObject: stored)
        try bytes.write(to: legacy)
        XCTAssertNil(QuotaCacheStore.load(accountId: account, base: base))
        XCTAssertFalse(FileManager.default.fileExists(atPath: modern.path))
        XCTAssertEqual(try Data(contentsOf: legacy), bytes)

        try bytes.write(to: modern)
        let readableLegacy = try JSONEncoder().encode(quota)
        try readableLegacy.write(to: legacy)
        XCTAssertNil(QuotaCacheStore.load(accountId: account, base: base))
        XCTAssertEqual(try Data(contentsOf: modern), bytes)
        XCTAssertEqual(try Data(contentsOf: legacy), readableLegacy)
    }

    @MainActor
    func testStartupHidesOldCacheAndDiscoveredFieldsWithoutCallingTheAdapter() async throws {
        let home = try makeTemporaryVibeBarHome()
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let chat = AccountIdentity(id: "web-chatgpt-chat", tool: .chatgptChat, source: .webCookie)
        let codex = AccountIdentity(id: "synthetic-codex", tool: .codex, source: .oauthCLI)
        let quota = AccountQuota(accountId: chat.id, tool: .chatgptChat, buckets: chatBuckets)
        let live = AccountQuota(accountId: codex.id, tool: .codex, buckets: [
            .init(id: "weekly", title: "Weekly", shortLabel: "wk", usedPercent: 37)
        ], providerExtras: .init(tool: .codex, subscriptionCredits: .codex(balance: 75)), resetCredits: .init(availableCount: 2))

        try QuotaCacheStore.save(quota, base: base)
        try QuotaCacheStore.save(live, base: base)
        let paths = VibeBarLocalStore.QuotaPaths(base: base)
        let fields = chatBuckets.map {
            DiscoveredQuotaField(tool: .chatgptChat, bucketId: $0.id, title: $0.title, groupTitle: nil,
                                 shortLabel: $0.shortLabel, firstSeen: Date(), lastSeen: Date())
        }
        try VibeBarLocalStore.writeJSON(QuotaFieldRegistry(fields: fields), to: paths.quotaFieldRegistryURL, base: base)
        let service = try makeQuotaService(adapters: [.chatgptChat: ForbiddenChatAdapter()], mockProvider: { false },
                                           initialAccountIds: [chat.id, codex.id], homeDirectory: home)
        let store = AccountStore(accounts: [chat, codex], detector: { _ in [chat, codex] })
        await store.reload(.init(chatGPTChatEnabled: true)).value
        XCTAssertEqual(store.accounts.map(\.id), [codex.id])
        XCTAssertNil(service.cachedQuota(for: chat.id))
        XCTAssertEqual(service.cachedQuota(for: codex.id)?.buckets.first?.usedPercent, 37)
        XCTAssertEqual(service.cachedQuota(for: codex.id)?.providerExtras?.subscriptionCredits, .codex(balance: 75))
        XCTAssertEqual(service.cachedQuota(for: codex.id)?.resetCredits?.availableCount, 2)
        let ignored = await service.refresh(chat)
        XCTAssertTrue(ignored.buckets.isEmpty)
        XCTAssertNil(service.lastAttemptedByAccount[chat.id])

        XCTAssertEqual(service.fieldRegistry.fields.count, ids.count)
        XCTAssertFalse(MenuBarFieldCatalog.mergedFields(registry: service.fieldRegistry).contains { $0.tool == .chatgptChat })
        var registry = service.fieldRegistry
        XCTAssertFalse(registry.record(tool: .chatgptChat, buckets: chatBuckets))
        let saved = fields.map(\.id)
        XCTAssertEqual(MenuBarFieldCatalog.migratedFieldIds(saved), saved)
        let composition = MenuBarComposition(isEnabled: true, tokens: saved.map {
            MenuBarToken(kind: .quota(fieldId: $0, metric: .displayCount))
        })
        XCTAssertEqual(composition.quotaRequirements.map(\.fieldId), saved)
        let plan = composition.plan(quotas: [], displayMode: .remaining, colorBasis: .actual)
        XCTAssertTrue(plan.columns.isEmpty)
        XCTAssertTrue(plan.needsIconFallback(for: composition))
    }
}

private struct ForbiddenChatAdapter: QuotaAdapter {
    let tool = ToolType.chatgptChat

    func fetch(for account: AccountIdentity) async throws -> AccountQuota {
        XCTFail("Retired Chat must never reach an adapter")
        throw URLError(.unsupportedURL)
    }
}

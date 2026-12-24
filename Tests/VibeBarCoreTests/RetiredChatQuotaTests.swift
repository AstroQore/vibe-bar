import XCTest
@testable import VibeBarCore

final class RetiredChatQuotaTests: XCTestCase {
    private let ids = ["image_gen", "deep_research", "gpt6_pro_weekly", "sol_pro_daily", "pro_daily", "pro_weekly"]

    private var chatBuckets: [QuotaBucket] {
        ids.map { QuotaBucket(id: $0, title: $0, shortLabel: $0, usedPercent: 97) }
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
    }
}

private struct ForbiddenChatAdapter: QuotaAdapter {
    let tool = ToolType.chatgptChat

    func fetch(for account: AccountIdentity) async throws -> AccountQuota {
        XCTFail("Retired Chat must never reach an adapter")
        throw URLError(.unsupportedURL)
    }
}

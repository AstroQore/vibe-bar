import XCTest
@testable import VibeBarCore

/// The switch each data source has, and what being off takes away.
@MainActor
final class DisplaySourceTests: XCTestCase {
    private func settings(_ companies: [ToolType] = ToolType.coreProviderRepresentatives) -> AppSettings {
        var settings = AppSettings.default
        companies.forEach { settings.setCoreProviderVisible(true, for: $0) }
        return settings
    }

    private func settings(off ids: DisplayItemID...) throws -> AppSettings {
        var settings = settings()
        for id in ids { settings.setDisplayItem(try XCTUnwrap(DisplayItemCatalog.item(id)), on: false) }
        return settings
    }

    private func decoded(_ json: String) throws -> AppSettings {
        try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
    }

    private func json(_ settings: AppSettings) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
    }

    private func bucket(_ id: String, group: String? = nil) -> QuotaBucket {
        QuotaBucket(id: id, title: "Weekly", shortLabel: "Weekly", usedPercent: 40, groupTitle: group)
    }

    private func claudeQuota() -> AccountQuota {
        let promotions: [SubscriptionCredits.Promotion] = [
            .init(kind: .duetDaily, limitUSD: 5, remainingUSD: 3, resetsAt: nil, expiresAt: nil),
            .init(kind: .duetWeekly, limitUSD: 20, remainingUSD: 9, resetsAt: nil, expiresAt: nil),
            .init(kind: .cloud, limitUSD: 50, remainingUSD: 12, resetsAt: nil, expiresAt: nil),
        ]
        return AccountQuota(
            accountId: "example", tool: .claude,
            buckets: [bucket("weekly"), bucket("weekly_from_the_future"), bucket("duet_daily"), bucket("duet_weekly")],
            plan: "max",
            providerExtras: ProviderExtras(
                tool: .claude, extraUsageSpendUSD: 4, extraUsageLimitUSD: 25, extraUsageEnabled: true,
                subscriptionCredits: .claude(prepaid: .available(usd: 30), promotions: promotions)
            )
        )
    }

    // MARK: Catalogue

    /// Every quota a company page can draw has one source, and every source
    /// with a switch draws something.
    func testCatalogueCoversEveryDrawnBucketAndNamesNothingElse() {
        // A misc provider's field (Kimi) follows that provider's own switch.
        for field in MenuBarFieldCatalog.allFields where ToolType.dedicatedCardProviders.contains(field.tool) {
            XCTAssertNotNil(DisplayItemCatalog.item(tool: field.tool, bucketID: field.bucketId), field.id)
        }
        for tool in ToolType.dedicatedCardProviders {
            XCTAssertNotNil(DisplayItemCatalog.item(tool: tool, bucketID: "discovered_tomorrow"), tool.rawValue)
        }
        for provider in ConsoleCreditProvider.allCases {
            XCTAssertEqual(DisplayItemCatalog.all.filter { $0.kind == .apiCredits(provider) && $0.isSurfaced }.count, 1)
        }
        for item in DisplayItemCatalog.all where item.isSurfaced {
            let drawsBuckets = MenuBarFieldCatalog.allFields.contains {
                DisplayItemCatalog.item(tool: $0.tool, bucketID: $0.bucketId)?.id == item.id
            }
            XCTAssertEqual(drawsBuckets, item.coversBuckets, item.id.rawValue)
            XCTAssertTrue(ToolType.coreProviderRepresentatives.contains(item.company), item.id.rawValue)
        }
        XCTAssertEqual(Set(DisplayItemCatalog.all.map(\.id)).count, DisplayItemCatalog.all.count)
    }

    func testAMiscProvidersBucketsAreNeverHiddenByTheSourceSwitches() {
        var none = AppSettings.default
        ToolType.coreProviderRepresentatives.forEach { none.setCoreProviderVisible(false, for: $0) }
        XCTAssertTrue(DisplayVisibility(settings: none).showsBucket(tool: .kimi, id: "kimi.weekly"))
        XCTAssertTrue(DisplayVisibility(settings: none).showsQuota(.kimi))
    }

    func testCompanyPagesListTheirSourcesAndTheReservedOneHasNoSwitch() {
        func ids(_ company: ToolType) -> [String] { DisplayItemCatalog.sources(of: company).map(\.id.rawValue) }
        XCTAssertEqual(ids(.codex), ["chatgpt-agentic/quota", "chatgpt-agentic/subscription-credits", "openai/api-credits"])
        XCTAssertEqual(ids(.claude), ["claude/quota", "claude/subscription-credits", "anthropic/api-credits", "claude/duet"])
        XCTAssertEqual(ids(.gemini), ["gemini-web/quota", "antigravity/quota"])
        XCTAssertEqual(ids(.cursor), ["grok/all"])
        XCTAssertEqual(ids(.muse), ["muse-code/quota", "muse-agent/quota"])
        XCTAssertEqual(DisplayItemCatalog.item(.googleAPICredits)?.isSurfaced, false)
        XCTAssertEqual(DisplayItemID.googleAPICredits.rawValue, "google-ai/api-credits")
    }

    /// Two figures on one card may never share a name.
    func testNamesAreDistinctWithinACompany() {
        for company in ToolType.coreProviderRepresentatives {
            let names = DisplayItemCatalog.sources(of: company).map(\.name)
            XCTAssertEqual(Set(names).count, names.count, "\(names)")
        }
        XCTAssertNotEqual(L10n.Quota.Credits.subscription, L10n.Quota.Wallet.apiBalance)
    }

    /// Meta AI's card draws Muse Code and Muse, each by its own switch.
    func testTheMetaAICardDrawsBothProductsAndHonoursEachSwitch() throws {
        var value = settings([.muse])
        let museCode = try XCTUnwrap(DisplayItemCatalog.item(.museCodeQuota))
        let muse = try XCTUnwrap(DisplayItemCatalog.item(.museAgentQuota))
        func members(museSetUp: Bool = true) -> [ToolType] {
            DisplayVisibility(settings: value).quotaCardMembers(of: .muse) { $0 != .museAgent || museSetUp }
        }
        value.setDisplayItem(museCode, on: true)
        value.setDisplayItem(muse, on: true)
        XCTAssertEqual(members(), [.muse, .museAgent])
        XCTAssertEqual(members(museSetUp: false), [.muse])
        value.setDisplayItem(museCode, on: false)
        XCTAssertEqual(members(), [.museAgent])
        XCTAssertEqual(members(museSetUp: false), [.museAgent])
        value.setDisplayItem(museCode, on: true)
        value.setDisplayItem(muse, on: false)
        XCTAssertEqual(members(), [.muse])
    }

    // MARK: Settings

    /// A file from before the key existed shows exactly what it showed.
    func testAnAbsentKeyChangesNothing() throws {
        let before = try decoded(#"{"visibleCoreProviders": ["codex", "claude", "gemini"], "enabledConsoleCredits": ["anthropic"]}"#)
        XCTAssertNil(before.displayItems)
        let after = SettingsStore.migrated(before)
        XCTAssertEqual(after.displayItems, [:])
        XCTAssertEqual(after.enabledConsoleCredits, [.anthropic])
        let visibility = DisplayVisibility(settings: after)
        let quota = claudeQuota()
        XCTAssertEqual(visibility.project(quota), quota)
        for item in DisplayItemCatalog.all where [.codex, .claude, .gemini].contains(item.company) && item.isOnByDefault {
            XCTAssertTrue(visibility.shows(item.id), item.id.rawValue)
        }
        XCTAssertTrue(visibility.showsAPICredits(.anthropic))
        XCTAssertFalse(visibility.showsAPICredits(.openAI))
    }

    /// A company named only inside a custom E-ink canvas is kept there too.
    func testACustomEInkLayoutCountsAsASavedLayout() {
        var before = settings([.claude])
        before.displayItems = nil
        before.menuBarItems = []
        before.miniWindow.windows = []
        var canvas = EInkCanvasLayout(profile: .quote0, orientation: .degrees0)
        canvas.elements = [EInkCanvasElement(kind: .text, fieldID: "codex.weekly")]
        before.einkCanvasLayouts = ["layout-1": canvas]
        before.einkSync = EInkSyncSettings(apiKeyPresent: true, syncEnabled: true, devices: [EInkDeviceConfig(
            deviceID: "panel-1", enabled: true, playback: .single(slideID: "a"), taskKeys: ["k1"],
            slides: [EInkSlide(id: "a", kind: .custom(layoutID: "layout-1"))]
        )])
        XCTAssertFalse(before.einkSync.selectedQuotaFieldIDs.contains("codex.weekly"))
        XCTAssertTrue(SettingsStore.migrated(before).companiesInSavedLayouts.contains(.codex))
    }

    /// Hiding a company used to leave it in the menu bar. It stays there for
    /// that person until they use its switch again.
    func testACompanyHiddenBeforeTheUpdateStaysInSavedLayouts() throws {
        var before = settings([.claude])
        before.displayItems = nil
        var strip = before.menuBarItem(.compact)
        strip.layout = .singleLine
        strip.selectedFieldIds = ["codex.weekly", "claude.weekly"]
        before.setMenuBarItem(strip)

        var after = SettingsStore.migrated(before)
        var visibility = DisplayVisibility(settings: after)
        XCTAssertEqual(after.companiesInSavedLayouts, [.codex])
        XCTAssertFalse(visibility.companies.contains(.codex))
        XCTAssertFalse(visibility.showsPage(.codex))
        XCTAssertFalse(visibility.showsCompany(of: .codex), "records and alerts leave it out")
        XCTAssertTrue(visibility.showsCompany(of: .claude))
        XCTAssertTrue(visibility.showsCompany(of: .kimi))
        XCTAssertEqual(visibility.project(strip)?.selectedFieldIds, ["codex.weekly", "claude.weekly"])

        after.setCoreProviderVisible(false, for: .codex)
        visibility = DisplayVisibility(settings: after)
        XCTAssertEqual(visibility.project(strip)?.selectedFieldIds, ["claude.weekly"])
        XCTAssertEqual(SettingsStore.migrated(after), after, "the migration runs once")
    }

    /// A strip that draws only a company's mark names no field of it.
    func testALogoAloneCountsAsASavedLayout() {
        var before = settings([.claude])
        before.displayItems = nil
        var strip = before.menuBarItem(.compact)
        strip.isVisible = true
        strip.composition = MenuBarComposition(isEnabled: true, tokens: [
            .newLogo(.codex), MenuBarToken(kind: .brandLogo(.company(.gemini))), .newQuota(fieldId: "claude.weekly")
        ])
        before.setMenuBarItem(strip)
        let after = SettingsStore.migrated(before)
        XCTAssertTrue(after.companiesInSavedLayouts.isSuperset(of: [.codex, .gemini]))
        XCTAssertEqual(DisplayVisibility(settings: after).project(strip)?.composition, strip.composition)
    }

    /// The stock mini window lists every field, which is nobody's choice.
    func testTheStockMiniWindowIsNotASavedLayout() {
        var before = settings([.claude])
        before.displayItems = nil
        XCTAssertEqual(SettingsStore.migrated(before).companiesInSavedLayouts, [])
    }

    func testSwitchesRoundTripAndUnknownIdsSurvive() throws {
        var settings = try decoded(
            #"{"displayItems": {"claude/duet": false, "acme/from-a-newer-build": true, "broken": "yes"}}"#)
        settings.setDisplayItem(try XCTUnwrap(DisplayItemCatalog.item(.claudeQuota)), on: false)
        let written = try XCTUnwrap(json(settings)["displayItems"] as? [String: Bool])
        XCTAssertEqual(written, ["claude/duet": false, "claude/quota": false, "acme/from-a-newer-build": true])
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)), settings)
    }

    /// Builds from before `displayItems` read only `enabledConsoleCredits`,
    /// and may change it behind this one's back.
    func testAPICreditSwitchesAreWrittenToBothKeysAndReadFromTheOlder() throws {
        let item = try XCTUnwrap(DisplayItemCatalog.item(.openAIAPICredits))
        var settings = settings()
        XCTAssertFalse(settings.isDisplayItemOn(item))
        settings.setDisplayItem(item, on: true)
        let written = try json(settings)
        XCTAssertEqual(written["enabledConsoleCredits"] as? [String], ["openAI"])
        XCTAssertEqual(written["displayItems"] as? [String: Bool], ["openai/api-credits": true])
        settings.enabledConsoleCredits = []
        XCTAssertFalse(settings.isDisplayItemOn(item))
        XCTAssertFalse(DisplayVisibility(settings: settings).showsAPICredits(.openAI))
    }

    /// One source, one switch: SpaceXSI's is the company's own.
    func testASingleSourceSwitchesItsCompany() throws {
        let item = try XCTUnwrap(DisplayItemCatalog.item(.grokAll))
        var settings = settings([])
        XCTAssertFalse(item.hasCompanySwitch)
        settings.setSource(item, on: true)
        XCTAssertTrue(settings.isCoreProviderVisible(.grok))
        XCTAssertTrue(settings.isSourceOn(item))
        settings.setSource(item, on: false)
        XCTAssertFalse(settings.isCoreProviderVisible(.grok))
        XCTAssertFalse(DisplayVisibility(settings: settings).showsQuota(.cursor))
    }

    // MARK: Projection

    func testQuotaCanBeHiddenWhileItsCreditsStay() throws {
        let visibility = DisplayVisibility(settings: try settings(off: .claudeQuota))
        let shown = visibility.project(claudeQuota())
        XCTAssertEqual(shown.buckets.map(\.id), ["duet_daily", "duet_weekly"], "Duet is its own source")
        XCTAssertEqual(shown.providerExtras?.subscriptionCredits, claudeQuota().providerExtras?.subscriptionCredits)
        XCTAssertEqual(shown.providerExtras?.extraUsageSpendUSD, 4)
        XCTAssertEqual(shown.plan, "max")
        XCTAssertFalse(visibility.showsMainQuota(.claude))
        XCTAssertTrue(visibility.showsQuotaCard(.claude))
    }

    func testCreditsCanBeHiddenWhileQuotaAndDuetStay() throws {
        let shown = DisplayVisibility(settings: try settings(off: .claudeCredits)).project(claudeQuota())
        XCTAssertEqual(shown.buckets, claudeQuota().buckets)
        XCTAssertNil(shown.providerExtras?.extraUsageSpendUSD)
        XCTAssertEqual(shown.providerExtras?.extraUsageEnabled, false)
        guard case let .claude(prepaid, promotions)? = shown.providerExtras?.subscriptionCredits else { return XCTFail() }
        XCTAssertNil(prepaid.lastReading(readAt: Date()))
        XCTAssertEqual(promotions.map(\.kind), [.duetDaily, .duetWeekly], "Duet's dollars belong to Duet")
    }

    func testDuetCanBeHiddenAlone() throws {
        let shown = DisplayVisibility(settings: try settings(off: .claudeDuet)).project(claudeQuota())
        XCTAssertEqual(shown.buckets.map(\.id), ["weekly", "weekly_from_the_future"])
        guard case let .claude(prepaid, promotions)? = shown.providerExtras?.subscriptionCredits else { return XCTFail() }
        XCTAssertEqual(prepaid, .available(usd: 30))
        XCTAssertEqual(promotions.map(\.kind), [.cloud])
    }

    func testCodexCreditsAreHiddenWithTheirDollarAlert() throws {
        let quota = AccountQuota(accountId: "example", tool: .codex, buckets: [bucket("weekly")], providerExtras: .init(
            tool: .codex, creditsRemainingUSD: 3, subscriptionCredits: .codex(balance: 80_000)))
        let shown = DisplayVisibility(settings: try settings(off: .chatGPTCredits)).project(quota)
        XCTAssertNil(shown.providerExtras?.subscriptionCredits)
        XCTAssertNil(shown.providerExtras?.creditsRemainingUSD)
        XCTAssertEqual(shown.buckets, quota.buckets)
    }

    func testProductsOfOneCompanyAreIndependent() throws {
        for (off, on, id) in [(ToolType.gemini, ToolType.antigravity, DisplayItemID.geminiWebQuota),
                              (.antigravity, .gemini, .antigravityQuota),
                              (.muse, .museAgent, .museCodeQuota), (.museAgent, .muse, .museAgentQuota)] {
            let visibility = DisplayVisibility(settings: try settings(off: id))
            XCTAssertFalse(visibility.showsQuota(off))
            XCTAssertFalse(visibility.showsUsage(off), "a product's usage goes with it")
            XCTAssertTrue(visibility.showsQuota(on))
            XCTAssertTrue(visibility.showsUsage(on))
            XCTAssertTrue(visibility.showsPage(off))
        }
        let neither = DisplayVisibility(settings: try settings(off: .geminiWebQuota, .antigravityQuota))
        XCTAssertFalse(neither.showsPage(.gemini))
        // A subscription's switch is about its account, not local usage.
        let codex = DisplayVisibility(settings: try settings(off: .chatGPTQuota, .chatGPTCredits))
        XCTAssertFalse(codex.showsQuotaCard(.codex))
        XCTAssertFalse(ToolType.codex.coreProviderMembers.contains(where: codex.showsQuota), "a retired member is no quota")
        XCTAssertTrue(codex.showsUsage(.codex))
        XCTAssertTrue(codex.showsPage(.codex))
    }

    func testAHiddenCompanyHidesItsAPICreditsToo() throws {
        var settings = settings([.claude])
        settings.setDisplayItem(try XCTUnwrap(DisplayItemCatalog.item(.openAIAPICredits)), on: true)
        XCTAssertFalse(DisplayVisibility(settings: settings).showsAPICredits(.openAI))
    }

    // MARK: Layouts

    func testAFieldStripIsFilteredWithoutBeingEdited() throws {
        let item = MenuBarItemSettings(kind: .compact, isVisible: true, selectedFieldIds: [
            "claude.duet_weekly", "codex.weekly", "claude.weekly", "someday.unknown",
        ])
        XCTAssertEqual(
            DisplayVisibility(settings: try settings(off: .claudeDuet)).project(item)?.selectedFieldIds,
            ["codex.weekly", "claude.weekly", "someday.unknown"])
        XCTAssertEqual(DisplayVisibility(settings: settings()).project(item), item)
        let onlyDuet = MenuBarItemSettings(kind: .compact, isVisible: true, selectedFieldIds: ["claude.duet_weekly"])
        XCTAssertNil(DisplayVisibility(settings: try settings(off: .claudeDuet)).project(onlyDuet),
                     "an emptied strip falls back to the app's icon")
    }

    func testAComposedStripLosesTheGroupAndTheLogoOfAHiddenSource() throws {
        let kept = MenuBarSegment(tokens: [.newLogo(.codex), .newQuota(fieldId: "codex.weekly")])
        let mixed = MenuBarSegment(tokens: [.newQuota(fieldId: "claude.weekly"), .newQuota(fieldId: "claude.duet_weekly")])
        let gone = MenuBarSegment(tokens: [.newLogo(.antigravity), MenuBarToken(kind: .text("AG")),
                                           .newQuota(fieldId: "antigravity.gemini_weekly")])
        let strip = MenuBarComposition(isEnabled: true, template: .roomy, segments: [kept, mixed, gone])
        let shown = DisplayVisibility(settings: try settings(off: .claudeDuet, .antigravityQuota)).project(strip)
        XCTAssertEqual(shown.segments.map(\.id), [kept.id, mixed.id])
        XCTAssertEqual(shown.referencedFieldIds, ["codex.weekly", "claude.weekly"])
        XCTAssertEqual(strip.segments.count, 3)
    }

    func testACanvasLosesTheElementsOfAHiddenSource() throws {
        var layout = MiniCanvasLayout()
        _ = layout.add(.ring, fieldID: "codex.weekly", x: 0, y: 0)
        _ = layout.add(.ring, fieldID: "claude.duet_weekly", x: 40, y: 40)
        let shown = DisplayVisibility(settings: try settings(off: .claudeDuet)).project(layout)
        XCTAssertEqual(shown.elements.compactMap(\.fieldID), ["codex.weekly"])
        XCTAssertEqual(layout.elements.count, 2)
    }

    func testReorderingWhatIsShownKeepsHiddenFieldsInPlace() {
        XCTAssertEqual(DisplayVisibility.reordering(["a", "hidden", "b", "c"], to: ["c", "a", "b"]), ["c", "hidden", "a", "b"])
        XCTAssertEqual(DisplayVisibility.reordering(["a", "b"], to: ["b", "a"]), ["b", "a"])
    }

    // MARK: Device sync

    func testHiddenSourcesReachTheSyncedArrangement() throws {
        var settings = try settings(off: .chatGPTQuota, .claudeDuet, .claudeCredits, .museAgentQuota)
        settings.setDisplayItem(try XCTUnwrap(DisplayItemCatalog.item(.openAIAPICredits)), on: true)
        let presentation = settings.deviceSyncQuotaPresentation(registry: .empty)
        // Hiding `codex` as a provider would hide the credits still on.
        XCTAssertEqual(presentation.hiddenProviders, [.chatgptChat, .museAgent])
        let wire = try XCTUnwrap(presentation.wire)
        let buckets = wire["hidden_buckets"]?.items?.compactMap { item in
            item["provider"]?.text.flatMap { provider in item["bucket"]?.text.map { provider + "." + $0 } }
        }
        XCTAssertEqual(buckets, ["claude.duet_daily", "claude.duet_weekly"]
            + MenuBarFieldCatalog.codexFields.map(\.id).sorted())
        XCTAssertEqual(presentation.hiddenAmounts?.map { "\($0.provider)/\($0.amountClass.rawValue)" }.sorted(),
                       ["claude/subscription_credits", "codex/reset_credits"])
        let untouched = self.settings().deviceSyncQuotaPresentation(registry: .empty)
        XCTAssertNil(untouched.hiddenBuckets)
        XCTAssertNil(untouched.hiddenAmounts)
        XCTAssertEqual(untouched.hiddenProviders, RetiredQuotaProviders.tools)
    }

    // MARK: Cursor is Grok Build

    func testNoQuotaLabelSaysCursor() {
        let tool = ToolType.cursor
        var labels = [tool.quotaSubProviderName(), tool.toolName, tool.productName, tool.menuTitle, tool.displayName]
        labels += MenuBarFieldCatalog.allFields.flatMap { [$0.displayTitle, $0.displayDefaultLabel] }
        // What readings, caches and synced records still carry.
        labels += ["Cursor", "Cursor Models", "Cursor Models · Monthly"].map(QuotaGroupLabelLocalizer.displayComposed)
        labels += DisplayItemCatalog.all.map(\.name)
        labels += QuotaShareBreakdown(shares: [.init(label: "Cursor", usedPercent: 4), .init(label: "Grok Build", usedPercent: 3)])?
            .rows.map(\.label) ?? []
        for label in labels { XCTAssertFalse(label.localizedCaseInsensitiveContains("cursor"), label) }
        XCTAssertEqual(tool.quotaSubProviderName(), "Grok Build")
        XCTAssertEqual(tool.quotaSubProviderName(bucketID: "grok_bot_weekly"), "Grok Bot")
    }

    /// Everything saved, synced or shared with Vibe Bar Desktop under the old
    /// name is still found under it.
    func testTheRenameMovesNoIdentifier() throws {
        XCTAssertEqual(ToolType.cursor.rawValue, "cursor")
        XCTAssertEqual(SubProviderID.cursor.rawValue, "cursor")
        XCTAssertEqual(HarnessID.cursor.rawValue, "cursor")
        XCTAssertEqual(MenuBarFieldCatalog.cursorFields.map(\.id), ["cursor.models", "cursor.other_models"])
        XCTAssertEqual(MenuBarFieldCatalog.quotaGroupKey(tool: .cursor, bucketId: "models"), "cursor.models")
        XCTAssertEqual(MenuBarFieldCatalog.subProviderLabelKey(tool: .cursor, name: ToolType.cursor.quotaSubProviderName()),
                       "subprovider:cursor/Cursor")
        XCTAssertEqual(QuotaShareVocabulary.syncLabel("Cursor"), "Cursor")
        let card = try XCTUnwrap(OverviewQuotaPartition.partitions(
            tool: .cursor, buckets: [bucket("models", group: "Cursor Models")], granularity: .subProvider).first)
        XCTAssertEqual(card.subProvider, "Grok Build")
        XCTAssertEqual(card.id, "overview-quota:cursor:subprovider:" + Data("Cursor\u{0}".utf8).base64EncodedString())
    }
}

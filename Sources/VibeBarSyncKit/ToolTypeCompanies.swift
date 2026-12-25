/// How the quota axis groups tools into companies, and the names each level
/// shows. These are the Mac's rules; they live in the kit so a viewer phone
/// orders, groups and titles a synced account exactly as the Mac's Overview
/// does (`SyncQuotaLayout`). Pure switches over the cases: no settings, no
/// storage.
extension ToolType {
    // MARK: - Membership

    /// True for providers that get a dedicated popover card, a SettingsView
    /// panel, and multi-source credential fallback. Primary providers are a
    /// proper subset of this set; partial-primary providers (Gemini,
    /// Antigravity, Grok, Cursor, Muse Code, Devin, Mistral Vibe) live here
    /// without dedicated menu-bar item kinds.
    public var supportsDedicatedCard: Bool {
        switch self {
        case .codex, .chatgptChat, .claude, .gemini, .antigravity, .grok, .cursor, .muse, .museAgent, .devin, .mistralVibe: return true
        case .alibaba, .alibabaTokenPlan, .copilot, .zai, .minimax, .kimi, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan, .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass, .kilo, .kiro, .ollama, .openRouter, .deepSeek, .typeSafe, .warp, .noQuotaHarness:
            return false
        }
    }

    /// True for providers that show up on the Misc settings tab and in
    /// `defaultMiscProviderInstances`. Equivalent to "no dedicated card" —
    /// narrower than `isMisc`, which still reports true for the
    /// partial-primary tools so legacy `tool.isMisc` callers keep working.
    public var isMiscPageProvider: Bool {
        !supportsDedicatedCard && isQuotaProvider
    }

    /// False only for `.noQuotaHarness`, the ledger identity of the harnesses
    /// that draw on no tracked quota. Every quota, company, provider and
    /// status list leaves it out; only usage surfaces (which name harnesses,
    /// not providers) show its rows.
    public var isQuotaProvider: Bool { self != .noQuotaHarness }

    /// `allCases` without `.noQuotaHarness`: the tools a quota, settings or
    /// provider surface may list.
    public static let quotaProviderCases: [ToolType] = allCases.filter(\.isQuotaProvider)

    /// One representative tool for each L1 provider shown in Overview and
    /// Settings, in the default order. Google AI is represented by Gemini;
    /// AntiGravity maps back to the same provider so one visibility switch
    /// controls the combined card. Muse Code represents Meta AI (Muse, the
    /// personal agent, maps back to it); Cognition and Mistral AI each have
    /// one SubProvider, which represents its company. Read from the
    /// dedicated companies in `ProviderCatalog`, in their order.
    public static let coreProviderRepresentatives: [ToolType] =
        ProviderCatalog.companies.compactMap(\.quotaRepresentativeTool)

    public var coreProviderRepresentative: ToolType? {
        switch self {
        case .codex, .claude, .gemini, .grok, .muse, .devin, .mistralVibe:
            return self
        case .chatgptChat:
            return .codex
        case .museAgent:
            return .muse
        case .antigravity:
            return .gemini
        case .cursor:
            return .grok
        case .alibaba, .alibabaTokenPlan, .copilot, .zai, .minimax, .kimi,
             .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan,
             .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass,
             .kilo, .kiro, .ollama, .openRouter, .deepSeek, .typeSafe, .warp, .noQuotaHarness:
            return nil
        }
    }

    /// The quota product shown on the native Overview and provider page: the
    /// catalogue's ChatGPT product, over ChatGPT Agentic and ChatGPT Chat.
    public static var chatGPTQuotaTitle: String {
        guard let product = ProviderCatalog.product(.chatGPT) else {
            preconditionFailure("ProviderCatalog has no ChatGPT product")
        }
        return product.name
    }

    /// Whether this tool's quota is one of the ChatGPT product's SubProviders.
    public var isChatGPTQuotaSource: Bool {
        ProviderCatalog.quotaIdentity(tool: self, bucketID: nil)?.product?.id == .chatGPT
    }

    /// The adapters remain separate even where their quotas share one card.
    public static func chatGPTQuotaSources(includeChat: Bool) -> [Self] {
        includeChat ? [.codex, .chatgptChat] : [.codex]
    }

    /// Quota sources represented by one L1 company filter / aggregate row,
    /// in the order the company's card lists them.
    public var coreProviderMembers: [ToolType] {
        switch coreProviderRepresentative ?? self {
        case .codex: Self.chatGPTQuotaSources(includeChat: true)
        case .claude: [.claude]
        case .muse: [.muse, .museAgent]
        case .devin: [.devin]
        case .mistralVibe: [.mistralVibe]
        case .gemini: [.gemini, .antigravity]
        case .grok: [.grok, .cursor]
        default: [self]
        }
    }

    /// The SubProvider name saved identities are built from: Overview card
    /// ids and custom SubProvider labels carry a name, so a renamed
    /// SubProvider keeps the one it was saved under.
    public func storedSubProviderName(_ name: String) -> String {
        self == .cursor && name == quotaSubProviderName() ? "Cursor" : name
    }

    /// The Misc page's providers in their default order.
    public static let miscPageProviders: [ToolType] =
        allCases.filter { $0.isMiscPageProvider }

    // MARK: - Names
    //
    // Every UI surface that needs to identify a provider picks one of
    // three explicit levels from `hierarchy` and stays at that level:
    //
    //   L1 vendor      → enterprise / brand owner
    //   L2 SubProvider → service group inside that owner
    //   L3 tool        → the specific surface Vibe Bar tracks (Codex,
    //                Claude Code, Gemini Web, AntiGravity, Grok CLI)

    /// Level 1 — the vendor that issues the plan / bills the account.
    public var vendorName: String { hierarchy.vendor }

    /// Level 2 — the SubProvider inside an enterprise / brand owner.
    public var productName: String { hierarchy.product }

    /// Level 3 — the specific surface Vibe Bar tracks usage for.
    public var toolName: String { hierarchy.tool }

    /// L2 SubProvider name used inside an L1 enterprise/brand card. Quota and
    /// model group names sit one level below this. Grok Bot shares Cursor's
    /// adapter but is intentionally promoted to its own SubProvider: the
    /// bucket picks it (`ProviderCatalog.quotaIdentity(tool:bucketID:)`).
    public func quotaSubProviderName(bucketID: String? = nil) -> String {
        ProviderCatalog.quotaIdentity(tool: self, bucketID: bucketID)?.subProviderName ?? productName
    }
}

import Foundation

// MARK: - The provider catalogue
//
// One set of tables for companies, products, SubProviders, harnesses, price
// families, shared-pool definitions and brand marks, with typed identifiers
// (`CatalogIdentifiers.swift`) and typed relations. Every client reads it from
// here; `docs/contracts/provider-catalog-v1.json` and `docs/provider-catalog.md`
// are rendered from it (`ProviderCatalogContractTests`), and
// `quota-naming-v1.json`'s hierarchy is generated from that file in turn.
//
// **Two axes, kept apart in the types.**
//
// - A `SubProvider` is on the **quota axis**: an L2 inside an L1 `ProviderCompany`,
//   read from one or more `QuotaSource`s. Quota surfaces list companies and
//   SubProviders, resolved through `quotaIdentity(tool:bucketID:)`.
// - A `UsageHarness` is on the **usage axis**: the CLI or app that produced
//   a session. Usage surfaces list harnesses. A harness records the company
//   it is filed under for display and its *ledger classification* — the
//   ledger tool its rows are stored under and that tool's SubProvider — and
//   is never a member of a SubProvider list, nor a SubProvider of a harness
//   list.
// - A `PriceFamily` is a price table and the labels a no-quota harness tries
//   against it. It is not a statement that a model has a price, nor of who
//   built the model.
//
// Only facts the code already states are recorded. Where it has none, or two
// places disagree, the field is absent and `docs/provider-catalog.md` lists
// the open question.

public enum ProviderCatalog {
    // MARK: Companies

    /// Dedicated companies in Overview's default order, then misc companies in
    /// the order their first SubProvider appears on the Misc page, then
    /// companies with no quota that only have a harness filed under them.
    public static let companies: [ProviderCompany] = [
        dedicated(.openAI, "OpenAI", representative: .codex, mark: nil,
             borrowedMarkReason: "ProviderIcon-codex is ChatGPT's mark, which is how OpenAI signs everything Vibe Bar tracks."),
        dedicated(.anthropic, "Anthropic", representative: .claude, mark: .anthropic),
        dedicated(.googleAI, "Google AI", representative: .gemini, mark: .googleAI),
        dedicated(.spaceXAI, "SpaceXSI", representative: .grok, mark: .spaceXAI),
        dedicated(.metaAI, "Meta AI", representative: .muse, mark: .metaAI),
        dedicated(.cognition, "Cognition", representative: .devin, mark: .cognition),
        dedicated(.mistralAI, "Mistral AI", representative: .mistralVibe, mark: .mistralAI),
        misc(.alibaba, "Alibaba"),
        misc(.github, "GitHub"),
        misc(.zhipu, "Zhipu"),
        misc(.minimax, "MiniMax"),
        misc(.moonshot, "Moonshot"),
        misc(.xiaomi, "Xiaomi"),
        misc(.iflytek, "iFlytek"),
        misc(.tencent, "Tencent"),
        misc(.bytedance, "ByteDance"),
        misc(.baidu, "Baidu"),
        misc(.openCode, "OpenCode"),
        misc(.vercel, "Vercel"),
        misc(.kilo, "Kilo"),
        misc(.kiro, "Kiro"),
        misc(.ollama, "Ollama"),
        misc(.openRouter, "OpenRouter"),
        misc(.warp, "Warp"),
        misc(.deepSeek, "DeepSeek"),
        misc(.typeSafe, "TypeSafe"),
    ]

    // MARK: Products

    /// Product brands the code states above several SubProviders. ChatGPT is
    /// the name of the card Overview, the provider page and the synced layout
    /// merge ChatGPT Agentic and ChatGPT Chat into, and their plans' prefix.
    public static let products: [ProviderProduct] = [
        ProviderProduct(id: .chatGPT, companyID: .openAI, name: "ChatGPT", markID: .chatGPT),
    ]

    // MARK: SubProviders (quota axis)

    /// One entry per L2, in `ToolType` declaration order of its whole-tool
    /// source; a bucket-scoped SubProvider follows its tool's.
    public static let subProviders: [SubProvider] = [
        whole(.chatGPTAgentic, .openAI, product: .chatGPT, "ChatGPT Agentic", [(.codex, "Codex")]),
        whole(.chatGPTChat, .openAI, product: .chatGPT, "ChatGPT Chat", [(.chatgptChat, "ChatGPT Chat")]),
        whole(.claude, .anthropic, "Claude", [(.claude, "Claude Code")]),
        whole(.bailian, .alibaba, "Bailian", [(.alibaba, "Coding Plan"), (.alibabaTokenPlan, "Token Plan")]),
        whole(.geminiWeb, .googleAI, "Gemini Web", [(.gemini, "Gemini Web")]),
        whole(.antigravity, .googleAI, "AntiGravity", [(.antigravity, "AntiGravity")]),
        whole(.grok, .spaceXAI, "Grok", [(.grok, "Grok")]),
        whole(.githubCopilot, .github, "Copilot", [(.copilot, "GitHub Copilot")]),
        whole(.glm, .zhipu, "GLM", [(.zai, "GLM Coding Plan")]),
        whole(.minimax, .minimax, "MiniMax", [(.minimax, "MiniMax Token Plan")]),
        whole(.kimi, .moonshot, "Kimi", [(.kimi, "Kimi Coding Plan")]),
        // Cursor was renamed Grok Build. The id, the tool and every id stored
        // under them stay `cursor`; only the name shown changed. The Cursor
        // app's own sessions are still the `cursor` harness.
        SubProvider(id: .cursor, companyID: .spaceXAI, productID: nil, name: "Grok Build",
                    quotaSources: [QuotaSource(tool: .cursor, buckets: .allExcept([grokBotBucketID]),
                                               toolName: "Grok Build", grouping: .byNamingRules)],
                    brandMark: nil),
        // Grok Bot shares Cursor's adapter: its quota is Cursor's
        // `grok_bot_weekly` bucket, promoted to its own SubProvider with no
        // L3 group under it. This entry is the only place that rule lives.
        SubProvider(id: .grokBot, companyID: .spaceXAI, productID: nil, name: "Grok Bot",
                    quotaSources: [QuotaSource(tool: .cursor, buckets: .only([grokBotBucketID]),
                                               toolName: nil, grouping: .ungrouped)],
                    brandMark: .grokBot),
        whole(.museCode, .metaAI, "Muse Code", [(.muse, "Muse Code")]),
        whole(.museAgent, .metaAI, "Muse", [(.museAgent, "Muse")]),
        whole(.devin, .cognition, "Devin", [(.devin, "Devin")]),
        whole(.mistralVibe, .mistralAI, "Mistral Vibe", [(.mistralVibe, "Mistral Vibe")]),
        whole(.mimo, .xiaomi, "MiMo", [(.mimo, "MiMo Token Plan")]),
        whole(.iflytekSpark, .iflytek, "Spark", [(.iflytek, "Spark Coding Plan")]),
        whole(.hunyuan, .tencent, "Hunyuan",
              [(.tencentHunyuan, "Hunyuan Coding Plan"), (.tencentTokenPlan, "Hunyuan Token Plan")]),
        whole(.doubao, .bytedance, "Doubao",
              [(.volcengine, "Doubao Coding Plan"), (.volcengineAgentPlan, "Doubao Agent Plan")]),
        whole(.qianfan, .baidu, "Qianfan", [(.baiduQianfan, "Qianfan Coding Plan")]),
        whole(.openCodeGo, .openCode, "OpenCode Go", [(.openCodeGo, "OpenCode Go")]),
        whole(.vercelTokenPass, .vercel, "Token Pass", [(.vercelTokenPass, "Vercel Token Pass")]),
        whole(.kilo, .kilo, "Kilo", [(.kilo, "Kilo")]),
        whole(.kiro, .kiro, "Kiro", [(.kiro, "Kiro")]),
        whole(.ollama, .ollama, "Ollama", [(.ollama, "Ollama")]),
        whole(.openRouter, .openRouter, "OpenRouter", [(.openRouter, "OpenRouter")]),
        whole(.warp, .warp, "Warp", [(.warp, "Warp")]),
        whole(.deepSeek, .deepSeek, "DeepSeek", [(.deepSeek, "DeepSeek")]),
        whole(.typeSafe, .typeSafe, "TypeSafe", [(.typeSafe, "TypeSafe")]),
    ]

    /// The bucket of Cursor's that is Grok Bot rather than Grok Build.
    public static let grokBotBucketID = "grok_bot_weekly"

    // MARK: Harnesses (usage axis)

    /// Every session-library harness, in its declaration order. `company` is
    /// where Vibe Bar files the harness for display (`Harness.companyName`),
    /// not who made it; `ledger` / `under` are its ledger classification.
    public static let harnesses: [UsageHarness] = [
        harness(.codex, "Codex", company: .openAI, ledger: .codex, under: .chatGPTAgentic, isDefault: true,
                brandMark: .codex),
        harness(.chatgptWork, "ChatGPT Work", company: .openAI, ledger: .codex, under: .chatGPTAgentic),
        harness(.claudeCode, "Claude Code", company: .anthropic, ledger: .claude, under: .claude, isDefault: true),
        harness(.claudeCowork, "Claude Cowork", company: .anthropic, ledger: .claude, under: .claude),
        harness(.geminiCLI, "Gemini CLI", company: .googleAI, ledger: .gemini, under: .geminiWeb, isDefault: true),
        harness(.antigravity, "AntiGravity", company: .googleAI, ledger: .antigravity, under: .antigravity,
                isDefault: true),
        harness(.grokBuild, "Grok Build", company: .spaceXAI, ledger: .grok, under: .grok, isDefault: true),
        harness(.cursor, "Cursor", company: .spaceXAI, ledger: .cursor, under: .cursor, isDefault: true),
        // The ledger stores a tool, not a bucket: Grok Bot's dashboard rows sit
        // on Cursor's tool, so they are filed with Cursor's — the SubProvider
        // that tool resolves to — and no per-tool total can tell them apart.
        harness(.grokBot, "Grok Bot", company: .spaceXAI, ledger: .cursor, under: .cursor, brandMark: .grokBot),
        harness(.museCode, "Muse Code", company: .metaAI, ledger: .muse, under: .museCode, isDefault: true),
        harness(.museAgent, "Muse", company: .metaAI, ledger: .museAgent, under: .museAgent, isDefault: true),
        harness(.devin, "Devin", company: .cognition, ledger: .devin, under: .devin, isDefault: true),
        harness(.mistralVibe, "Mistral Vibe", company: .mistralAI, ledger: .mistralVibe, under: .mistralVibe,
                isDefault: true),
        harness(.deepSeekHarness, "DeepSeek Harness", company: .deepSeek, ledger: .noQuotaHarness, under: nil,
                placeholder: "fish"),
        harness(.openCode, "OpenCode", company: .openCode, ledger: .noQuotaHarness, under: nil,
                brandTool: .openCodeGo),
        harness(.workBuddy, "WorkBuddy", company: .tencent, ledger: .noQuotaHarness, under: nil,
                placeholder: "briefcase"),
        harness(.codeBuddy, "CodeBuddy Code", company: .tencent, ledger: .noQuotaHarness, under: nil,
                placeholder: "curlybraces"),
    ]

    // MARK: Price families

    /// Every price table, in `PricingProviderFamily` order, with the labels a
    /// no-quota harness tries against it (`PriceFamily` says what that does
    /// and does not mean).
    public static let priceFamilies: [PriceFamily] = [
        PriceFamily(id: .codex, pricingTool: .codex,
                    noQuotaModelIDPrefixes: ["gpt", "o3", "o4", "codex"], noQuotaProviderAliases: ["openai"]),
        PriceFamily(id: .claude, pricingTool: .claude,
                    noQuotaModelIDPrefixes: ["claude"], noQuotaProviderAliases: ["anthropic", "claude"]),
        PriceFamily(id: .gemini, pricingTool: .gemini,
                    noQuotaModelIDPrefixes: ["gemini"],
                    noQuotaProviderAliases: ["google", "gemini", "google-vertex", "vertex", "vertexai",
                                             "google-ai-studio"]),
        // AntiGravity's table holds the Gemini and Claude rows it names; it is
        // reached only through AntiGravity's own rows, never by label.
        PriceFamily(id: .antigravity, pricingTool: .antigravity,
                    noQuotaModelIDPrefixes: [], noQuotaProviderAliases: []),
        PriceFamily(id: .grok, pricingTool: .grok,
                    noQuotaModelIDPrefixes: ["grok"], noQuotaProviderAliases: ["xai", "x-ai", "grok"]),
        PriceFamily(id: .muse, pricingTool: .muse,
                    noQuotaModelIDPrefixes: [], noQuotaProviderAliases: ["meta", "meta-llama"]),
        PriceFamily(id: .mistral, pricingTool: .mistralVibe,
                    noQuotaModelIDPrefixes: ["mistral", "devstral", "codestral", "magistral", "ministral"],
                    noQuotaProviderAliases: ["mistral", "mistralai"]),
        PriceFamily(id: .cognition, pricingTool: .devin, noQuotaModelIDPrefixes: [], noQuotaProviderAliases: []),
    ]

    /// No-quota harnesses only: `<provider>/` prefixes of model makers with no
    /// price table here. A label naming one stays unpriced rather than
    /// borrowing another table's rates.
    public static let unpricedModelProviders: [String] = [
        "deepseek", "minimax", "moonshot", "moonshotai", "kimi", "zhipu", "zhipuai", "zai", "z-ai",
        "qwen", "alibaba", "dashscope", "bailian", "xiaomi", "mimo", "tencent", "hunyuan",
        "volcengine", "doubao", "bytedance", "baidu", "qianfan", "iflytek",
    ]

    // MARK: Shared pools

    /// Static pool definitions only; membership is decided at runtime.
    public static let pools: [SharedPoolDefinition] = [
        SharedPoolDefinition(id: .xSubscription, name: SyncQuotaSharedPool.xSubscriptionName,
                             brandMark: .xSubscription),
    ]

    // MARK: Marks

    /// Every mark the catalogue names, and the asset each is drawn from.
    public static let marks: [MarkDefinition] = [
        mark(.chatGPT, "ProviderIcon-codex"),
        mark(.codex, "ProviderIcon-codex-session"),
        mark(.claude, "ProviderIcon-claude"),
        mark(.anthropic, "ProviderIcon-anthropic"),
        mark(.bailian, "ProviderIcon-alibaba"),
        mark(.geminiWeb, "ProviderIcon-gemini"),
        mark(.googleAI, "ProviderIcon-googleai"),
        mark(.antigravity, "ProviderIcon-antigravity"),
        mark(.grok, "ProviderIcon-grok"),
        mark(.spaceXAI, "ProviderIcon-spacexai"),
        mark(.grokBot, "ProviderIcon-grokbot"),
        mark(.xSubscription, "ProviderIcon-xsubscription"),
        mark(.githubCopilot, "ProviderIcon-copilot"),
        mark(.zhipu, "ProviderIcon-zai"),
        mark(.minimax, "ProviderIcon-minimax"),
        mark(.kimi, "ProviderIcon-kimi"),
        mark(.cursor, "ProviderIcon-cursor"),
        mark(.museCode, "ProviderIcon-muse"),
        mark(.museAgent, "ProviderIcon-museagent"),
        mark(.metaAI, "ProviderIcon-metaai"),
        mark(.devin, "ProviderIcon-devin"),
        mark(.cognition, "ProviderIcon-cognition"),
        mark(.mistralVibe, "ProviderIcon-mistral-vibe"),
        mark(.mistralAI, "ProviderIcon-mistral"),
        mark(.mimo, "ProviderIcon-mimo"),
        mark(.iflytek, "ProviderIcon-iflytek"),
        mark(.hunyuan, "ProviderIcon-tencentHunyuan"),
        mark(.doubao, "ProviderIcon-volcengine"),
        mark(.qianfan, "ProviderIcon-baiduQianfan"),
        mark(.openCodeGo, "ProviderIcon-opencodego"),
        mark(.vercel, "ProviderIcon-vercel"),
        mark(.kilo, "ProviderIcon-kilo"),
        mark(.kiro, "ProviderIcon-kiro"),
        mark(.ollama, "ProviderIcon-ollama"),
        mark(.openRouter, "ProviderIcon-openrouter"),
        mark(.warp, "ProviderIcon-warp"),
        mark(.deepSeek, "ProviderIcon-deepseek"),
        mark(.typeSafe, "ProviderIcon-typesafe"),
    ]

    // MARK: - Lookups by identifier

    public static func company(_ id: CompanyID) -> ProviderCompany? { companiesByID[id] }
    public static func product(_ id: ProductID) -> ProviderProduct? { productsByID[id] }
    public static func subProvider(_ id: SubProviderID) -> SubProvider? { subProvidersByID[id] }
    public static func harness(_ id: HarnessID) -> UsageHarness? { harnessesByID[id] }
    public static func priceFamily(_ id: PriceFamilyID) -> PriceFamily? { priceFamiliesByID[id] }
    public static func pool(_ id: PoolID) -> SharedPoolDefinition? { poolsByID[id] }
    public static func mark(_ id: BrandMarkID) -> MarkDefinition? { marksByID[id] }

    /// The full Apple-side mark for a mark id — what the Mac and the iPhone
    /// draw — so a screen can draw any subject from the id the contract
    /// carries. A `BrandMark`'s id gives `.brand`; a tool mark's id gives
    /// `.tool` of the first `ToolType` (declaration order) that wears it, so
    /// for a mark two tools share (ChatGPT's, the misc plans') draw scale,
    /// fallback symbol and accent are that tool's. `nil` for an unknown id.
    public static func providerMark(_ id: BrandMarkID) -> ProviderMark? { providerMarksByID[id] }

    // MARK: - The quota-axis resolver

    /// The one entry point for a quota reading's identity: company, product
    /// if any, SubProvider, names, mark and grouping policy for bucket
    /// `bucketID` of `tool` — or, with `bucketID == nil`, for the tool as a
    /// whole. A bucket an `only` selector names resolves to that
    /// SubProvider (Cursor's `grok_bot_weekly` → Grok Bot); every other
    /// bucket to the tool's whole-tool source. `nil` for
    /// `.noQuotaHarness`, which is not on the quota axis.
    ///
    /// `ToolType.hierarchy`, `quotaSubProviderName(bucketID:)`,
    /// `BrandMark.company(for:)` and `BrandMark.subProvider(tool:bucketID:)`
    /// all forward here.
    public static func quotaIdentity(tool: ToolType, bucketID: String?) -> QuotaIdentity? {
        identitiesByTool[tool]?.first { $0.source.buckets.contains(bucketID) }
            .map { $0.at(bucketID) }
    }

    /// The grouping policy of `quotaIdentity(tool:bucketID:)`, without
    /// building the identity — for per-field paths such as the menu bar's
    /// group merge. `nil` where the identity is `nil`.
    public static func quotaGrouping(tool: ToolType, bucketID: String?) -> QuotaGroupingPolicy? {
        identitiesByTool[tool]?.first { $0.source.buckets.contains(bucketID) }?.source.grouping
    }

    // MARK: - Relations
    //
    // Lookups into indexes built once (below), because list rows call them.

    public static func products(ofCompany company: CompanyID) -> [ProviderProduct] {
        productsByCompany[company] ?? []
    }

    public static func subProviders(ofCompany company: CompanyID) -> [SubProvider] {
        subProvidersByCompany[company] ?? []
    }

    public static func subProviders(ofProduct product: ProductID) -> [SubProvider] {
        subProvidersByProduct[product] ?? []
    }

    /// Harnesses Vibe Bar files under `company` for display — not a claim
    /// about who made them.
    public static func harnesses(ofCompany company: CompanyID) -> [UsageHarness] {
        harnessesByCompany[company] ?? []
    }

    /// Harnesses whose rows the ledger files under `subProvider` — a storage
    /// classification, not a billing claim.
    public static func harnesses(ledgerClassifiedUnder subProvider: SubProviderID) -> [UsageHarness] {
        harnessesByLedgerSubProvider[subProvider] ?? []
    }

    /// The harness a ledger row of `tool` belongs to when nothing more
    /// specific was stamped (`LedgerClassification.defaultForTool`).
    public static func ledgerDefaultHarness(for tool: ToolType) -> UsageHarness? {
        ledgerDefaultHarnessByTool[tool]
    }

    /// The tables a no-quota harness's model label can select as a candidate
    /// (`PriceFamily.isNoQuotaLabelCandidate`) — not a promise of a price.
    public static let noQuotaLabelCandidateFamilies: [PriceFamily] = priceFamilies.filter(\.isNoQuotaLabelCandidate)

    /// The L1 / L2 / tool names of a quota tool as a whole.
    static func hierarchy(for tool: ToolType) -> ProviderHierarchy {
        guard let identity = quotaIdentity(tool: tool, bucketID: nil) else {
            preconditionFailure("\(tool.rawValue) has no whole-tool source in ProviderCatalog")
        }
        return ProviderHierarchy(vendor: identity.companyName,
                                 product: identity.subProviderName,
                                 tool: identity.toolName)
    }

    // MARK: - Indexes

    private static let companiesByID = index(companies, by: \.id)
    private static let productsByID = index(products, by: \.id)
    private static let subProvidersByID = index(subProviders, by: \.id)
    private static let harnessesByID = index(harnesses, by: \.id)
    private static let priceFamiliesByID = index(priceFamilies, by: \.id)
    private static let poolsByID = index(pools, by: \.id)
    private static let marksByID = index(marks, by: \.id)

    private static let productsByCompany = Dictionary(grouping: products, by: \.companyID)
    private static let subProvidersByCompany = Dictionary(grouping: subProviders, by: \.companyID)
    private static let subProvidersByProduct: [ProductID: [SubProvider]] =
        Dictionary(grouping: subProviders.filter { $0.productID != nil }, by: { $0.productID! })
    private static let harnessesByCompany = Dictionary(grouping: harnesses, by: \.companyID)
    private static let harnessesByLedgerSubProvider: [SubProviderID: [UsageHarness]] =
        Dictionary(grouping: harnesses.filter { $0.ledgerClassification.subProviderID != nil },
                   by: { $0.ledgerClassification.subProviderID! })
    /// One default per tool; `ProviderCatalogTests` proves there is never a
    /// second, so the first is the only one.
    private static let ledgerDefaultHarnessByTool: [ToolType: UsageHarness] = Dictionary(
        harnesses.filter(\.ledgerClassification.defaultForTool).map { ($0.ledgerTool, $0) },
        uniquingKeysWith: { first, _ in first }
    )

    private static let providerMarksByID: [BrandMarkID: ProviderMark] = {
        var table: [BrandMarkID: ProviderMark] = [:]
        for mark in BrandMark.allCases { table[mark.id] = .brand(mark) }
        for tool in ToolType.allCases {
            guard let id = tool.markID, table[id] == nil else { continue }
            table[id] = .tool(tool)
        }
        return table
    }()

    /// Every source's identity, resolved once; `only` selectors first so a
    /// bucket they name never falls through to the whole-tool source.
    private static let identitiesByTool: [ToolType: [QuotaIdentity]] = {
        var table: [ToolType: [QuotaIdentity]] = [:]
        for subProvider in subProviders {
            guard let company = companiesByID[subProvider.companyID] else {
                preconditionFailure("\(subProvider.id.rawValue) names an unknown company")
            }
            let product = subProvider.productID.flatMap { productsByID[$0] }
            for source in subProvider.quotaSources {
                table[source.tool, default: []].append(QuotaIdentity(
                    tool: source.tool, bucketID: nil, company: company, product: product,
                    subProvider: subProvider, source: source))
            }
        }
        return table.mapValues { identities in
            identities.filter { !$0.source.buckets.coversWholeTool }
                + identities.filter { $0.source.buckets.coversWholeTool }
        }
    }()

    private static func index<Entity, ID: Hashable>(_ entities: [Entity], by key: KeyPath<Entity, ID>) -> [ID: Entity] {
        Dictionary(entities.map { ($0[keyPath: key], $0) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: - Builders

    private static func dedicated(
        _ id: CompanyID, _ name: String, representative: ToolType,
        mark: BrandMark?, borrowedMarkReason: String? = nil
    ) -> ProviderCompany {
        ProviderCompany(id: id, name: name, quotaPlacement: .dedicated, quotaRepresentativeTool: representative,
                        brandMark: mark, borrowedMarkReason: borrowedMarkReason)
    }

    private static func misc(_ id: CompanyID, _ name: String) -> ProviderCompany {
        ProviderCompany(id: id, name: name, quotaPlacement: .misc, quotaRepresentativeTool: nil,
                        brandMark: nil, borrowedMarkReason: nil)
    }

    private static func whole(
        _ id: SubProviderID, _ company: CompanyID, product: ProductID? = nil, _ name: String,
        _ sources: [(ToolType, String)]
    ) -> SubProvider {
        SubProvider(id: id, companyID: company, productID: product, name: name,
                    quotaSources: sources.map {
                        QuotaSource(tool: $0.0, buckets: .all, toolName: $0.1, grouping: .byNamingRules)
                    },
                    brandMark: nil)
    }

    private static func harness(
        _ id: HarnessID, _ name: String, company: CompanyID, ledger tool: ToolType, under subProvider: SubProviderID?,
        isDefault: Bool = false, brandMark: BrandMark? = nil, brandTool: ToolType? = nil,
        placeholder: String = "terminal"
    ) -> UsageHarness {
        UsageHarness(id: id, displayName: name, companyID: company,
                     ledgerClassification: LedgerClassification(tool: tool, subProviderID: subProvider,
                                                                defaultForTool: isDefault),
                     brandMark: brandMark, brandTool: brandTool, placeholderSymbol: placeholder)
    }

    private static func mark(_ id: BrandMarkID, _ resourceName: String) -> MarkDefinition {
        MarkDefinition(id: id, resourceName: resourceName)
    }
}

private extension QuotaIdentity {
    func at(_ bucketID: String?) -> QuotaIdentity {
        QuotaIdentity(tool: tool, bucketID: bucketID, company: company, product: product,
                      subProvider: subProvider, source: source)
    }
}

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
//   a session. Usage surfaces list harnesses. A harness records its maker and
//   its *ledger classification* — which SubProvider's ledger tool its rows are
//   filed under — and is never a member of a SubProvider list, nor a
//   SubProvider of a harness list.
// - A `PriceFamily` names which price table a model id falls under. It is
//   not a statement of who built the model.
//
// Only facts the code already states are recorded. Where it has none, or two
// places disagree, the field is absent and `docs/provider-catalog.md` lists
// the open question.

public enum ProviderCatalog {
    // MARK: Companies

    /// Core companies in Overview's default order, then misc companies in the
    /// order their first SubProvider appears on the Misc page, then companies
    /// that only make a harness.
    public static let companies: [ProviderCompany] = [
        core(.openAI, "OpenAI", representative: .codex, mark: nil,
             borrowedMarkReason: "ProviderIcon-codex is ChatGPT's mark, which is how OpenAI signs everything Vibe Bar tracks."),
        core(.anthropic, "Anthropic", representative: .claude, mark: .anthropic),
        core(.googleAI, "Google AI", representative: .gemini, mark: .googleAI),
        core(.spaceXAI, "SpaceXAI", representative: .grok, mark: .spaceXAI),
        core(.metaAI, "Meta AI", representative: .muse, mark: .metaAI),
        core(.cognition, "Cognition", representative: .devin, mark: .cognition),
        core(.mistralAI, "Mistral AI", representative: .mistralVibe, mark: .mistralAI),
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
        ProviderCompany(id: .deepSeek, name: "DeepSeek", tier: .usageOnly,
                representativeTool: nil, brandMark: nil, borrowedMarkReason: nil),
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
        whole(.copilot, .github, "Copilot", [(.copilot, "GitHub Copilot")]),
        whole(.glm, .zhipu, "GLM", [(.zai, "GLM Coding Plan")]),
        whole(.minimax, .minimax, "MiniMax", [(.minimax, "MiniMax Token Plan")]),
        whole(.kimi, .moonshot, "Kimi", [(.kimi, "Kimi Coding Plan")]),
        SubProvider(id: .cursor, companyID: .spaceXAI, productID: nil, name: "Cursor",
                    quotaSources: [QuotaSource(tool: .cursor, buckets: .allExcept([grokBotBucketID]),
                                               toolName: "Cursor", grouping: .grouped)],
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
        whole(.spark, .iflytek, "Spark", [(.iflytek, "Spark Coding Plan")]),
        whole(.hunyuan, .tencent, "Hunyuan",
              [(.tencentHunyuan, "Hunyuan Coding Plan"), (.tencentTokenPlan, "Hunyuan Token Plan")]),
        whole(.doubao, .bytedance, "Doubao",
              [(.volcengine, "Doubao Coding Plan"), (.volcengineAgentPlan, "Doubao Agent Plan")]),
        whole(.qianfan, .baidu, "Qianfan", [(.baiduQianfan, "Qianfan Coding Plan")]),
        whole(.openCodeGo, .openCode, "OpenCode Go", [(.openCodeGo, "OpenCode Go")]),
        whole(.tokenPass, .vercel, "Token Pass", [(.vercelTokenPass, "Vercel Token Pass")]),
        whole(.kilo, .kilo, "Kilo", [(.kilo, "Kilo")]),
        whole(.kiro, .kiro, "Kiro", [(.kiro, "Kiro")]),
        whole(.ollama, .ollama, "Ollama", [(.ollama, "Ollama")]),
        whole(.openRouter, .openRouter, "OpenRouter", [(.openRouter, "OpenRouter")]),
        whole(.warp, .warp, "Warp", [(.warp, "Warp")]),
    ]

    /// The bucket of Cursor's that is Grok Bot rather than Cursor.
    public static let grokBotBucketID = "grok_bot_weekly"

    // MARK: Harnesses (usage axis)

    /// Every session-library harness, in its declaration order.
    public static let harnesses: [UsageHarness] = [
        harness(.codex, "Codex", maker: .openAI, ledger: .chatGPTAgentic, isDefault: true, brandMark: .codex),
        harness(.chatgptWork, "ChatGPT Work", maker: .openAI, ledger: .chatGPTAgentic),
        harness(.claudeCode, "Claude Code", maker: .anthropic, ledger: .claude, isDefault: true),
        harness(.claudeCowork, "Claude Cowork", maker: .anthropic, ledger: .claude),
        harness(.geminiCLI, "Gemini CLI", maker: .googleAI, ledger: .geminiWeb, isDefault: true),
        harness(.antigravity, "AntiGravity", maker: .googleAI, ledger: .antigravity, isDefault: true),
        harness(.grokBuild, "Grok Build", maker: .spaceXAI, ledger: .grok, isDefault: true),
        harness(.cursor, "Cursor", maker: .spaceXAI, ledger: .cursor, isDefault: true),
        harness(.grokBot, "Grok Bot", maker: .spaceXAI, ledger: .grokBot, brandMark: .grokBot),
        harness(.museCode, "Muse Code", maker: .metaAI, ledger: .museCode, isDefault: true),
        harness(.museAgent, "Muse", maker: .metaAI, ledger: .museAgent, isDefault: true),
        harness(.devin, "Devin", maker: .cognition, ledger: .devin, isDefault: true),
        harness(.mistralVibe, "Mistral Vibe", maker: .mistralAI, ledger: .mistralVibe, isDefault: true),
        harness(.deepSeekHarness, "DeepSeek Harness", maker: .deepSeek, ledger: nil, placeholder: "fish"),
        harness(.openCode, "OpenCode", maker: .openCode, ledger: nil, brandTool: .openCodeGo),
        harness(.workBuddy, "WorkBuddy", maker: .tencent, ledger: nil, placeholder: "briefcase"),
        harness(.codeBuddy, "CodeBuddy Code", maker: .tencent, ledger: nil, placeholder: "curlybraces"),
    ]

    // MARK: Price families

    /// Every price table, in `PricingProviderFamily` order.
    public static let priceFamilies: [PriceFamily] = [
        PriceFamily(id: .codex, pricesTool: .codex,
                    modelIDPrefixes: ["gpt", "o3", "o4", "codex"], providerAliases: ["openai"]),
        PriceFamily(id: .claude, pricesTool: .claude,
                    modelIDPrefixes: ["claude"], providerAliases: ["anthropic", "claude"]),
        PriceFamily(id: .gemini, pricesTool: .gemini,
                    modelIDPrefixes: ["gemini"],
                    providerAliases: ["google", "gemini", "google-vertex", "vertex", "vertexai", "google-ai-studio"]),
        // AntiGravity's table holds the Gemini and Claude rows it names; it is
        // reached only through AntiGravity's own rows, never by label.
        PriceFamily(id: .antigravity, pricesTool: .antigravity, modelIDPrefixes: [], providerAliases: []),
        PriceFamily(id: .grok, pricesTool: .grok,
                    modelIDPrefixes: ["grok"], providerAliases: ["xai", "x-ai", "grok"]),
        PriceFamily(id: .muse, pricesTool: .muse, modelIDPrefixes: [], providerAliases: ["meta", "meta-llama"]),
        PriceFamily(id: .mistral, pricesTool: .mistralVibe,
                    modelIDPrefixes: ["mistral", "devstral", "codestral", "magistral", "ministral"],
                    providerAliases: ["mistral", "mistralai"]),
        PriceFamily(id: .cognition, pricesTool: .devin, modelIDPrefixes: [], providerAliases: []),
    ]

    /// `<provider>/` prefixes of model makers with no price table here: a
    /// label naming one stays unpriced rather than borrowing another table's
    /// rates.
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
        mark(.alibaba, "ProviderIcon-alibaba"),
        mark(.gemini, "ProviderIcon-gemini"),
        mark(.googleAI, "ProviderIcon-googleai"),
        mark(.antigravity, "ProviderIcon-antigravity"),
        mark(.grok, "ProviderIcon-grok"),
        mark(.spaceXAI, "ProviderIcon-spacexai"),
        mark(.grokBot, "ProviderIcon-grokbot"),
        mark(.xSubscription, "ProviderIcon-xsubscription"),
        mark(.copilot, "ProviderIcon-copilot"),
        mark(.zai, "ProviderIcon-zai"),
        mark(.minimax, "ProviderIcon-minimax"),
        mark(.kimi, "ProviderIcon-kimi"),
        mark(.cursor, "ProviderIcon-cursor"),
        mark(.muse, "ProviderIcon-muse"),
        mark(.museAgent, "ProviderIcon-museagent"),
        mark(.metaAI, "ProviderIcon-metaai"),
        mark(.devin, "ProviderIcon-devin"),
        mark(.cognition, "ProviderIcon-cognition"),
        mark(.mistralVibe, "ProviderIcon-mistral-vibe"),
        mark(.mistralAI, "ProviderIcon-mistral"),
        mark(.mimo, "ProviderIcon-mimo"),
        mark(.iflytek, "ProviderIcon-iflytek"),
        mark(.tencentHunyuan, "ProviderIcon-tencentHunyuan"),
        mark(.volcengine, "ProviderIcon-volcengine"),
        mark(.baiduQianfan, "ProviderIcon-baiduQianfan"),
        mark(.openCodeGo, "ProviderIcon-opencodego"),
        mark(.vercel, "ProviderIcon-vercel"),
        mark(.kilo, "ProviderIcon-kilo"),
        mark(.kiro, "ProviderIcon-kiro"),
        mark(.ollama, "ProviderIcon-ollama"),
        mark(.openRouter, "ProviderIcon-openrouter"),
        mark(.warp, "ProviderIcon-warp"),
    ]

    // MARK: - Lookups by identifier

    public static func company(_ id: CompanyID) -> ProviderCompany? { companiesByID[id] }
    public static func product(_ id: ProductID) -> ProviderProduct? { productsByID[id] }
    public static func subProvider(_ id: SubProviderID) -> SubProvider? { subProvidersByID[id] }
    public static func harness(_ id: HarnessID) -> UsageHarness? { harnessesByID[id] }
    public static func priceFamily(_ id: PriceFamilyID) -> PriceFamily? { priceFamiliesByID[id] }
    public static func pool(_ id: PoolID) -> SharedPoolDefinition? { poolsByID[id] }
    public static func mark(_ id: BrandMarkID) -> MarkDefinition? { marksByID[id] }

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

    // MARK: - Relations

    public static func products(ofCompany company: CompanyID) -> [ProviderProduct] {
        products.filter { $0.companyID == company }
    }

    public static func subProviders(ofCompany company: CompanyID) -> [SubProvider] {
        subProviders.filter { $0.companyID == company }
    }

    public static func subProviders(ofProduct product: ProductID) -> [SubProvider] {
        subProviders.filter { $0.productID == product }
    }

    public static func harnesses(madeBy company: CompanyID) -> [UsageHarness] {
        harnesses.filter { $0.makerID == company }
    }

    /// Harnesses whose rows the ledger files under `subProvider` — a storage
    /// classification, not a billing claim.
    public static func harnesses(ledgerClassifiedUnder subProvider: SubProviderID) -> [UsageHarness] {
        harnesses.filter { $0.ledgerClassification == subProvider }
    }

    /// The harness a ledger row of `tool` belongs to when nothing more
    /// specific was stamped.
    public static func ledgerDefaultHarness(for tool: ToolType) -> UsageHarness? {
        harnesses.first { $0.isLedgerDefault && $0.ledgerTool == tool }
    }

    /// The tables a no-quota harness's model label can reach.
    public static var labelPricedFamilies: [PriceFamily] {
        priceFamilies.filter(\.isReachableByModelLabel)
    }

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

    private static func core(
        _ id: CompanyID, _ name: String, representative: ToolType,
        mark: BrandMark?, borrowedMarkReason: String? = nil
    ) -> ProviderCompany {
        ProviderCompany(id: id, name: name, tier: .core, representativeTool: representative,
                brandMark: mark, borrowedMarkReason: borrowedMarkReason)
    }

    private static func misc(_ id: CompanyID, _ name: String) -> ProviderCompany {
        ProviderCompany(id: id, name: name, tier: .misc, representativeTool: nil,
                brandMark: nil, borrowedMarkReason: nil)
    }

    private static func whole(
        _ id: SubProviderID, _ company: CompanyID, product: ProductID? = nil, _ name: String,
        _ sources: [(ToolType, String)]
    ) -> SubProvider {
        SubProvider(id: id, companyID: company, productID: product, name: name,
                    quotaSources: sources.map {
                        QuotaSource(tool: $0.0, buckets: .all, toolName: $0.1, grouping: .grouped)
                    },
                    brandMark: nil)
    }

    private static func harness(
        _ id: HarnessID, _ name: String, maker: CompanyID, ledger: SubProviderID?,
        isDefault: Bool = false, brandMark: BrandMark? = nil, brandTool: ToolType? = nil,
        placeholder: String = "terminal"
    ) -> UsageHarness {
        UsageHarness(id: id, displayName: name, makerID: maker, ledgerClassification: ledger,
                     isLedgerDefault: isDefault, brandMark: brandMark,
                     brandTool: brandTool, placeholderSymbol: placeholder)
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

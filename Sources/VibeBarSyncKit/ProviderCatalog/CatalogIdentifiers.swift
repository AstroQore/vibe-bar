import Foundation

// MARK: - Catalogue identifiers
//
// Every entity kind in `ProviderCatalog` has its own identifier type, so a
// company's id cannot be handed to a lookup that expects a SubProvider's, and
// every lookup says which dimension it queries (`ProviderCatalog.company(_:)`,
// `.subProvider(_:)`, `.harness(_:)` …). Two kinds may use the same string —
// `HarnessID.codex` and `BrandMarkID.codex` are both "codex" — because the
// type, and in the JSON contract the field, already says which one is meant.
//
// **Stability rules.** These identifiers are written into
// `docs/contracts/provider-catalog-v1.json`, which other clients consume, so
// once published they are forever:
//
// - **Identifiers that already exist stay exactly as they are.** `ToolType`
//   raw values and bucket ids are storage and sync contracts and are not
//   catalogue identifiers at all — the catalogue refers to them as they are.
//   `HarnessID` reuses the session library's `Harness` raw value verbatim
//   (ledger rows, MCP arguments and migrations store it), and `PriceFamilyID`
//   reuses `PricingProviderFamily`'s raw value verbatim (a user's pricing
//   overrides store it).
// - **New identifiers** — `CompanyID`, `ProductID`, `SubProviderID`,
//   `BrandMarkID`, `PoolID` — are lowercase ASCII words joined by single
//   hyphens (`google-ai`, `chatgpt-agentic`). Each is chosen once, by hand,
//   never computed from a display name.
// - **An id names the thing, not where it sits.** It must not encode a
//   hierarchy that could move: a SubProvider's id is not a path through its
//   company, and it stays the same if the SubProvider moves to another
//   company or product. A company's name may still be part of a product's
//   recognisable name (`github-copilot`, `iflytek-spark`,
//   `vercel-token-pass`), because that is what tells two same-named
//   products apart, not a claim about who owns them.
// - **A mark's id is the id of the entity it stands for.** A company's mark
//   takes the `CompanyID`'s value, a product's or SubProvider's mark the
//   `ProductID`'s or `SubProviderID`'s, a mark only a harness wears the
//   `HarnessID`'s, a pool's mark the `PoolID`'s — never an asset file's
//   name, an adapter's name or a company-product compound. A mark several
//   entities wear has one id: a product's mark worn by its SubProviders
//   (`chatgpt`), a SubProvider's worn by all of its plans (`bailian`,
//   `hunyuan`, `doubao`). Where a company and its only SubProvider would both
//   claim a mark, it belongs to the one the artwork depicts, by the file's
//   provenance comment (or `<title>`) and its current use: `iflytek`,
//   `vercel` and `zhipu` are companies' marks worn by their only
//   SubProvider; `bailian` and `github-copilot` are the SubProviders' own.
// - **A published identifier is never renamed and never reused.** Renaming
//   an entity changes its display name only; moving it to another parent
//   changes the reference (`companyID`, `productID`), not its own id; a
//   retired id stays retired. When a later entity's natural name collides
//   with a published id, the later one disambiguates itself; the published
//   id keeps its meaning.
//
// `ProviderCatalogTests` enforces the spelling, uniqueness and mark rules.

/// The shape every catalogue identifier shares: a string in a typed wrapper.
public protocol CatalogIdentifier: RawRepresentable, Hashable, Comparable, Codable, Sendable,
    CustomStringConvertible where RawValue == String {
    init(rawValue: String)
}

extension CatalogIdentifier {
    public var description: String { rawValue }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Whether `rawValue` follows the rule for new identifiers: lowercase
    /// ASCII letters and digits in words joined by single hyphens.
    public static func isWellFormedSlug(_ rawValue: String) -> Bool {
        guard !rawValue.isEmpty, !rawValue.hasPrefix("-"), !rawValue.hasSuffix("-"),
              !rawValue.contains("--") else { return false }
        return rawValue.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-"
        }
    }
}

/// An L1 company: the subject Vibe Bar shows a provider — or files a
/// harness — under. A display identity, not a statement about legal
/// entities, contracts or who made anything.
public struct CompanyID: CatalogIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// A product brand the code states above more than one SubProvider. Most
/// SubProviders have none.
public struct ProductID: CatalogIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// An L2 SubProvider on the quota axis: the thing whose quota is read.
public struct SubProviderID: CatalogIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// A harness on the usage axis: the session library's `Harness` raw value,
/// verbatim (`claudeCode`, not `claude-code`). Core owns the one bridge
/// between the two types (`Harness.catalogID`).
public struct HarnessID: CatalogIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// A model price table: `PricingProviderFamily`'s raw value, verbatim. It
/// names a table, not who built any model priced from it.
public struct PriceFamilyID: CatalogIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// A brand mark. The identity is this id; the asset file it is drawn from is
/// an attribute (`MarkDefinition.resourceName`), so a file can be renamed
/// without changing the mark.
public struct BrandMarkID: CatalogIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// A shared quota pool's static definition. Which accounts form a pool is
/// never a catalogue fact: the publishing Mac decides it at runtime
/// (`SyncQuotaSharedPool`).
public struct PoolID: CatalogIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

// MARK: - The identifiers the catalogue declares

extension CompanyID {
    public static let openAI = CompanyID(rawValue: "openai")
    public static let anthropic = CompanyID(rawValue: "anthropic")
    public static let googleAI = CompanyID(rawValue: "google-ai")
    public static let spaceXAI = CompanyID(rawValue: "spacexai")
    public static let metaAI = CompanyID(rawValue: "meta-ai")
    public static let cognition = CompanyID(rawValue: "cognition")
    public static let mistralAI = CompanyID(rawValue: "mistral-ai")
    public static let alibaba = CompanyID(rawValue: "alibaba")
    public static let github = CompanyID(rawValue: "github")
    public static let zhipu = CompanyID(rawValue: "zhipu")
    public static let minimax = CompanyID(rawValue: "minimax")
    public static let moonshot = CompanyID(rawValue: "moonshot")
    public static let xiaomi = CompanyID(rawValue: "xiaomi")
    public static let iflytek = CompanyID(rawValue: "iflytek")
    public static let tencent = CompanyID(rawValue: "tencent")
    public static let bytedance = CompanyID(rawValue: "bytedance")
    public static let baidu = CompanyID(rawValue: "baidu")
    public static let openCode = CompanyID(rawValue: "opencode")
    public static let vercel = CompanyID(rawValue: "vercel")
    public static let kilo = CompanyID(rawValue: "kilo")
    public static let kiro = CompanyID(rawValue: "kiro")
    public static let ollama = CompanyID(rawValue: "ollama")
    public static let openRouter = CompanyID(rawValue: "openrouter")
    public static let warp = CompanyID(rawValue: "warp")
    public static let deepSeek = CompanyID(rawValue: "deepseek")
    public static let typeSafe = CompanyID(rawValue: "typesafe")
}

extension ProductID {
    public static let chatGPT = ProductID(rawValue: "chatgpt")
}

extension SubProviderID {
    public static let chatGPTAgentic = SubProviderID(rawValue: "chatgpt-agentic")
    public static let chatGPTChat = SubProviderID(rawValue: "chatgpt-chat")
    public static let claude = SubProviderID(rawValue: "claude")
    public static let bailian = SubProviderID(rawValue: "bailian")
    public static let geminiWeb = SubProviderID(rawValue: "gemini-web")
    public static let antigravity = SubProviderID(rawValue: "antigravity")
    public static let grok = SubProviderID(rawValue: "grok")
    public static let githubCopilot = SubProviderID(rawValue: "github-copilot")
    public static let glm = SubProviderID(rawValue: "glm")
    public static let minimax = SubProviderID(rawValue: "minimax")
    public static let kimi = SubProviderID(rawValue: "kimi")
    public static let cursor = SubProviderID(rawValue: "cursor")
    public static let grokBot = SubProviderID(rawValue: "grok-bot")
    public static let museCode = SubProviderID(rawValue: "muse-code")
    public static let museAgent = SubProviderID(rawValue: "muse-agent")
    public static let devin = SubProviderID(rawValue: "devin")
    public static let mistralVibe = SubProviderID(rawValue: "mistral-vibe")
    public static let mimo = SubProviderID(rawValue: "mimo")
    public static let iflytekSpark = SubProviderID(rawValue: "iflytek-spark")
    public static let hunyuan = SubProviderID(rawValue: "hunyuan")
    public static let doubao = SubProviderID(rawValue: "doubao")
    public static let qianfan = SubProviderID(rawValue: "qianfan")
    public static let openCodeGo = SubProviderID(rawValue: "opencode-go")
    public static let vercelTokenPass = SubProviderID(rawValue: "vercel-token-pass")
    public static let kilo = SubProviderID(rawValue: "kilo")
    public static let kiro = SubProviderID(rawValue: "kiro")
    public static let ollama = SubProviderID(rawValue: "ollama")
    public static let openRouter = SubProviderID(rawValue: "openrouter")
    public static let deepSeek = SubProviderID(rawValue: "deepseek")
    public static let typeSafe = SubProviderID(rawValue: "typesafe")
    public static let warp = SubProviderID(rawValue: "warp")
}

extension HarnessID {
    public static let codex = HarnessID(rawValue: "codex")
    public static let chatgptWork = HarnessID(rawValue: "chatgptWork")
    public static let claudeCode = HarnessID(rawValue: "claudeCode")
    public static let claudeCowork = HarnessID(rawValue: "claudeCowork")
    public static let geminiCLI = HarnessID(rawValue: "geminiCLI")
    public static let antigravity = HarnessID(rawValue: "antigravity")
    public static let grokBuild = HarnessID(rawValue: "grokBuild")
    public static let cursor = HarnessID(rawValue: "cursor")
    public static let grokBot = HarnessID(rawValue: "grokBot")
    public static let museCode = HarnessID(rawValue: "museCode")
    public static let museAgent = HarnessID(rawValue: "museAgent")
    public static let devin = HarnessID(rawValue: "devin")
    public static let mistralVibe = HarnessID(rawValue: "mistralVibe")
    public static let deepSeekHarness = HarnessID(rawValue: "deepSeekHarness")
    public static let openCode = HarnessID(rawValue: "openCode")
    public static let workBuddy = HarnessID(rawValue: "workBuddy")
    public static let codeBuddy = HarnessID(rawValue: "codeBuddy")
}

extension PriceFamilyID {
    public static let codex = PriceFamilyID(rawValue: "codex")
    public static let claude = PriceFamilyID(rawValue: "claude")
    public static let gemini = PriceFamilyID(rawValue: "gemini")
    public static let antigravity = PriceFamilyID(rawValue: "antigravity")
    public static let grok = PriceFamilyID(rawValue: "grok")
    public static let muse = PriceFamilyID(rawValue: "muse")
    public static let mistral = PriceFamilyID(rawValue: "mistral")
    public static let cognition = PriceFamilyID(rawValue: "cognition")
}

extension BrandMarkID {
    // Each id is the id of the entity the mark stands for (the mark rule in
    // the stability rules above); the asset file is an attribute
    // (`ProviderCatalog.marks`) and keeps its own name.

    /// Product ChatGPT's mark (`ProviderIcon-codex`): worn by both of its
    /// SubProviders, ChatGPT Agentic and ChatGPT Chat, and borrowed by OpenAI.
    public static let chatGPT = BrandMarkID(rawValue: "chatgpt")
    /// Harness Codex's mark (`ProviderIcon-codex-session`), worn by no
    /// other entity.
    public static let codex = BrandMarkID(rawValue: "codex")
    /// SubProvider Claude.
    public static let claude = BrandMarkID(rawValue: "claude")
    /// Company Anthropic.
    public static let anthropic = BrandMarkID(rawValue: "anthropic")
    /// SubProvider Bailian (`ProviderIcon-alibaba`), worn by both its plans.
    /// The file states no provenance; the mark has only ever been Bailian's.
    public static let bailian = BrandMarkID(rawValue: "bailian")
    /// SubProvider Gemini Web (`ProviderIcon-gemini`).
    public static let geminiWeb = BrandMarkID(rawValue: "gemini-web")
    /// Company Google AI.
    public static let googleAI = BrandMarkID(rawValue: "google-ai")
    /// SubProvider AntiGravity.
    public static let antigravity = BrandMarkID(rawValue: "antigravity")
    /// SubProvider Grok.
    public static let grok = BrandMarkID(rawValue: "grok")
    /// Company SpaceXSI.
    public static let spaceXAI = BrandMarkID(rawValue: "spacexai")
    /// SubProvider Grok Bot.
    public static let grokBot = BrandMarkID(rawValue: "grok-bot")
    /// Pool X Subscription.
    public static let xSubscription = BrandMarkID(rawValue: "x-subscription")
    /// SubProvider Copilot (`ProviderIcon-copilot`): the artwork is
    /// Copilot's, not GitHub's.
    public static let githubCopilot = BrandMarkID(rawValue: "github-copilot")
    /// Company Zhipu (`ProviderIcon-zai`): the artwork is the Z.ai mark,
    /// the company's own name for itself, worn by its only SubProvider, GLM.
    public static let zhipu = BrandMarkID(rawValue: "zhipu")
    /// MiniMax (`<title>MiniMax</title>`): company and SubProvider share the
    /// id, so either reading gives the same value.
    public static let minimax = BrandMarkID(rawValue: "minimax")
    /// SubProvider Kimi.
    public static let kimi = BrandMarkID(rawValue: "kimi")
    /// SubProvider Cursor.
    public static let cursor = BrandMarkID(rawValue: "cursor")
    /// SubProvider Muse Code (`ProviderIcon-muse`).
    public static let museCode = BrandMarkID(rawValue: "muse-code")
    /// SubProvider Muse (`ProviderIcon-museagent`), whose id is `muse-agent`.
    public static let museAgent = BrandMarkID(rawValue: "muse-agent")
    /// Company Meta AI.
    public static let metaAI = BrandMarkID(rawValue: "meta-ai")
    /// SubProvider Devin.
    public static let devin = BrandMarkID(rawValue: "devin")
    /// Company Cognition.
    public static let cognition = BrandMarkID(rawValue: "cognition")
    /// SubProvider Mistral Vibe.
    public static let mistralVibe = BrandMarkID(rawValue: "mistral-vibe")
    /// Company Mistral AI.
    public static let mistralAI = BrandMarkID(rawValue: "mistral-ai")
    /// SubProvider MiMo.
    public static let mimo = BrandMarkID(rawValue: "mimo")
    /// Company iFlytek (`<title>iFLYTEK</title>`), worn by its only
    /// SubProvider, Spark.
    public static let iflytek = BrandMarkID(rawValue: "iflytek")
    /// SubProvider Hunyuan (`<title>Hunyuan</title>`), worn by both its plans.
    public static let hunyuan = BrandMarkID(rawValue: "hunyuan")
    /// SubProvider Doubao (`ProviderIcon-volcengine`), worn by both its
    /// plans. The artwork is Volcengine's, which is no catalogue entity.
    public static let doubao = BrandMarkID(rawValue: "doubao")
    /// SubProvider Qianfan (`<title>Baidu Qianfan</title>`).
    public static let qianfan = BrandMarkID(rawValue: "qianfan")
    /// SubProvider OpenCode Go, borrowed by the OpenCode harness.
    public static let openCodeGo = BrandMarkID(rawValue: "opencode-go")
    /// Company Vercel (`ProviderIcon-vercel`, Vercel's triangle), worn by
    /// its only SubProvider, Token Pass.
    public static let vercel = BrandMarkID(rawValue: "vercel")
    /// Kilo, Kiro, Ollama, OpenRouter and Warp: company and SubProvider share
    /// the id.
    public static let kilo = BrandMarkID(rawValue: "kilo")
    public static let kiro = BrandMarkID(rawValue: "kiro")
    public static let ollama = BrandMarkID(rawValue: "ollama")
    public static let openRouter = BrandMarkID(rawValue: "openrouter")
    public static let deepSeek = BrandMarkID(rawValue: "deepseek")
    public static let typeSafe = BrandMarkID(rawValue: "typesafe")
    public static let warp = BrandMarkID(rawValue: "warp")
}

extension PoolID {
    public static let xSubscription = PoolID(rawValue: "x-subscription")
}

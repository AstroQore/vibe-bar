import Foundation

/// Three-level vendor / product / tool hierarchy used everywhere the
/// UI needs to identify a provider at a single, consistent level.
///
/// - `vendor` (L1) — the enterprise / brand owner shown by Vibe Bar
///   (OpenAI, Anthropic, Google AI, SpaceXSI, Meta AI, Cognition, Mistral AI).
/// - `product` (L2) — the SubProvider users consume inside that owner
///   (ChatGPT Agentic, Claude, Gemini Web, AntiGravity, Grok, Cursor, Muse Code,
///   Muse, Devin, Mistral Vibe).
/// - `tool` (L3) — the concrete local or web surface Vibe Bar tracks
///   (Codex, Claude Code, Gemini Web, AntiGravity, Grok, Cursor).
///
/// `ToolType` derives its `vendorName` / `productName` / `toolName`
/// from a single entry per case in `ProviderHierarchyCatalog`, so
/// every UI surface — tabs, card titles, mini-window headers,
/// service-status rows — pulls from the same source of truth. The
/// strings themselves live in `ProviderCatalog` (companies and SubProviders,
/// resolved through `ProviderCatalog.quotaIdentity(tool:bucketID:)`).
public struct ProviderHierarchy: Sendable, Equatable, Hashable {
    public let vendor: String
    public let product: String
    public let tool: String

    public init(vendor: String, product: String, tool: String) {
        self.vendor = vendor
        self.product = product
        self.tool = tool
    }
}

/// Canonical lookup table for the dedicated/linked tools and every misc
/// provider Vibe Bar tracks. Each `ToolType` maps to exactly one
/// entry, read from its whole-tool source in `ProviderCatalog` —
/// adding or renaming a provider is a single edit there, not a hunt
/// across five `switch` statements.
public enum ProviderHierarchyCatalog {
    // MARK: - Dedicated and linked tool hierarchy
    //
    //   L1 vendor      : OpenAI         | Anthropic   | Google AI | Google AI   | SpaceXSI | SpaceXSI | Meta AI   | Meta AI | Cognition | Mistral AI
    //   L2 SubProvider : ChatGPT Agentic| Claude      | Gemini Web| AntiGravity | Grok     | Cursor   | Muse Code | Muse    | Devin     | Mistral Vibe
    //   L3 tool        : Codex          | Claude Code | Gemini Web| AntiGravity | Grok     | Cursor   | Muse Code | Muse    | Devin     | Mistral Vibe

    public static let chatgptChat = ProviderCatalog.hierarchy(for: .chatgptChat)
    public static let codex = ProviderCatalog.hierarchy(for: .codex)
    public static let claude = ProviderCatalog.hierarchy(for: .claude)
    public static let gemini = ProviderCatalog.hierarchy(for: .gemini)
    public static let antigravity = ProviderCatalog.hierarchy(for: .antigravity)
    public static let grok = ProviderCatalog.hierarchy(for: .grok)
    public static let cursor = ProviderCatalog.hierarchy(for: .cursor)
    public static let muse = ProviderCatalog.hierarchy(for: .muse)
    public static let museAgent = ProviderCatalog.hierarchy(for: .museAgent)
    public static let devin = ProviderCatalog.hierarchy(for: .devin)
    public static let mistralVibe = ProviderCatalog.hierarchy(for: .mistralVibe)

    // MARK: - Misc providers
    //
    // Misc tools don't slot cleanly into a vendor → product → tool
    // split because most of them are single-product vendors with
    // one tracked surface. Keep the same shape so callers don't have
    // to special-case the misc tab.

    public static let copilot = ProviderCatalog.hierarchy(for: .copilot)
    public static let alibaba = ProviderCatalog.hierarchy(for: .alibaba)
    public static let alibabaTokenPlan = ProviderCatalog.hierarchy(for: .alibabaTokenPlan)
    public static let zai = ProviderCatalog.hierarchy(for: .zai)
    public static let minimax = ProviderCatalog.hierarchy(for: .minimax)
    public static let kimi = ProviderCatalog.hierarchy(for: .kimi)
    public static let mimo = ProviderCatalog.hierarchy(for: .mimo)
    public static let iflytek = ProviderCatalog.hierarchy(for: .iflytek)
    public static let tencentHunyuan = ProviderCatalog.hierarchy(for: .tencentHunyuan)
    public static let tencentTokenPlan = ProviderCatalog.hierarchy(for: .tencentTokenPlan)
    public static let volcengine = ProviderCatalog.hierarchy(for: .volcengine)
    public static let volcengineAgentPlan = ProviderCatalog.hierarchy(for: .volcengineAgentPlan)
    public static let baiduQianfan = ProviderCatalog.hierarchy(for: .baiduQianfan)
    public static let vercelTokenPass = ProviderCatalog.hierarchy(for: .vercelTokenPass)
    public static let openCodeGo = ProviderCatalog.hierarchy(for: .openCodeGo)
    public static let kilo = ProviderCatalog.hierarchy(for: .kilo)
    public static let kiro = ProviderCatalog.hierarchy(for: .kiro)
    public static let ollama = ProviderCatalog.hierarchy(for: .ollama)
    public static let openRouter = ProviderCatalog.hierarchy(for: .openRouter)
    public static let deepSeek = ProviderCatalog.hierarchy(for: .deepSeek)
    public static let typeSafe = ProviderCatalog.hierarchy(for: .typeSafe)
    public static let warp = ProviderCatalog.hierarchy(for: .warp)
    /// `ToolType.noQuotaHarness` is not a provider and never titles a quota
    /// or company surface; usage rows show their harness's name instead.
    public static let noQuotaHarness   = ProviderHierarchy(vendor: "Other harnesses", product: "Other harnesses", tool: "Other harnesses")
}

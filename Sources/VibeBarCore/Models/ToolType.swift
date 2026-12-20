import Foundation

/// Adding a new case requires updating these switch sites (the compiler
/// finds the exhaustive ones; the rest fall through a `default:` silently):
/// - ToolType.swift (computed vars below), ProviderHierarchy.swift
/// - Harness+Quota.swift: `defaultHarness(for:)`
/// - MenuBarSettings.swift: MenuBarFieldCatalog slices + `allFields`
/// - MenuBarQuotaGrouping.swift: `namingGroupKey`
/// - QuotaService.swift: makeDefault adapter map
/// - MockDataProvider.swift: sampleQuota / extras
/// - ServiceStatusClient.swift: fetch (or short-circuit on `!supportsStatusPage`)
/// - AccountStore.swift: autoDetect helper
/// - MiscCookieSpecCatalog.swift, MiscProviderConsoleLinks.swift
/// - CostUsageScanner.swift / CostUsagePricing.swift / UsageEventLedger.swift
/// - PopoverRoot.swift: `OverviewPage`, emptyMessage, overview cost/quota cards
/// - PageModuleCatalog.swift: family helpers and overview cost providers
/// - SettingsView.swift / SettingsSidebarView.swift: company section
/// - MiniQuotaWindowView.swift: providerTitle / primary group key
/// - Theme.swift: providerAccent (+ docs/contracts/design-tokens-v1.json)
/// - ProviderBrandIcon.swift: SF symbol + brand SVG mapping, `BrandMark`
///
/// Adding a *partial-primary* case (dedicated card outside the two
/// historical primary menu-bar items) also requires:
/// - PrimaryProviderSourcePlanner.swift: a per-provider UsageMode + planner
/// - AccountStore.swift: autoDetect<Provider> helper
/// - AppSettings.swift: dedicated settings struct + lossy migration from
///   `miscProviderInstances`
///
/// Tools split into three tiers:
/// - **Primary** (`.codex`, `.claude`) — full quota + cost + service-status
///   integration, dedicated popover pages, mini-window slots.
/// - **Partial-Primary** (`.gemini`, `.antigravity`, `.grok`, `.cursor`,
///   `.muse`, `.museAgent`, `.devin`, `.mistralVibe`) — dedicated product
///   surfaces. Gemini+AntiGravity share Google AI; Grok CLI + Cursor share
///   SpaceXAI; Muse Code + Muse share Meta AI; Devin is Cognition's, Mistral
///   Vibe is Mistral AI's. These can still opt into token-cost
///   scanning and status polling as provider data becomes known.
/// - **Misc** (`.alibaba`, `.alibabaTokenPlan`, `.copilot`, `.zai`,
///   `.minimax`, `.kimi`, `.mimo`, `.iflytek`,
///   `.tencentHunyuan`, `.tencentTokenPlan`, `.volcengine`,
///   `.volcengineAgentPlan`, `.baiduQianfan`,
///   `.openCodeGo`, `.kilo`, `.kiro`, `.ollama`, `.openRouter`, `.warp`) —
///   usage-only cards on the Misc tab.
///
/// `supportsTokenCost` and `supportsStatusPage` short-circuit the cost
/// scanner and the status-page poller; `supportsDedicatedCard` is the
/// predicate the dedicated-card UI uses; `isMiscPageProvider` is the
/// filter the Misc tab and `defaultMiscProviderInstances` use. Note
/// `isMisc` still reports true for linked partial-primary tools so legacy
/// `tool.isMisc` callers keep their original semantics — new misc-only
/// code paths should switch to `isMiscPageProvider`.
public enum ToolType: String, Codable, CaseIterable, Hashable, Sendable {
    case codex
    case chatgptChat
    case claude
    // Misc — usage-only, no cost / status integration.
    case alibaba
    case alibabaTokenPlan
    case gemini
    case antigravity
    case grok
    case copilot
    case zai
    case minimax
    case kimi
    case cursor
    /// Meta AI's Muse Code CLI (`muse`).
    case muse
    /// Meta AI's Muse personal agent (muse.ai and the Muse Mac app). The
    /// raw value is a storage key and must not change.
    case museAgent
    /// Cognition's Devin — the `devin` CLI and the Devin desktop app.
    case devin
    /// Mistral AI's Mistral Vibe CLI (`vibe`).
    case mistralVibe
    case mimo
    case iflytek
    case tencentHunyuan
    case tencentTokenPlan
    case volcengine
    case volcengineAgentPlan
    case baiduQianfan
    case openCodeGo
    case vercelTokenPass
    case kilo
    case kiro
    case ollama
    case openRouter
    case warp
    /// Usage of the local harnesses that draw on no quota Vibe Bar tracks —
    /// DeepSeek Harness, OpenCode, WorkBuddy and CodeBuddy Code
    /// (`Harness.quotaTool == nil`). Not a provider: it exists so the usage
    /// ledger, which is keyed by `ToolType`, has an identity for their rows,
    /// and every row still names its harness. It never appears in a quota,
    /// company or provider list (`isQuotaProvider` is false); usage surfaces
    /// show its rows under their harness names. The raw value is a storage
    /// key and must not change.
    case noQuotaHarness

    // MARK: - Tier helpers

    public var isPrimary: Bool {
        switch self {
        case .codex, .claude: return true
        case .chatgptChat, .alibaba, .alibabaTokenPlan, .gemini, .antigravity, .grok, .copilot, .zai, .minimax, .kimi, .cursor, .muse, .museAgent, .devin, .mistralVibe, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan, .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass, .kilo, .kiro, .ollama, .openRouter, .warp, .noQuotaHarness:
            return false
        }
    }

    public var isMisc: Bool { !isPrimary }

    /// True for providers that get a dedicated popover card, a SettingsView
    /// panel, and multi-source credential fallback. Primary providers are a
    /// proper subset of this set; partial-primary providers (Gemini,
    /// Antigravity, Grok, Cursor, Muse Code, Devin, Mistral Vibe) live here
    /// without dedicated menu-bar item kinds.
    public var supportsDedicatedCard: Bool {
        switch self {
        case .codex, .chatgptChat, .claude, .gemini, .antigravity, .grok, .cursor, .muse, .museAgent, .devin, .mistralVibe: return true
        case .alibaba, .alibabaTokenPlan, .copilot, .zai, .minimax, .kimi, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan, .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass, .kilo, .kiro, .ollama, .openRouter, .warp, .noQuotaHarness:
            return false
        }
    }

    /// True for dedicated-card providers that do not have their own
    /// `MenuBarItemKind`.
    public var isPartialPrimary: Bool {
        supportsDedicatedCard && !isPrimary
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

    public static var primaryProviders: [ToolType] {
        allCases.filter { $0.isPrimary }
    }

    public static var miscProviders: [ToolType] {
        allCases.filter { $0.isMisc }
    }

    /// Stored, not computed: SwiftUI `body` reads these on every render, and
    /// a `var` re-ran `allCases.filter` each time. The membership predicates
    /// are compile-time switches over a fixed enum, so the answer cannot
    /// change at runtime.
    public static let dedicatedCardProviders: [ToolType] =
        [.chatgptChat] + allCases.filter { $0.supportsDedicatedCard && $0 != .chatgptChat }

    public static let partialPrimaryProviders: [ToolType] =
        allCases.filter { $0.isPartialPrimary }

    /// Providers with a per-token cost card. `.noQuotaHarness` is scanned
    /// (`supportsTokenCost`) but is not a provider, so it has no card.
    public static let costAwareProviders: [ToolType] =
        allCases.filter { $0.supportsTokenCost && $0.isQuotaProvider }

    /// Provider keys exposed by the Workbench usage ledger. Cursor dashboard
    /// events are a source inside the SpaceXAI provider total, matching the
    /// combined cost card instead of creating a second, contradictory provider
    /// total — which is exactly the set that can be priced per token, so this
    /// is `costAwareProviders`. It stays a separate name because the two
    /// answer different questions and could diverge again.
    /// Unlike `costAwareProviders` it includes `.noQuotaHarness`: the usage
    /// surfaces list harnesses, and those harnesses' rows live there.
    public static let usageStatsProviders: [ToolType] = costAwareProviders + [.noQuotaHarness]

    public static var statusPageProviders: [ToolType] {
        allCases.filter { $0.supportsStatusPage }
    }

    public static var combinedStatusPageProviders: [ToolType] {
        coreProviderRepresentatives
    }

    /// One representative tool for each L1 provider shown in Overview and
    /// Settings. Google AI is represented by Gemini; AntiGravity maps back to
    /// the same provider so one visibility switch controls the combined card.
    /// Muse Code represents Meta AI (Muse, the personal agent, maps back to
    /// it); Cognition and Mistral AI each have one SubProvider, which
    /// represents its company.
    public static var coreProviderRepresentatives: [ToolType] {
        [.codex, .claude, .gemini, .grok, .muse, .devin, .mistralVibe]
    }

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
             .kilo, .kiro, .ollama, .openRouter, .warp, .noQuotaHarness:
            return nil
        }
    }

    /// The quota product shown on the native Overview and provider page.
    public static let chatGPTQuotaTitle = "ChatGPT"

    public var isChatGPTQuotaSource: Bool { self == .codex || self == .chatgptChat }

    /// The adapters remain separate even where their quotas share one card.
    public static func chatGPTQuotaSources(includeChat: Bool) -> [Self] {
        includeChat ? [.codex, .chatgptChat] : [.codex]
    }

    /// Quota sources represented by one L1 company filter / aggregate row.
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

    public static let miscPageProviders: [ToolType] =
        allCases.filter { $0.isMiscPageProvider }

    /// The two Google AI providers that render side-by-side in the
    /// Overview popover's "Google AI" page.
    public static var googleAIPair: [ToolType] {
        [.gemini, .antigravity]
    }

    /// Grok plus Cursor, presented as one SpaceXAI provider family.
    public static var grokFamily: [ToolType] {
        [.grok, .cursor]
    }

    /// True for providers we can build a per-token cost panel for.
    /// - `.gemini` reads Gemini CLI's OpenTelemetry log
    ///   (`~/.gemini/telemetry.log` / per-project OTLP collector log)
    ///   *and* the persistent chat-history JSONL files under
    ///   `~/.gemini/tmp/*/chats/session-*.jsonl` (each `type:gemini`
    ///   message carries `tokens.{input,output,cached,thoughts}`).
    /// - `.antigravity` reads per-conversation files under
    ///   `~/.gemini/antigravity{,-cli,-ide}/conversations/`. A `.db` SQLite
    ///   store is decoded offline: its `gen_metadata.data` protobuf blob
    ///   exposes per-request fresh input / output / cache-read counts and
    ///   model id. A `.pb` file is an opaque container, so a cascade without
    ///   usable `.db` turns falls back to the running language server's
    ///   `GetCascadeTrajectoryGeneratorMetadata` RPC, and the result is
    ///   cached so it survives Antigravity being closed.
    /// - `.grok` reads `~/.grok/sessions/**/updates.jsonl`: each
    ///   `turn_completed` carries the turn's usage per model (input with
    ///   its cache reads and writes, output with its reasoning) and Grok's
    ///   own cost in `costUsdTicks`, which is used as the USD figure.
    /// - `.cursor` reads account usage events from Cursor's dashboard API.
    ///   Local Cursor transcripts do not expose stable token/cost counters;
    ///   each dashboard event carries token counts and `totalCents`.
    /// - `.muse` reads Muse Code's session logs under
    ///   `~/.local/share/muse/sessions/**/session.jsonl`; every
    ///   `model_completed` run event carries input / cached / output /
    ///   reasoning token counts and the model id. The subscription has no
    ///   per-token bill; events are priced at the Meta Model API's rates for
    ///   the same model, as an API-equivalent cost.
    /// - `.devin` reads per-response token metrics from the one SQLite
    ///   database the Devin CLI and desktop app share, priced by model through
    ///   the same pricing pipeline (Cognition's SWE models, or another
    ///   family's model when Devin ran one).
    /// - `.mistralVibe` reads each Mistral Vibe session's running token
    ///   totals from its `meta.json`, priced at Mistral's API rates.
    /// - `.museAgent` is quota-only: Muse's local cache carries neither a
    ///   model nor a token count, so its sessions are listed but never priced.
    public var supportsTokenCost: Bool {
        switch self {
        case .codex, .claude, .gemini, .antigravity, .grok, .cursor, .muse, .devin, .mistralVibe, .noQuotaHarness: return true
        case .chatgptChat, .museAgent, .alibaba, .alibabaTokenPlan, .copilot, .zai, .minimax, .kimi, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan, .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass, .kilo, .kiro, .ollama, .openRouter, .warp, .noQuotaHarness:
            return false
        }
    }

    /// True for providers we can poll a status feed for. `.gemini` and
    /// `.antigravity` share the Google Apps Status dashboard feed
    /// (`https://www.google.com/appsstatus/dashboard/incidents.json`,
    /// filtered to product id `npdyhgECDJ6tB66MxXyo` = "Gemini").
    /// Grok reads the SpaceXAI service-status HTML at `https://status.x.ai/`;
    /// Cursor reads its Statuspage v2 JSON feed.
    /// Codex / Claude use their own Atlassian / incident.io feeds.
    /// Muse Code reads Meta's Model API status JSON at
    /// `https://api.meta.ai/v1/status`, the API the CLI itself calls.
    /// Devin reads the Statuspage feeds at `www.devinstatus.com`; Mistral
    /// Vibe reads `status.mistral.ai`, a Rootly page whose JSON carries the
    /// page state and whose HTML carries the services and their bars.
    /// Muse (`.museAgent`) has no public status feed — Meta's Model API
    /// status covers the developer API, not the personal agent.
    public var supportsStatusPage: Bool {
        switch self {
        case .codex, .claude, .gemini, .antigravity, .grok, .cursor, .muse, .devin, .mistralVibe: return true
        case .chatgptChat, .museAgent, .alibaba, .alibabaTokenPlan, .copilot, .zai, .minimax, .kimi, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan, .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass, .kilo, .kiro, .ollama, .openRouter, .warp, .noQuotaHarness:
            return false
        }
    }

    // MARK: - Display
    //
    // Every UI surface that needs to identify a provider picks one of
    // three explicit levels from `hierarchy` and stays at that level:
    //
    //   L1 vendor      → enterprise / brand owner
    //   L2 SubProvider → service group inside that owner
    //   L3 tool        → the specific surface Vibe Bar tracks (Codex,
    //                Claude Code, Gemini Web, AntiGravity, Grok CLI)
    //
    // The catalog in `ProviderHierarchyCatalog` is the single source of
    // truth — renaming a provider is one edit there, not a hunt across
    // five `switch` statements. The legacy `displayName` / `menuTitle`
    // / `statusProviderName` accessors all derive from the same entry.
    // Misc-provider tools (Alibaba / Tencent / Volcengine / etc.) get
    // best-effort hierarchy entries too so callers don't have to
    // special-case them, but the consistency contract only applies to
    // the dedicated/linked tools (`[.codex, .claude] +
    // ToolType.partialPrimaryProviders`).

    /// The single hierarchy entry every L1/L2/L3 accessor reads from.
    public var hierarchy: ProviderHierarchy {
        switch self {
        case .codex:            return ProviderHierarchyCatalog.codex
        case .chatgptChat:       return ProviderHierarchyCatalog.chatgptChat
        case .claude:           return ProviderHierarchyCatalog.claude
        case .gemini:           return ProviderHierarchyCatalog.gemini
        case .antigravity:      return ProviderHierarchyCatalog.antigravity
        case .grok:             return ProviderHierarchyCatalog.grok
        case .copilot:          return ProviderHierarchyCatalog.copilot
        case .alibaba:          return ProviderHierarchyCatalog.alibaba
        case .alibabaTokenPlan: return ProviderHierarchyCatalog.alibabaTokenPlan
        case .zai:              return ProviderHierarchyCatalog.zai
        case .minimax:          return ProviderHierarchyCatalog.minimax
        case .kimi:             return ProviderHierarchyCatalog.kimi
        case .cursor:           return ProviderHierarchyCatalog.cursor
        case .muse:             return ProviderHierarchyCatalog.muse
        case .museAgent:        return ProviderHierarchyCatalog.museAgent
        case .devin:            return ProviderHierarchyCatalog.devin
        case .mistralVibe:      return ProviderHierarchyCatalog.mistralVibe
        case .mimo:             return ProviderHierarchyCatalog.mimo
        case .iflytek:          return ProviderHierarchyCatalog.iflytek
        case .tencentHunyuan:   return ProviderHierarchyCatalog.tencentHunyuan
        case .tencentTokenPlan: return ProviderHierarchyCatalog.tencentTokenPlan
        case .volcengine:       return ProviderHierarchyCatalog.volcengine
        case .volcengineAgentPlan: return ProviderHierarchyCatalog.volcengineAgentPlan
        case .baiduQianfan:     return ProviderHierarchyCatalog.baiduQianfan
        case .openCodeGo:       return ProviderHierarchyCatalog.openCodeGo
        case .vercelTokenPass:  return ProviderHierarchyCatalog.vercelTokenPass
        case .kilo:             return ProviderHierarchyCatalog.kilo
        case .kiro:             return ProviderHierarchyCatalog.kiro
        case .ollama:           return ProviderHierarchyCatalog.ollama
        case .openRouter:       return ProviderHierarchyCatalog.openRouter
        case .warp:             return ProviderHierarchyCatalog.warp
        case .noQuotaHarness:   return ProviderHierarchyCatalog.noQuotaHarness
        }
    }

    /// Level 1 — the vendor that issues the plan / bills the account.
    public var vendorName: String { hierarchy.vendor }

    /// Level 2 — the SubProvider inside an enterprise / brand owner.
    public var productName: String { hierarchy.product }

    /// Level 3 — the specific surface Vibe Bar tracks usage for.
    public var toolName: String { hierarchy.tool }

    /// L2 SubProvider name used inside an L1 enterprise/brand card. Quota and
    /// model group names sit one level below this. Grok Bot shares Cursor's
    /// adapter but is intentionally promoted to its own SubProvider.
    public func quotaSubProviderName(bucketID: String? = nil) -> String {
        if self == .cursor, bucketID == "grok_bot_weekly" { return "Grok Bot" }
        return productName
    }

    /// Long-form name used by Spotlight-y surfaces (system menu items,
    /// account-list aliases). Primary tools use the L3 tool name from
    /// `hierarchy` directly; misc tools keep their curated long form
    /// because the hierarchy can't capture distinctions like
    /// "Alibaba Bailian Coding Plan" vs "Alibaba Bailian Token Plan".
    public var displayName: String {
        switch self {
        case .codex, .chatgptChat, .claude, .gemini, .antigravity, .grok, .cursor, .muse, .museAgent, .devin, .mistralVibe, .noQuotaHarness:
            return hierarchy.tool
        case .alibaba:          return "Alibaba Bailian Coding Plan"
        case .alibabaTokenPlan: return "Alibaba Bailian Token Plan"
        case .copilot:          return "GitHub - Copilot"
        case .zai:              return "Zhipu GLM Coding Plan"
        case .minimax:          return "MiniMax Token Plan"
        case .kimi:             return "Kimi Coding Plan"
        case .mimo:             return "Xiaomi MiMo Token Plan"
        case .iflytek:          return "iFlytek Spark Coding Plan"
        case .tencentHunyuan:   return "Tencent Hunyuan Coding Plan"
        case .tencentTokenPlan: return "Tencent Hunyuan Token Plan"
        case .volcengine:       return "Volcengine Coding Plan"
        case .volcengineAgentPlan: return "Volcengine Agent Plan"
        case .baiduQianfan:     return "Baidu Qianfan Coding Plan"
        case .openCodeGo:       return "OpenCode Go"
        case .vercelTokenPass:  return "Vercel Token Pass"
        case .kilo:             return "Kilo"
        case .kiro:             return "Kiro"
        case .ollama:           return "Ollama"
        case .openRouter:       return "OpenRouter"
        case .warp:             return "Warp"
        }
    }

    /// Card subtitle rendered under the L2 product title. For the
    /// dedicated/linked tools this is the L3 tool name from `hierarchy`
    /// so the Overview popover reads "Gemini · Gemini Web" / "Gemini ·
    /// AntiGravity" instead of the old ad-hoc "Usage" / "Local LSP"
    /// labels. Misc tools keep their plan-flavour descriptor since
    /// they distinguish multiple plans inside one product (Coding
    /// Plan vs Token Plan).
    public var subtitle: String {
        switch self {
        case .codex, .chatgptChat, .claude, .gemini, .antigravity, .grok, .cursor, .muse, .museAgent, .devin, .mistralVibe, .noQuotaHarness:
            return hierarchy.tool
        case .alibaba:          return "Coding Plan"
        case .alibabaTokenPlan: return "Token Plan"
        case .copilot:          return "GitHub Copilot"
        case .zai:              return "Coding Plan"
        case .minimax:          return "Token Plan"
        case .kimi:             return "Coding Plan"
        case .mimo:             return "Token Plan"
        case .iflytek:          return "Coding Plan"
        case .tencentHunyuan:   return "Coding Plan"
        case .tencentTokenPlan: return "Token Plan"
        case .volcengine:       return "Coding Plan"
        case .volcengineAgentPlan: return "Agent Plan"
        case .baiduQianfan:     return "Coding Plan"
        case .openCodeGo:       return "Workspace"
        case .vercelTokenPass:  return "AI Gateway"
        case .kilo:             return "Credits"
        case .kiro:             return "CLI Usage"
        case .ollama:           return "Cloud"
        case .openRouter:       return "Credits"
        case .warp:             return "Warp AI Credits"
        }
    }

    /// L2 SubProvider — the service group inside an enterprise/brand. Used by
    /// menu-bar tile titles, popover sub-page headers, and anywhere
    /// the surface should pick one consistent level across all tools.
    /// Primary tools take their L2 SubProvider directly from `hierarchy`;
    /// misc tools keep curated forms that prefix the vendor for
    /// disambiguation (e.g. "Tencent Hunyuan" rather than bare
    /// "Hunyuan", which would clash with other Tencent surfaces).
    public var menuTitle: String {
        switch self {
        case .codex, .chatgptChat, .claude, .gemini, .antigravity, .grok, .cursor, .muse, .museAgent, .devin, .mistralVibe, .noQuotaHarness:
            return hierarchy.product
        case .alibaba, .alibabaTokenPlan: return "Bailian"
        case .copilot:          return "Copilot"
        case .zai:              return "Zhipu GLM"
        case .minimax:          return "MiniMax"
        case .kimi:             return "Kimi"
        case .mimo:             return "Xiaomi MiMo"
        case .iflytek:          return "iFlytek Spark"
        case .tencentHunyuan, .tencentTokenPlan: return "Tencent Hunyuan"
        case .volcengine, .volcengineAgentPlan: return "Volcengine"
        case .baiduQianfan:     return "Baidu Qianfan"
        case .openCodeGo:       return "OpenCode Go"
        case .vercelTokenPass:  return "Vercel Token Pass"
        case .kilo:             return "Kilo"
        case .kiro:             return "Kiro"
        case .ollama:           return "Ollama"
        case .openRouter:       return "OpenRouter"
        case .warp:             return "Warp"
        }
    }

    /// L1 vendor name — used by ServiceStatusCard and any surface
    /// that should pick one consistent level across all tools. The
    /// dedicated tools roll up to their vendors. `.antigravity` shares
    /// Google's status feed with `.gemini`; Cursor is grouped under SpaceXAI
    /// for quota/cost and contributes a nested Cursor Status group.
    public var statusProviderName: String {
        switch self {
        case .codex, .chatgptChat, .claude, .gemini, .antigravity, .grok, .cursor, .muse, .museAgent, .devin, .mistralVibe, .noQuotaHarness:
            return hierarchy.vendor
        case .alibaba, .alibabaTokenPlan: return "Alibaba"
        case .copilot:          return "GitHub"
        case .zai:              return "Z.ai"
        case .minimax:          return "MiniMax"
        case .kimi:             return "Moonshot"
        case .mimo:             return "Xiaomi"
        case .iflytek:          return "iFlytek"
        case .tencentHunyuan, .tencentTokenPlan: return "Tencent Cloud"
        case .volcengine, .volcengineAgentPlan: return "Volcengine"
        case .baiduQianfan:     return "Baidu Qianfan"
        case .openCodeGo:       return "OpenCode"
        case .vercelTokenPass:  return "Vercel"
        case .kilo:             return "Kilo"
        case .kiro:             return "Kiro"
        case .ollama:           return "Ollama"
        case .openRouter:       return "OpenRouter"
        case .warp:             return "Warp"
        }
    }

    /// Click-through URL for the provider's status / dashboard page.
    /// The Statuspage-style API endpoints (`statusSummaryAPI` etc.) are
    /// meaningful only for providers backed by those APIs; xAI/Grok is
    /// scraped from HTML at this URL instead.
    public var statusPageURL: URL {
        switch self {
        case .codex, .chatgptChat: return URL(string: "https://status.openai.com/")!
        case .claude:      return URL(string: "https://status.claude.com/")!
        case .alibaba:     return URL(string: "https://bailian.console.aliyun.com/")!
        case .alibabaTokenPlan: return URL(string: "https://bailian.console.aliyun.com/cn-beijing?tab=plan#/efm/subscription/token-plan")!
        case .gemini:      return URL(string: "https://status.cloud.google.com/")!
        case .antigravity: return URL(string: "https://antigravity.google/")!
        case .grok:        return URL(string: "https://status.x.ai/")!
        case .copilot:     return URL(string: "https://www.githubstatus.com/")!
        case .zai:         return URL(string: "https://www.z.ai/")!
        case .minimax:     return URL(string: "https://platform.minimax.io/")!
        case .kimi:        return URL(string: "https://www.kimi.com/")!
        case .cursor:      return URL(string: "https://status.cursor.com/")!
        // No status feed; the click-through lands on the developer console.
        case .muse:        return URL(string: "https://dev.meta.ai/status")!
        // No public status feed either; the click-through is the product.
        case .museAgent:   return URL(string: "https://muse.ai/")!
        // status.devin.ai redirects here; the Statuspage feeds live on this host.
        case .devin:       return URL(string: "https://www.devinstatus.com/")!
        case .mistralVibe: return URL(string: "https://status.mistral.ai/")!
        case .mimo:        return URL(string: "https://mimo.mi.com/platform/console/plan-manage")!
        case .iflytek:     return URL(string: "https://maas.xfyun.cn/")!
        case .tencentHunyuan:   return URL(string: "https://console.cloud.tencent.com/tokenhub/codingplan")!
        case .tencentTokenPlan: return URL(string: "https://console.cloud.tencent.com/tokenhub/tokenplan")!
        case .volcengine:  return URL(string: "https://console.volcengine.com/ark")!
        case .volcengineAgentPlan: return URL(string: "https://console.volcengine.com/ark/region:ark+cn-beijing/openManagement?advancedActiveKey=agentPlan")!
        case .baiduQianfan: return URL(string: "https://console.bce.baidu.com/qianfan/resource/subscribe")!
        case .openCodeGo:  return URL(string: "https://opencode.ai/console")!
        case .vercelTokenPass: return URL(string: "https://vercel.com/~/ai-gateway/api-keys")!
        case .kilo:        return URL(string: "https://app.kilo.ai/")!
        case .kiro:        return URL(string: "https://kiro.dev/")!
        case .ollama:      return URL(string: "https://ollama.com/")!
        case .openRouter:  return URL(string: "https://openrouter.ai/")!
        case .warp:        return URL(string: "https://app.warp.dev/")!
        // Not a provider; nothing links here, the value only fills the switch.
        case .noQuotaHarness: return URL(string: "https://vibebar.invalid/")!
        }
    }

    public var statusSummaryAPI: URL {
        URL(string: statusPageURL.absoluteString + "api/v2/summary.json")!
    }

    public var statusIncidentsAPI: URL {
        URL(string: statusPageURL.absoluteString + "api/v2/incidents.json")!
    }

    public var statusComponentsAPI: URL {
        URL(string: statusPageURL.absoluteString + "api/v2/components.json")!
    }
}

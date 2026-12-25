import Foundation

/// Adding a new case requires updating these switch sites (the compiler
/// finds the exhaustive ones; the rest fall through a `default:` silently):
/// - ProviderCatalog/ProviderCatalog.swift (its SubProvider and company), then
///   regenerate the catalogue contract (`ProviderCatalogContractTests`)
/// - ProviderCatalog/ProviderMarks.swift: `markID` (and a `MarkDefinition` in
///   ProviderCatalog.swift for a new asset, its id the id of the entity it
///   stands for — `CatalogIdentifiers.swift`), draw scale, fallback
/// - Regenerate the catalogue contract whenever a file under
///   Resources/ProviderIcons changes (the contract carries every digest)
/// - `VibeBarCore`'s Models/ToolType.swift (the computed vars), ProviderHierarchy.swift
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
/// - ProviderBrandIcon.swift: inline SVG, if the brand ships no file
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
///   usage or balance cards on the Misc tab.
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
    case deepSeek
    case typeSafe
    /// Usage of the local harnesses that draw on no quota Vibe Bar tracks —
    /// DeepSeek Harness, OpenCode, WorkBuddy and CodeBuddy Code
    /// (`Harness.quotaTool == nil`). Not a provider: it exists so the usage
    /// ledger, which is keyed by `ToolType`, has an identity for their rows,
    /// and every row still names its harness. It never appears in a quota,
    /// company or provider list (`isQuotaProvider` is false); usage surfaces
    /// show its rows under their harness names. The raw value is a storage
    /// key and must not change.
    case noQuotaHarness
}

extension ToolType {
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
    ///
    /// Also a sync wire rule: a `usage_cost_day` record for any other tool
    /// is refused.
    public var supportsTokenCost: Bool {
        switch self {
        case .codex, .claude, .gemini, .antigravity, .grok, .cursor, .muse, .devin, .mistralVibe, .noQuotaHarness: return true
        case .chatgptChat, .museAgent, .alibaba, .alibabaTokenPlan, .copilot, .zai, .minimax, .kimi, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan, .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass, .kilo, .kiro, .ollama, .openRouter, .deepSeek, .typeSafe, .warp, .noQuotaHarness:
            return false
        }
    }
}

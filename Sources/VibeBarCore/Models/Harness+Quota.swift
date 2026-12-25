import Foundation

/// The billing half of the harness story.
///
/// `Harness` and `HarnessCatalog` themselves come from `AgentSessionKit`,
/// which knows only the **usage axis** — which CLI or app produced the
/// sessions on disk. Vibe Bar additionally models a **quota axis** (L1
/// company → L2 SubProvider → L3 quota / model group, rooted in
/// `ProviderHierarchyCatalog` and `ToolType`), and the mapping between the
/// two is this file. A surface picks one axis and stays on it; `AGENTS.md`
/// § 7.1 carries the coverage matrix.
///
/// Keeping the mapping here rather than in the package is deliberate: a
/// library that reads session stores has no business knowing what anything
/// costs, and `ToolType` is Vibe Bar's own vocabulary.
extension Harness {
    /// The `ToolType` whose quota this harness consumes. Usage rows are
    /// stored under this tool (`ledgerTool`), so the harness dimension refines
    /// the existing per-tool ledger rather than replacing it.
    ///
    /// `nil` for a harness that draws on **no tracked quota**. DeepSeek
    /// Harness, OpenCode, WorkBuddy and CodeBuddy Code run whatever model or
    /// plan the user points them at, so claiming one SubProvider's quota for
    /// them would be a guess. They have a company (`companyName`) but no
    /// place on the quota axis; their usage is still scanned and stored
    /// under `ToolType.noQuotaHarness`.
    public var quotaTool: ToolType? {
        switch self {
        case .codex, .chatgptWork:      .codex
        case .claudeCode, .claudeCowork: .claude
        case .geminiCLI:                .gemini
        case .antigravity:              .antigravity
        case .grokBuild:                .grok
        case .cursor:                   .cursor
        // Grok Bot has no tool of its own: its quota arrives as Cursor's
        // `grok_bot_weekly` bucket, which is also where the L1 company comes
        // from. It does have its own brand mark, which is what the Sessions
        // badge draws — see `HarnessBrandIconView` in the app target.
        case .grokBot:                  .cursor
        case .museCode:                 .muse
        // Muse, the personal agent: sessions only — its cache carries no
        // model and no tokens, so nothing it leaves reaches the ledger.
        case .museAgent:                .museAgent
        case .devin:                    .devin
        case .mistralVibe:              .mistralVibe
        case .deepSeekHarness, .openCode, .workBuddy, .codeBuddy:
            nil
        }
    }

    /// Whether Vibe Bar tracks a quota for this harness at all. A harness
    /// without one appears on the Sessions page and on every usage surface
    /// (`usage.*`, the Usage page), under its harness name, and never on a
    /// quota or company surface.
    public var hasQuota: Bool { quotaTool != nil }

    /// The ledger's `tool` for this harness's rows: its quota tool, or
    /// `ToolType.noQuotaHarness` for a harness that draws on no tracked
    /// quota. A usage filter naming harnesses narrows the ledger with this.
    public var ledgerTool: ToolType { quotaTool ?? .noQuotaHarness }

    /// L1 company representative — the same one the quota chips filter by, so
    /// a harness row and a company chip always agree on the brand.
    /// `nil` for a harness without a quota, whose company has no `ToolType`.
    public var company: ToolType? {
        quotaTool.map { $0.coreProviderRepresentative ?? $0 }
    }

    /// L1 company name, e.g. "OpenAI" / "Google AI". A harness without a quota
    /// still names the company it is filed under, spelled the way `ProviderHierarchyCatalog`
    /// spells the same company where it has a quota entry (Tencent, OpenCode).
    public var companyName: String {
        if let company { return company.vendorName }
        switch self {
        case .deepSeekHarness:       return "DeepSeek"
        case .openCode:              return ProviderHierarchyCatalog.openCodeGo.vendor
        case .workBuddy, .codeBuddy: return ProviderHierarchyCatalog.tencentHunyuan.vendor
        default:                     return displayName
        }
    }

    /// The harness a tool's events belong to when nothing more specific was
    /// stamped — used to backfill ledger rows written before the harness
    /// dimension existed, and as a defensive fallback at ingest.
    ///
    /// Codex maps to `.codex` rather than `.chatgptWork` because ordinary Codex
    /// — CLI, exec, the VS Code extension and the desktop app's Codex tab — is
    /// the overwhelming majority; a ChatGPT Work rollout is recognised from its
    /// `originator` at scan time and overrides this.
    public static func defaultHarness(for tool: ToolType) -> Harness? {
        switch tool {
        case .codex:       .codex
        case .claude:      .claudeCode
        case .gemini:      .geminiCLI
        case .antigravity: .antigravity
        case .grok:        .grokBuild
        case .cursor:      .cursor
        case .muse:        .museCode
        case .museAgent:   .museAgent
        case .devin:       .devin
        case .mistralVibe: .mistralVibe
        case .chatgptChat, .alibaba, .alibabaTokenPlan, .copilot, .zai, .minimax, .kimi,
             .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan, .volcengine,
             .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass, .kilo, .kiro,
             .ollama, .openRouter, .deepSeek, .typeSafe, .warp, .noQuotaHarness:
            // `.noQuotaHarness` rows always carry their harness; there is no
            // single one to assume.
            nil
        }
    }

    /// Every harness owned by one L1 company, in declaration order.
    public static func harnesses(forCompany company: ToolType) -> [Harness] {
        let representative = company.coreProviderRepresentative ?? company
        return allCases.filter { $0.company == representative }
    }

    /// One filter-chip group: an L1 company and the harnesses under it.
    ///
    /// The company is context, not a peer of its members. Usage and cost
    /// surfaces filter by harness — that is the unit a row is labelled with —
    /// and the company chip exists only to toggle its harnesses in one click.
    public struct ChipGroup: Equatable, Sendable, Identifiable {
        public let company: ToolType
        public let harnesses: [Harness]

        public init(company: ToolType, harnesses: [Harness]) {
            self.company = company
            self.harnesses = harnesses
        }

        public var id: ToolType { company }

        public var harnessSet: Set<Harness> { Set(harnesses) }
    }

    /// Groups `harnesses` under `companies` for a harness-primary filter row.
    ///
    /// Companies are normalized to their representative and de-duplicated, the
    /// members keep `allCases` declaration order, and a company that
    /// contributes no harness is dropped — a chip that can only ever narrow to
    /// nothing should not be drawn. Pass a narrowed `harnesses` list (the ones
    /// a page actually knows about) to keep the row honest.
    public static func chipGroups(
        companies: [ToolType],
        harnesses: [Harness] = Harness.allCases
    ) -> [ChipGroup] {
        let available = Set(harnesses)
        var seen: Set<ToolType> = []
        var groups: [ChipGroup] = []
        for company in companies {
            let representative = company.coreProviderRepresentative ?? company
            guard seen.insert(representative).inserted else { continue }
            let members = Self.harnesses(forCompany: representative)
                .filter(available.contains)
            guard !members.isEmpty else { continue }
            groups.append(ChipGroup(company: representative, harnesses: members))
        }
        return groups
    }
}

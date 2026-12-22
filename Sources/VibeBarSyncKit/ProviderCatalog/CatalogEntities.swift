import Foundation

// MARK: - Catalogue entities
//
// Plain values. Every relation is a typed reference to another entity's id;
// `ProviderCatalog` holds the one instance of each table and the lookups.
// Only facts the code states are recorded: where the code has none, the
// field is absent (`nil`), and `docs/provider-catalog.md` says whether that
// is unknown, not applicable, or conflicting.

/// An L1 company: the subject Vibe Bar shows a provider under, and the one
/// it files a harness under for display. A display identity — not a
/// legal-entity claim, and not a statement of who made anything.
public struct ProviderCompany: Hashable, Sendable {
    /// Where the reference client (this Mac app) places the company's quota.
    /// It describes Vibe Bar's own layout, not an obligation on another
    /// client, which may arrange companies however its surfaces need.
    public enum QuotaPlacement: String, Codable, Hashable, Sendable {
        /// A dedicated card in Overview and Settings, one visibility switch.
        case dedicated
        /// Its SubProviders sit on the Misc page.
        case misc
        /// No quota on any surface: the company only has a usage-axis
        /// harness filed under it. (JSON `"none"`.)
        case noQuota = "none"
    }

    public let id: CompanyID
    /// The L1 name every quota surface shows (`ToolType.vendorName`).
    public let name: String
    public let quotaPlacement: QuotaPlacement
    /// The tool that stands for the company in the reference client's
    /// Overview and Settings (`ToolType.coreProviderRepresentative`).
    /// Dedicated companies only.
    public let quotaRepresentativeTool: ToolType?
    /// The company's own mark, where it has one its representative tool does
    /// not already wear.
    public let brandMark: BrandMark?
    /// Why a dedicated company without a `brandMark` wears its
    /// representative tool's mark instead.
    public let borrowedMarkReason: String?

    /// What a surface naming this company draws: its own mark, else its
    /// representative tool's. `nil` for a company no surface draws as a
    /// company (misc companies, and those with no quota).
    public var mark: ProviderMark? {
        if let brandMark { return .brand(brandMark) }
        return quotaRepresentativeTool.map(ProviderMark.tool)
    }

    public var markID: BrandMarkID? { mark?.markID }
}

/// A product brand the code states above several SubProviders of one
/// company — today only ChatGPT, over ChatGPT Agentic and ChatGPT Chat
/// (`ToolType.chatGPTQuotaTitle`, the plan prefix). Quota surfaces still list
/// SubProviders; a product groups them where a surface says so (the merged
/// ChatGPT card). Never inferred from similar names.
public struct ProviderProduct: Hashable, Sendable {
    public let id: ProductID
    public let companyID: CompanyID
    public let name: String
    public let markID: BrandMarkID

    /// What an Apple client draws for the product (`ProviderCatalog.providerMark(_:)`).
    public var mark: ProviderMark {
        guard let mark = ProviderCatalog.providerMark(markID) else {
            preconditionFailure("\(id.rawValue)'s mark \(markID.rawValue) has no ProviderMark")
        }
        return mark
    }
}

/// Which of a tool's buckets a quota source covers.
public enum BucketSelector: Hashable, Sendable {
    /// Every bucket the tool reports.
    case all
    /// Every bucket except these, which another SubProvider claims.
    case allExcept([String])
    /// Only these buckets, which arrive on another SubProvider's account.
    case only([String])

    /// Whether a bucket — or, for `nil`, the tool as a whole — is covered.
    public func contains(_ bucketID: String?) -> Bool {
        switch self {
        case .all: return true
        case .allExcept(let excluded): return bucketID.map { !excluded.contains($0) } ?? true
        case .only(let included): return bucketID.map(included.contains) ?? false
        }
    }

    /// True for `all` / `allExcept`: the source the tool as a whole resolves
    /// to. Exactly one per quota tool.
    public var coversWholeTool: Bool {
        if case .only = self { return false }
        return true
    }
}

/// How a SubProvider's buckets are arranged under it.
public enum QuotaGroupingPolicy: String, Codable, Hashable, Sendable {
    /// Each bucket goes through the L3 naming rules (`quota-naming-v1.json`),
    /// which decide whether it falls into a quota / model group at all — a
    /// bucket the rules give no group sits directly under the SubProvider.
    /// It does not promise that a group results.
    case byNamingRules
    /// The rules are not consulted: every bucket sits directly under the
    /// SubProvider, with no L3 group (Grok Bot's `grok_bot_weekly`).
    case ungrouped
}

/// Where a SubProvider's quota is read from: some or all buckets of one
/// adapter (`ToolType`, the storage and sync identity, referred to as is).
public struct QuotaSource: Hashable, Sendable {
    public let tool: ToolType
    public let buckets: BucketSelector
    /// The adapter's own name (`ToolType.toolName`), shown where a surface
    /// names the source — "Codex" under ChatGPT Agentic, "Token Plan" under
    /// Bailian. `nil` where the buckets sit directly under the SubProvider.
    public let toolName: String?
    public let grouping: QuotaGroupingPolicy
}

/// An L2 SubProvider on the quota axis. Most are read from one whole tool;
/// Grok Bot is one bucket of Cursor's; Bailian, Hunyuan and Doubao are each
/// read from two adapters that the code gives the same L2 name.
public struct SubProvider: Hashable, Sendable {
    public let id: SubProviderID
    public let companyID: CompanyID
    /// The product brand above it, where the code states one.
    public let productID: ProductID?
    /// The L2 name (`ToolType.productName` / `quotaSubProviderName`).
    public let name: String
    public let quotaSources: [QuotaSource]
    /// A mark the SubProvider wears instead of its tool's.
    public let brandMark: BrandMark?

    /// The mark a surface naming this SubProvider draws. Every source of one
    /// SubProvider wears the same one (`ProviderCatalogTests`), so which
    /// source is read does not matter.
    public var markID: BrandMarkID {
        guard let id = brandMark?.id ?? quotaSources.first?.tool.markID else {
            preconditionFailure("\(id.rawValue) has no mark")
        }
        return id
    }

    /// What an Apple client draws for the SubProvider as a whole: its own
    /// mark, else its sources' shared mark (`ProviderCatalog.providerMark(_:)`).
    public var mark: ProviderMark {
        if let brandMark { return .brand(brandMark) }
        guard let mark = ProviderCatalog.providerMark(markID) else {
            preconditionFailure("\(id.rawValue)'s mark \(markID.rawValue) has no ProviderMark")
        }
        return mark
    }
}

/// Where the ledger files a harness's usage rows: one ledger `tool` per row
/// (`Harness.ledgerTool`) and, when that tool's quota is tracked, the
/// SubProvider it is filed under.
///
/// It is a storage classification, not proof of what any request was
/// billed to, and it is single-valued because the ledger stores one `tool`
/// per row: a usage event is never counted against more than one
/// SubProvider. The tool is held explicitly rather than derived from the
/// SubProvider, so a SubProvider read from several adapters (Hunyuan) can be
/// referenced and reordering its sources changes nothing.
public struct LedgerClassification: Hashable, Sendable {
    /// The ledger's `tool` for this harness's rows: one of the SubProvider's
    /// quota-source tools, or `ToolType.noQuotaHarness` when no quota is
    /// tracked (rows are then priced from their model label).
    public let tool: ToolType
    /// The SubProvider `tool` is filed under; `nil` exactly when `tool` is
    /// `.noQuotaHarness`.
    public let subProviderID: SubProviderID?
    /// Whether this harness is the one a ledger row of `tool` belongs to
    /// when nothing more specific was stamped (`Harness.defaultHarness(for:)`).
    /// At most one harness per tool.
    public let defaultForTool: Bool

    public init(tool: ToolType, subProviderID: SubProviderID?, defaultForTool: Bool) {
        self.tool = tool
        self.subProviderID = subProviderID
        self.defaultForTool = defaultForTool
    }

    /// Whether this classification is coherent with `subProvider`: it names
    /// that SubProvider and `tool` is one of its quota sources' tools.
    public func isConsistent(with subProvider: SubProvider) -> Bool {
        isConsistent(withSubProvider: subProvider.id, sources: subProvider.quotaSources)
    }

    /// The same check against a SubProvider's id and sources in any order:
    /// the answer never depends on which source comes first.
    public func isConsistent(withSubProvider id: SubProviderID, sources: [QuotaSource]) -> Bool {
        id == subProviderID && sources.contains { $0.tool == tool }
    }
}

/// A harness on the usage axis: the CLI or app that produced a session.
///
/// The catalogue records only its own facts about a harness — the company
/// Vibe Bar files it under for display, how the ledger classifies its rows,
/// which mark it wears. The session library owns the harness itself;
/// `displayName` is a static projection of its `HarnessCatalog` name, held
/// equal by `ProviderCatalogTests`.
public struct UsageHarness: Hashable, Sendable {
    public let id: HarnessID
    /// The session library's display name, projected.
    public let displayName: String
    /// The company Vibe Bar files the harness under for display
    /// (`Harness.companyName`) — the same meaning `ProviderCompany` has
    /// everywhere. Not a claim about who made the harness, which the code
    /// cannot prove (the session library names other makers for some).
    public let companyID: CompanyID
    /// The **ledger classification**: where the ledger files this harness's
    /// usage rows.
    public let ledgerClassification: LedgerClassification
    /// A mark the harness wears instead of its ledger tool's.
    public let brandMark: BrandMark?
    /// For a harness with no tracked quota: the tool whose mark it borrows
    /// (brand only, never a quota claim).
    public let brandTool: ToolType?
    /// Apple clients only: the SF Symbol drawn when this build has no mark.
    public let placeholderSymbol: String

    /// The SubProvider of the ledger classification.
    public var ledgerSubProvider: SubProvider? {
        ledgerClassification.subProviderID.flatMap(ProviderCatalog.subProvider)
    }

    /// The ledger's `tool` for this harness's rows (`Harness.ledgerTool`).
    public var ledgerTool: ToolType { ledgerClassification.tool }

    /// What a session or usage row from this harness draws: its own mark,
    /// else its ledger tool's or brand tool's, else a placeholder symbol.
    /// The one resolved answer every client draws.
    public var mark: ProviderMark {
        if let brandMark { return .brand(brandMark) }
        let tool = ledgerTool == .noQuotaHarness ? brandTool : ledgerTool
        if let tool { return .tool(tool) }
        return .symbol(placeholderSymbol)
    }

    public var markID: BrandMarkID? { mark.markID }
}

/// A model price table, and which table a **no-quota harness's** model label
/// is *tried* against.
///
/// It describes candidate-table selection only. Selecting a table does not
/// mean the model has a price there (the label is then normalised and looked
/// up, and may still be unpriced), and it says nothing about who built a
/// model. It is not the full pricing algorithm either: rows of a quota tool
/// are priced by that tool's own scanner, and the LiteLLM import classifies
/// keys by its own rules. A second client must not treat these lists as a
/// complete model-to-price mapping.
public struct PriceFamily: Hashable, Sendable {
    public let id: PriceFamilyID
    /// The quota tool whose ledger rows this table prices
    /// (`PricingProviderFamily.tool`).
    public let pricingTool: ToolType
    /// No-quota harnesses only: a bare model id (after any gateway prefixes
    /// are peeled off) that starts with one of these is tried against this
    /// table. A plain prefix test — `gpt` also selects `gpt-oss-…`, `grok`
    /// also selects `grok-bot-…`.
    public let noQuotaModelIDPrefixes: [String]
    /// No-quota harnesses only: a `<provider>/<model>` label whose provider
    /// is one of these is tried against this table, before any model-id
    /// prefix is consulted.
    public let noQuotaProviderAliases: [String]

    /// Whether a no-quota harness's model label can select this table at all.
    public var isNoQuotaLabelCandidate: Bool {
        !noQuotaModelIDPrefixes.isEmpty || !noQuotaProviderAliases.isEmpty
    }
}

/// The static definition of a shared quota pool: its id, name and mark. Which
/// accounts and buckets form the pool is the publishing Mac's runtime
/// decision (`SyncQuotaSharedPool`), never a catalogue fact — and never
/// derived from accounts sharing a company.
public struct SharedPoolDefinition: Hashable, Sendable {
    public let id: PoolID
    /// The pool's name, which is also the value `SyncQuotaSharedPool.name`
    /// carries on the wire (a closed vocabulary): read from there.
    public let name: String
    public let brandMark: BrandMark

    public var markID: BrandMarkID { brandMark.id }

    /// What an Apple client draws for the pool.
    public var mark: ProviderMark { .brand(brandMark) }
}

/// A brand mark: its stable id and the asset it is drawn from. Apple-only
/// drawing details (draw scale, SF Symbol fallback, accent) stay in the Swift
/// API (`BrandMark`, `ToolType.markDrawScale` …) and out of the JSON contract.
public struct MarkDefinition: Hashable, Sendable {
    public let id: BrandMarkID
    /// The asset name without extension: `Resources/ProviderIcons/<name>.svg`.
    public let resourceName: String
}

/// One quota reading's resolved identity: everything a surface needs to name,
/// mark and group a bucket of a tool, from one resolution, so the label, the
/// icon and the grouping can never disagree. `ProviderCatalog.quotaIdentity(tool:bucketID:)`.
public struct QuotaIdentity: Hashable, Sendable {
    public let tool: ToolType
    public let bucketID: String?
    public let company: ProviderCompany
    public let product: ProviderProduct?
    public let subProvider: SubProvider
    /// The quota source the bucket resolved to.
    public let source: QuotaSource

    /// L1.
    public var companyName: String { company.name }
    /// The product brand above the SubProvider, where the code states one.
    public var productName: String? { product?.name }
    /// L2.
    public var subProviderName: String { subProvider.name }
    /// The adapter's own name, or the SubProvider's where it has none.
    public var toolName: String { source.toolName ?? subProvider.name }
    public var grouping: QuotaGroupingPolicy { source.grouping }

    /// What a surface naming this SubProvider draws: the SubProvider's own
    /// mark, else the tool's.
    public var mark: ProviderMark {
        subProvider.brandMark.map(ProviderMark.brand) ?? .tool(tool)
    }

    public var markID: BrandMarkID { subProvider.markID }
}

import CryptoKit
import Foundation

/// Renders `ProviderCatalog` (VibeBarSyncKit) as the two files a second
/// client and a human read: `docs/contracts/provider-catalog-v1.json` and
/// `docs/provider-catalog.md`. It serialises the typed catalogue directly —
/// nothing parses Swift source. `ProviderCatalogContractTests` regenerates
/// both and fails when the committed copies differ; with
/// `VIBEBAR_WRITE_PROVIDER_CATALOG=1` it writes them instead.
///
/// Output is deterministic: fixed key order, catalogue order for every list,
/// no timestamps. Only confirmed facts reach the JSON; the Markdown also says,
/// for every fact the catalogue lacks, whether it is unknown, not applicable
/// or conflicting.
///
/// It lives in Core rather than in the kit because the Markdown also shows the
/// misc providers' other names (`menuTitle`, `statusProviderName`), which are
/// still Core's, so the reader can see where they drift.
public enum ProviderCatalogDocument {
    public static let schema = "provider-catalog-v1"
    /// Semantic version of the file's **structure**, not of its data.
    ///
    /// - Adding an entity (a company, a harness, a mark …) or a confirmed
    ///   relation is a data change: the version does not move.
    /// - Adding an optional field or a new entity kind is a structural minor
    ///   bump (`1.1.0`).
    /// - Removing a field, changing what a field means, or reusing an id is
    ///   breaking: a new schema (`provider-catalog-v2`).
    ///
    /// Consumers ignore optional fields they do not know and keep, or safely
    /// skip, ids they do not know. A consumer identifies the data it built
    /// against by the contract file's SHA-256 or the source revision it was
    /// generated from — there is deliberately no hand-maintained revision
    /// counter.
    public static let schemaVersion = "1.1.0"

    /// The evolution rules above, as the contract's note and the document
    /// state them.
    static let evolutionRules = """
        Evolution: adding an entity or a confirmed relation is a data change and leaves schemaVersion \
        alone; adding an optional field or an entity kind is a structural minor bump; removing a field, \
        changing a field's meaning or reusing an id is breaking and needs a new schema. Consumers must \
        ignore optional fields they do not know and keep or safely skip ids they do not know. A consumer \
        identifies the data it built against by this file's SHA-256 or the source revision it was \
        generated from; there is no hand-maintained revision counter.
        """

    // MARK: - JSON

    /// The contract. `markAssetsDirectory` is `Resources/ProviderIcons`; each
    /// mark's file there is digested so another client can detect a copy that
    /// diverged.
    public static func contractJSON(markAssetsDirectory: URL) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(Contract.make(markAssetsDirectory: markAssetsDirectory))
        data.append(0x0A)
        return data
    }

    struct Contract: Encodable {
        let schema: String
        let schemaVersion: String
        let note: String
        let companies: [CompanyRow]
        let products: [ProductRow]
        let subProviders: [SubProviderRow]
        let retiredQuotaProviders: [String]
        let harnesses: [HarnessRow]
        let priceFamilies: [PriceFamilyRow]
        let unpricedModelProviders: [String]
        let pools: [PoolRow]
        let marks: [MarkRow]
        let markAssets: [MarkAssetRow]

        static func make(markAssetsDirectory: URL) throws -> Contract {
            Contract(
                schema: ProviderCatalogDocument.schema,
                schemaVersion: ProviderCatalogDocument.schemaVersion,
                note: """
                Vibe Bar's provider catalogue: companies, products, SubProviders (quota axis), harnesses \
                (usage axis), price families, shared-pool definitions and brand marks, rendered from \
                ProviderCatalog (VibeBarSyncKit) by ProviderCatalogContractTests. Every list is in catalogue \
                order. Only confirmed facts appear; an absent optional field means the catalogue states no \
                fact, and docs/provider-catalog.md says whether that is unknown, not applicable or \
                conflicting. Identifiers: `tool` is a ToolType raw value and bucket ids are the adapters' \
                own (storage and sync contracts, as they are); harness ids are the session library's Harness \
                raw values and price-family ids PricingProviderFamily raw values, verbatim; every other id \
                is lowercase ASCII with hyphens, chosen once and never derived from a display name. An id \
                names the thing, never a hierarchy that could move (a company's name may be part of a \
                product's recognisable name); a mark's id is the id of the entity it stands for (a company's \
                CompanyID, a product's or SubProvider's ProductID or SubProviderID, a harness-only mark's \
                HarnessID, a pool's PoolID), one id however many entities wear it, and where a company and \
                its only SubProvider would both claim a mark it belongs to the one the artwork depicts; a \
                published id is never renamed or reused, and a later arrival disambiguates itself. A company is the subject Vibe Bar shows a provider or files a \
                harness under, for display: a harness's `companyID` is not a claim about who made it. \
                `quotaPlacement` (dedicated / misc / none) and `quotaRepresentativeTool` describe the \
                reference client's layout, not an obligation on other clients. A quota reading (tool, \
                bucket) resolves to the SubProvider whose `only` selector names the bucket, else to the \
                tool's single whole-tool source (`all` / `allExcept`); a null bucket resolves to the \
                whole-tool source. `grouping` is `byNamingRules` (each bucket goes through \
                quota-naming-v1.json's L3 rules, which may give it no group) or `ungrouped` (no L3 group). \
                `retiredQuotaProviders` lists ToolType raw values retained for decoding and naming; \
                clients omit those accounts and buckets from live quota surfaces. \
                `ledgerClassification` is where the ledger files a harness's usage rows: `tool` is the one \
                ledger tool per row, `subProviderID` the SubProvider it is filed under (absent exactly for \
                noQuotaHarness), and `defaultForTool` marks the at most one harness a row of that tool \
                falls back to; it is not proof of what a request was billed to, and one usage event is \
                never counted against more than one SubProvider. A price family's \
                `noQuotaModelIDPrefixes` and `noQuotaProviderAliases` say only which table a no-quota \
                harness's model label is tried against: not that the model has a price there, not who built \
                it, and not the complete pricing algorithm. A pool here is a name and a mark only: which \
                accounts form it is decided at runtime by the publishing Mac. Marks are named, not drawn: \
                `resourceName` is the asset name without extension, and markAssets lists the SHA-256 of \
                each file under Resources/ProviderIcons so a client can tell whether its copy matches. \
                \(ProviderCatalogDocument.evolutionRules)
                """,
                companies: ProviderCatalog.companies.map(CompanyRow.init),
                products: ProviderCatalog.products.map(ProductRow.init),
                subProviders: ProviderCatalog.subProviders.map(SubProviderRow.init),
                retiredQuotaProviders: RetiredQuotaProviders.tools.map(\.rawValue).sorted(),
                harnesses: ProviderCatalog.harnesses.map(HarnessRow.init),
                priceFamilies: ProviderCatalog.priceFamilies.map(PriceFamilyRow.init),
                unpricedModelProviders: ProviderCatalog.unpricedModelProviders,
                pools: ProviderCatalog.pools.map(PoolRow.init),
                marks: ProviderCatalog.marks.map(MarkRow.init),
                markAssets: try markAssets(in: markAssetsDirectory)
            )
        }

        static func markAssets(in directory: URL) throws -> [MarkAssetRow] {
            let files = Set(ProviderCatalog.marks.map { "\($0.resourceName).svg" })
            return try files.sorted().map { file in
                let data = try Data(contentsOf: directory.appendingPathComponent(file))
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                return MarkAssetRow(file: file, sha256: digest)
            }
        }
    }

    struct CompanyRow: Encodable {
        let id: String
        let name: String
        let quotaPlacement: String
        let quotaRepresentativeTool: String?
        let markID: String?

        init(_ company: ProviderCompany) {
            id = company.id.rawValue
            name = company.name
            quotaPlacement = company.quotaPlacement.rawValue
            quotaRepresentativeTool = company.quotaRepresentativeTool?.rawValue
            markID = company.markID?.rawValue
        }
    }

    struct ProductRow: Encodable {
        let id: String
        let companyID: String
        let name: String
        let markID: String

        init(_ product: ProviderProduct) {
            id = product.id.rawValue
            companyID = product.companyID.rawValue
            name = product.name
            markID = product.markID.rawValue
        }
    }

    struct BucketsRow: Encodable {
        let kind: String
        let ids: [String]?

        init(_ buckets: BucketSelector) {
            switch buckets {
            case .all: kind = "all"; ids = nil
            case .allExcept(let list): kind = "allExcept"; ids = list
            case .only(let list): kind = "only"; ids = list
            }
        }
    }

    struct QuotaSourceRow: Encodable {
        let tool: String
        let buckets: BucketsRow
        let toolName: String?
        let grouping: String

        init(_ source: QuotaSource) {
            tool = source.tool.rawValue
            buckets = BucketsRow(source.buckets)
            toolName = source.toolName
            grouping = source.grouping.rawValue
        }
    }

    struct SubProviderRow: Encodable {
        let id: String
        let companyID: String
        let productID: String?
        let name: String
        let markID: String
        let quotaSources: [QuotaSourceRow]

        init(_ subProvider: SubProvider) {
            id = subProvider.id.rawValue
            companyID = subProvider.companyID.rawValue
            productID = subProvider.productID?.rawValue
            name = subProvider.name
            markID = subProvider.markID.rawValue
            quotaSources = subProvider.quotaSources.map(QuotaSourceRow.init)
        }
    }

    struct LedgerClassificationRow: Encodable {
        let tool: String
        let subProviderID: String?
        let defaultForTool: Bool

        init(_ classification: LedgerClassification) {
            tool = classification.tool.rawValue
            subProviderID = classification.subProviderID?.rawValue
            defaultForTool = classification.defaultForTool
        }
    }

    struct HarnessRow: Encodable {
        let id: String
        let name: String
        let companyID: String
        let ledgerClassification: LedgerClassificationRow
        let markID: String?

        init(_ harness: UsageHarness) {
            id = harness.id.rawValue
            name = harness.displayName
            companyID = harness.companyID.rawValue
            ledgerClassification = LedgerClassificationRow(harness.ledgerClassification)
            markID = harness.markID?.rawValue
        }
    }

    struct PriceFamilyRow: Encodable {
        let id: String
        let pricingTool: String
        let noQuotaModelIDPrefixes: [String]
        let noQuotaProviderAliases: [String]

        init(_ family: PriceFamily) {
            id = family.id.rawValue
            pricingTool = family.pricingTool.rawValue
            noQuotaModelIDPrefixes = family.noQuotaModelIDPrefixes
            noQuotaProviderAliases = family.noQuotaProviderAliases
        }
    }

    struct PoolRow: Encodable {
        let id: String
        let name: String
        let markID: String

        init(_ pool: SharedPoolDefinition) {
            id = pool.id.rawValue
            name = pool.name
            markID = pool.markID.rawValue
        }
    }

    struct MarkRow: Encodable {
        let id: String
        let resourceName: String

        init(_ mark: MarkDefinition) {
            id = mark.id.rawValue
            resourceName = mark.resourceName
        }
    }

    struct MarkAssetRow: Encodable {
        let file: String
        let sha256: String
    }

    // MARK: - Fact status

    /// What the document says where the catalogue holds no fact. Only
    /// `confirmed` facts are in the runtime catalogue and the JSON contract.
    enum FactStatus: String {
        case confirmed
        case unknown
        case notApplicable = "not applicable"
        case conflicting
    }

    /// A cell for a fact the catalogue does not hold.
    static func missing(_ status: FactStatus, question: Int? = nil) -> String {
        "*\(status.rawValue)*" + (question.map { " (Q\($0))" } ?? "")
    }

    // MARK: - Markdown

    public static func markdown() -> String {
        var out: [String] = []
        func line(_ text: String = "") { out.append(text) }

        line("# Provider catalogue")
        line()
        line("<!-- Generated by ProviderCatalogContractTests from ProviderCatalog (VibeBarSyncKit). Do not edit by hand. -->")
        line()
        line("Companies, products, SubProviders, harnesses, price families, shared pools and brand marks, as")
        line("Vibe Bar's code states them today. The source is `Sources/VibeBarSyncKit/ProviderCatalog/`; the")
        line("machine-readable copy is `docs/contracts/provider-catalog-v1.json` (schema `\(schema)`, version")
        line("`\(schemaVersion)`). Regenerate both with")
        line("`VIBEBAR_WRITE_PROVIDER_CATALOG=1 swift test --filter ProviderCatalogContractTests`.")
        line()
        line("## Reading this document")
        line()
        line("Two axes, never mixed in one list:")
        line()
        line("- **SubProviders** are the quota axis: an L2 inside an L1 company, read from some or all buckets")
        line("  of one or more adapters (`ToolType`). A reading `(tool, bucket)` resolves to the SubProvider")
        line("  whose `only` selector names the bucket, else to the tool's whole-tool source.")
        line("- **Harnesses** are the usage axis: the CLI or app that produced a session. A harness has a")
        line("  *company* — the one Vibe Bar files it under for display, the same meaning a company has")
        line("  everywhere, not a claim about who made it (Q4) — and a *ledger classification*: the ledger tool")
        line("  its usage rows are stored under and the SubProvider that tool is filed under. That is a storage")
        line("  classification, not proof of what a request was billed to, and one usage event is never counted")
        line("  against more than one SubProvider. The catalogue records no billing relation; Gemini CLI (Q9),")
        line("  Grok Bot (Q6) and Claude Cowork (Q10) are where the code's other statements make that visible.")
        line("- A **product** is a brand the code states above several SubProviders — today only ChatGPT. It")
        line("  groups SubProviders; it does not replace them in quota lists.")
        line("- **Price families** are price tables. Their no-quota prefixes and aliases say only which table a")
        line("  no-quota harness's model label is *tried* against — not that the model has a price there, not")
        line("  who built it, and not the complete pricing algorithm.")
        line("- A **shared pool** here is a name and a mark only. Which accounts form a pool is decided at")
        line("  runtime by the publishing Mac (`SyncQuotaSharedPool`), never derived from a shared company.")
        line("- **Marks** are named by a stable id; the asset file (`Resources/ProviderIcons/<resource>.svg`) is")
        line("  an attribute of it, and the contract lists each file's SHA-256. Draw scale, SF Symbol fallbacks")
        line("  and accent borrowing are Apple-client presentation and live only in the Swift API.")
        line()
        let retired = RetiredQuotaProviders.tools.map(\.rawValue).sorted()
        line("Retired quota providers: " + retired.map { "`\($0)`" }.joined(separator: ", ") + ".")
        line("Their catalogue entries remain available to decode and name historical readings.")
        line()
        line("Every cell states a fact or says which of four it is:")
        line()
        line("- **confirmed** — the code states it. Only confirmed facts are in the runtime catalogue and the")
        line("  JSON contract; table cells without a marker are confirmed.")
        line("- **unknown** — the code states nothing; the open question is named where there is one.")
        line("- **not applicable** — the field does not apply to that row.")
        line("- **conflicting** — two places in the code disagree; the open question is named.")
        line()
        line("## Identifiers")
        line()
        line("- `ToolType` raw values and bucket ids are storage and sync contracts; the catalogue refers to them")
        line("  as they are. Harness ids are the session library's `Harness` raw values and price-family ids")
        line("  `PricingProviderFamily` raw values, verbatim, because ledger rows and pricing overrides store them.")
        line("- Every other id (company, product, SubProvider, mark, pool) is lowercase ASCII words joined by")
        line("  single hyphens, chosen once and never computed from a display name.")
        line("- An id names the thing, not where it sits: it never encodes a hierarchy that could move. A")
        line("  company's name may still be part of a product's recognisable name (`github-copilot`,")
        line("  `iflytek-spark`, `vercel-token-pass`).")
        line("- A mark's id is the id of the entity it stands for: a company's mark takes the `CompanyID`, a")
        line("  product's or SubProvider's the `ProductID` or `SubProviderID`, a mark only a harness wears the")
        line("  `HarnessID`, a pool's the `PoolID` — never an asset file's name, an adapter's name or a")
        line("  company-product compound. A mark several entities wear has one id (`chatgpt` for the product")
        line("  and both its SubProviders; `bailian`, `hunyuan`, `doubao` for both plans of each). Where a")
        line("  company and its only SubProvider would both claim a mark, it belongs to the one the artwork")
        line("  depicts, by the file's provenance comment or `<title>` and its current use: `iflytek`, `vercel`")
        line("  and `zhipu` are companies' marks worn by their only SubProvider. The Marks table says which.")
        line("- A published id is never renamed or reused. Renaming changes a display name only; moving an")
        line("  entity changes its reference (`companyID`, `productID`), not its id. A later entity whose natural")
        line("  name collides with a published id disambiguates itself.")
        line("- Each kind has its own identifier type in Swift (`CompanyID`, `ProductID`, `SubProviderID`,")
        line("  `HarnessID`, `PriceFamilyID`, `BrandMarkID`, `PoolID`), and every lookup names its dimension.")
        line()
        line("## Evolution")
        line()
        line("- Adding an entity (a company, a harness, a mark …) or a confirmed relation is a data change:")
        line("  `schemaVersion` does not move.")
        line("- Adding an optional field or a new entity kind is a structural minor change (`1.1.0`).")
        line("- Removing a field, changing what a field means, or reusing an id is breaking: a new schema")
        line("  (`provider-catalog-v2`).")
        line("- Consumers ignore optional fields they do not know, and keep or safely skip ids they do not know.")
        line("- A consumer identifies the data it built against by the contract file's SHA-256 or the source")
        line("  revision it was generated from. There is no hand-maintained revision counter.")

        line()
        line("## Companies")
        line()
        line("A company is the subject Vibe Bar shows a provider — or files a harness — under: a display")
        line("identity, not a legal entity and not a statement of who made anything. *Quota placement* and the")
        line("*quota representative tool* are where the reference client (this Mac app) puts the company's")
        line("quota; another client may lay companies out however its surfaces need.")
        line()
        line("| Company | id | Quota placement | Quota representative tool | Mark |")
        line("| --- | --- | --- | --- | --- |")
        for company in ProviderCatalog.companies {
            let representative = company.quotaRepresentativeTool.map { "`\($0.rawValue)`" }
                ?? missing(.notApplicable)
            line("| \(company.name) | `\(company.id.rawValue)` | \(placementText(company.quotaPlacement)) | "
                + "\(representative) | \(companyMarkCell(company)) |")
        }

        for company in ProviderCatalog.companies where company.quotaPlacement == .dedicated {
            line()
            line("## \(company.name)")
            line()
            line(companyMarkLine(company))
            let products = ProviderCatalog.products(ofCompany: company.id)
            if !products.isEmpty {
                line()
                line("**Products**")
                line()
                line("| Product | id | Mark | SubProviders |")
                line("| --- | --- | --- | --- |")
                for product in products {
                    let members = ProviderCatalog.subProviders(ofProduct: product.id).map(\.name).joined(separator: ", ")
                    line("| \(product.name) | `\(product.id.rawValue)` | `\(product.markID.rawValue)` | \(members) |")
                }
            }
            line()
            line("**SubProviders** (quota axis)")
            line()
            line("| SubProvider (L2) | id | Product | Quota source | Buckets | Tool name | Grouping | Mark |")
            line("| --- | --- | --- | --- | --- | --- | --- | --- |")
            for subProvider in ProviderCatalog.subProviders(ofCompany: company.id) {
                for source in subProvider.quotaSources {
                    line("| \(subProvider.name) | `\(subProvider.id.rawValue)` | \(productCell(subProvider)) | "
                        + "`\(source.tool.rawValue)` | \(bucketsText(source.buckets)) | \(toolNameCell(source)) | "
                        + "\(source.grouping.rawValue) | `\(subProvider.markID.rawValue)` |")
                }
            }
            let harnesses = ProviderCatalog.harnesses(ofCompany: company.id)
            if !harnesses.isEmpty {
                line()
                line("**Harnesses filed under \(company.name)** (usage axis)")
                line()
                harnessTable(harnesses, into: &out)
                if harnesses.contains(where: { $0.id == .grokBot }) {
                    line()
                    line("Grok Bot's usage is filed with Cursor's on the ledger: its dashboard rows are stored on")
                    line("Cursor's ledger tool, and the ledger stores a tool, not a bucket, so its classification is")
                    line("that tool's SubProvider, Grok Build. Every per-tool or per-SubProvider ledger total counts them")
                    line("as Grok Build's and cannot separate them; only the rows' `grokBot` harness stamp tells them apart.")
                    line("The harness keeps its own name and mark (Q6).")
                }
            }
        }

        line()
        line("## Misc providers")
        line()
        line("Quota on the Misc page; no company card, no cost scan. Bailian, Hunyuan and Doubao are each one")
        line("SubProvider read from two adapters: the code gives both the same L2 name, and L2 groups by it. The")
        line("last three columns are other names the code gives the same provider (`ToolType.displayName`,")
        line("`menuTitle`, `statusProviderName`; see Q13).")
        line()
        line("| Company | SubProvider (L2) | id | Product | Quota source | Tool name | Mark | Long name | Menu title | Status-page name |")
        line("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
        for company in ProviderCatalog.companies where company.quotaPlacement == .misc {
            for subProvider in ProviderCatalog.subProviders(ofCompany: company.id) {
                for source in subProvider.quotaSources {
                    let tool = source.tool
                    line("| \(company.name) | \(subProvider.name) | `\(subProvider.id.rawValue)` | "
                        + "\(productCell(subProvider)) | `\(tool.rawValue)` | \(toolNameCell(source)) | "
                        + "`\(subProvider.markID.rawValue)` | \(tool.displayName) | \(tool.menuTitle) | "
                        + "\(tool.statusProviderName) |")
                }
            }
        }

        line()
        line("Kimi accounts can report a rolling five-hour window and a shared monthly credit pool.")
        line("The `kimi.weekly` bucket is optional and appears only when the account reports a usable weekly window.")
        line()
        line("## Harnesses with no tracked quota")
        line()
        line("Ledger tool `noQuotaHarness`, no SubProvider: each request is priced from its model label")
        line("(`<provider>/<model>` or a bare model id) where a table knows the model. Being filed under the")
        line("same company as a SubProvider gives a harness no relation to it (Q12).")
        line()
        harnessTable(ProviderCatalog.harnesses.filter { $0.ledgerClassification.subProviderID == nil }, showCompany: true, into: &out)

        line()
        line("## Shared quota pools")
        line()
        line("| Pool | id | Mark | Members |")
        line("| --- | --- | --- | --- |")
        for pool in ProviderCatalog.pools {
            line("| \(pool.name) | `\(pool.id.rawValue)` | `\(pool.markID.rawValue)` | "
                + "decided at runtime by the publishing Mac (`SyncQuotaSharedPool`) |")
        }
        line()
        line("Whether the X Subscription is also a product or SubProvider is Q7.")

        line()
        line("## Price families")
        line()
        line("The price tables. A harness's ledger rows are priced from the family whose *pricing tool* is its")
        line("ledger tool. A harness with no tracked quota is priced per request from its model label, and the")
        line("two no-quota columns say only which table that label is **tried** against")
        line("(`CostUsagePricing.noQuotaPriceCandidate`): the label is trimmed and lowercased; a leading")
        line("`<provider>/` that is an alias selects its table, ahead of any model-id prefix (`openai/claude-x`")
        line("is tried in Codex's table);")
        line("a provider listed below as unpriced stops there; any other leading component (a gateway such as")
        line("`openrouter`, a proxy) is peeled off, at most four hops; a bare model id selects by a plain prefix")
        line("test, so `gpt-oss-…` is tried in Codex's table and `grok-bot-…` in Grok's, while `o1-…` and")
        line("`cursor-…` select none. The model id is then normalised and looked up, and may still have no")
        line("price. These lists are not a complete model-to-table mapping (the LiteLLM import classifies keys")
        line("by its own rules, Q15), and who built a model is not recorded.")
        line()
        line("| Price family | Pricing tool | No-quota model-id prefixes | No-quota provider aliases | Model maker |")
        line("| --- | --- | --- | --- | --- |")
        for family in ProviderCatalog.priceFamilies {
            line("| `\(family.id.rawValue)` | `\(family.pricingTool.rawValue)` (\(familyToolName(family))) | "
                + "\(labelCell(family.noQuotaModelIDPrefixes, family)) | "
                + "\(labelCell(family.noQuotaProviderAliases, family)) | \(missing(.unknown, question: 15)) |")
        }
        line()
        line("A no-quota label naming one of these providers stays unpriced rather than borrowing another "
            + "table's rates: " + ProviderCatalog.unpricedModelProviders.map { "`\($0)`" }.joined(separator: ", ") + ".")
        line()
        line("AntiGravity's and Devin's tables are reached only through their own rows. A request Devin ran on")
        line("another family's model is priced from that family's table at scan time")
        line("(`CostUsagePricing.devinCostUSD`). Cursor's cost comes from its dashboard, not from a table.")

        line()
        line("## Marks")
        line()
        line("| Mark | Resource | Stands for | Worn by |")
        line("| --- | --- | --- | --- |")
        for mark in ProviderCatalog.marks {
            let wearers = wearers(of: mark.id)
            line("| `\(mark.id.rawValue)` | `\(mark.resourceName)` | \(owner(of: mark.id) ?? missing(.unknown)) | "
                + "\(wearers.isEmpty ? missing(.notApplicable) : wearers.joined(separator: "; ")) |")
        }

        line()
        line("## Open questions")
        line()
        line("Facts the code does not state, or states two ways. The catalogue records today's behaviour and")
        line("leaves each of these to the owner; every question lists its candidate answers and is either")
        line("*unknown* (nothing in the code decides it) or *conflicting* (two places disagree).")
        for (index, question) in openQuestions.enumerated() {
            line()
            line("**Q\(index + 1). \(question.title)** Status: *\(question.status.rawValue)*.")
            line()
            line(question.state)
            line()
            for candidate in question.candidates {
                line("- \(candidate)")
            }
        }
        return out.joined(separator: "\n") + "\n"
    }

    // MARK: Cells

    private static func placementText(_ placement: ProviderCompany.QuotaPlacement) -> String {
        switch placement {
        case .dedicated: return "dedicated"
        case .misc: return "misc"
        case .noQuota: return "none (harnesses only)"
        }
    }

    private static func companyMarkCell(_ company: ProviderCompany) -> String {
        if let markID = company.markID {
            return "`\(markID.rawValue)`" + (company.borrowedMarkReason == nil ? "" : " (borrowed, Q2)")
        }
        // A usage-only company is drawn on no surface yet; whether it gets a
        // mark is open. A misc company is never drawn as a company.
        return company.quotaPlacement == .noQuota ? missing(.unknown, question: 12) : missing(.notApplicable)
    }

    private static func companyMarkLine(_ company: ProviderCompany) -> String {
        guard let markID = company.markID else { return "Mark: " + companyMarkCell(company) + "." }
        if let reason = company.borrowedMarkReason {
            return "Mark: `\(markID.rawValue)`, borrowed (Q2) — \(reason)"
        }
        return "Mark: `\(markID.rawValue)`."
    }

    private static func productCell(_ subProvider: SubProvider) -> String {
        if let product = subProvider.productID.flatMap(ProviderCatalog.product) {
            return "\(product.name) (`\(product.id.rawValue)`)"
        }
        // The X Subscription spans SpaceXSI's SubProviders; whether it is a
        // product over them is open. Elsewhere the code states no product.
        return subProvider.companyID == .spaceXAI ? missing(.unknown, question: 7) : missing(.notApplicable)
    }

    private static func toolNameCell(_ source: QuotaSource) -> String {
        source.toolName ?? missing(.notApplicable)
    }

    private static func harnessTable(_ harnesses: [UsageHarness], showCompany: Bool = false, into out: inout [String]) {
        if showCompany {
            out.append("| Harness | id | Company | Ledger tool | Ledger SubProvider | Default for tool | Mark |")
            out.append("| --- | --- | --- | --- | --- | --- | --- |")
        } else {
            out.append("| Harness | id | Ledger tool | Ledger SubProvider | Default for tool | Mark |")
            out.append("| --- | --- | --- | --- | --- | --- |")
        }
        for harness in harnesses {
            let classification = harness.ledgerClassification
            let ledger = harness.ledgerSubProvider.map { "\($0.name) (`\($0.id.rawValue)`)" } ?? "no tracked quota"
            let company = ProviderCatalog.company(harness.companyID)?.name ?? harness.companyID.rawValue
            var cells = ["\(harness.displayName)", "`\(harness.id.rawValue)`"]
            if showCompany { cells.append(company) }
            cells += [
                "`\(classification.tool.rawValue)`",
                ledger,
                classification.defaultForTool ? "yes" : "no",
                harnessMarkCell(harness),
            ]
            out.append("| " + cells.joined(separator: " | ") + " |")
        }
    }

    private static func harnessMarkCell(_ harness: UsageHarness) -> String {
        if let markID = harness.markID {
            let borrowed = harness.brandTool != nil && harness.ledgerClassification.subProviderID == nil
            return "`\(markID.rawValue)`" + (borrowed ? " (borrowed, Q12)" : "")
        }
        // No asset in this build; DeepSeek's is part of Q12.
        return harness.companyID == .deepSeek ? missing(.unknown, question: 12) : missing(.unknown)
    }

    private static func familyToolName(_ family: PriceFamily) -> String {
        ProviderCatalog.quotaIdentity(tool: family.pricingTool, bucketID: nil)?.subProviderName ?? family.id.rawValue
    }

    private static func labelCell(_ items: [String], _ family: PriceFamily) -> String {
        guard family.isNoQuotaLabelCandidate else { return missing(.notApplicable) }
        return items.isEmpty ? "none" : items.map { "`\($0)`" }.joined(separator: ", ")
    }

    private static func bucketsText(_ buckets: BucketSelector) -> String {
        func codeList(_ items: [String]) -> String { items.map { "`\($0)`" }.joined(separator: ", ") }
        switch buckets {
        case .all: return "all"
        case .allExcept(let list): return "all except " + codeList(list)
        case .only(let list): return "only " + codeList(list)
        }
    }

    /// Every subject that wears `mark`, by kind.
    private static func wearers(of mark: BrandMarkID) -> [String] {
        var result: [String] = []
        func add(_ kind: String, _ names: [String]) {
            if !names.isEmpty { result.append("\(kind) " + names.joined(separator: ", ")) }
        }
        add("company", ProviderCatalog.companies.filter { $0.markID == mark }.map(\.name))
        add("product", ProviderCatalog.products.filter { $0.markID == mark }.map(\.name))
        add("SubProvider", ProviderCatalog.subProviders.filter { $0.markID == mark }.map(\.name))
        add("harness", ProviderCatalog.harnesses.filter { $0.markID == mark }.map(\.displayName))
        add("pool", ProviderCatalog.pools.filter { $0.markID == mark }.map(\.name))
        return result
    }

    /// The entity a mark stands for under the mark rule: the one whose id
    /// it carries — a wearer, or the company of a wearer that is its only
    /// SubProvider. Kinds are tried in the order the rule names them.
    private static func owner(of mark: BrandMarkID) -> String? {
        let id = mark.rawValue
        let subProviders = ProviderCatalog.subProviders.filter { $0.markID == mark }
        if let company = ProviderCatalog.companies.first(where: { company in
            company.id.rawValue == id && (company.markID == mark || subProviders.contains {
                $0.companyID == company.id && ProviderCatalog.subProviders(ofCompany: company.id).count == 1
                    && ProviderCatalog.subProvider(SubProviderID(rawValue: id)) == nil
            })
        }) { return "company \(company.name)" }
        if let product = ProviderCatalog.products.first(where: { $0.id.rawValue == id && $0.markID == mark }) {
            return "product \(product.name)"
        }
        if let subProvider = subProviders.first(where: { $0.id.rawValue == id }) {
            return "SubProvider \(subProvider.name)"
        }
        if let pool = ProviderCatalog.pools.first(where: { $0.id.rawValue == id && $0.markID == mark }) {
            return "pool \(pool.name)"
        }
        if let harness = ProviderCatalog.harnesses.first(where: { $0.id.rawValue == id && $0.markID == mark }) {
            return "harness \(harness.displayName)"
        }
        return nil
    }

    // MARK: - Open questions

    struct OpenQuestion {
        let title: String
        let status: FactStatus
        let state: String
        let candidates: [String]
    }

    static let openQuestions: [OpenQuestion] = [
        OpenQuestion(
            title: "OpenAI's product layer.",
            status: .unknown,
            state: "The code names one product brand, ChatGPT, over ChatGPT Agentic and ChatGPT Chat (`ToolType.chatGPTQuotaTitle`, the plan prefix), and the catalogue records it as product `chatgpt`. Overview, the provider page and the synced layout merge the two into one card titled ChatGPT; every other quota list shows the two SubProviders.",
            candidates: [
                "(a) Quota surfaces show the product level (ChatGPT) above the two SubProviders everywhere.",
                "(b) The product groups cards and plans only; quota lists keep the two SubProviders (today).",
                "(c) ChatGPT Work becomes a SubProvider too; today it is a harness and a Codex share label.",
            ]
        ),
        OpenQuestion(
            title: "OpenAI's company mark.",
            status: .unknown,
            state: "OpenAI has no mark of its own and wears ChatGPT's (`chatgpt`, `ProviderIcon-codex`).",
            candidates: [
                "(a) Record ChatGPT's mark as OpenAI's company mark (today's behaviour).",
                "(b) Add a separate OpenAI company mark asset.",
            ]
        ),
        OpenQuestion(
            title: "Marks on the Skills and Agent Library pages.",
            status: .conflicting,
            state: "The Codex harness wears `codex` (`ProviderIcon-codex-session`), but the Skills page's Codex target wears ChatGPT's mark (`SkillListRow` reads `ToolType(rawValue:)`); the OpenCode harness wears `opencode-go` while the Skills page draws an SF Symbol. Neither page reads the catalogue yet.",
            candidates: [
                "Skills and Agent Library follow the harness mark from `ProviderCatalog.harness(_:)`.",
                "Keep them as they are.",
            ]
        ),
        OpenQuestion(
            title: "Company spellings.",
            status: .conflicting,
            state: "The quota axis says SpaceXSI and Google AI; the price tables call themselves \"xAI Grok\" and \"Google Gemini\" in the bundled `pricing.json` but \"xAI\" and \"Google\" in the importers' defaults (so the catalogue records no table label); agent-session-kit's `Harness.swift` doc table names makers — xAI for Grok Build and Grok Bot, Anysphere for Cursor, Anomaly for OpenCode. The catalogue records no maker: a harness's `companyID` is the company Vibe Bar files it under for display (SpaceXSI for Cursor, OpenCode for OpenCode), which the code does state.",
            candidates: [
                "Use the quota-axis spelling everywhere and change the kit's doc table and the price-table labels.",
                "Add a legal-entity field beside the display name.",
                "Add a separate, optional maker relation for harnesses once the code can state it.",
            ]
        ),
        OpenQuestion(
            title: "Cursor and Bugbot.",
            status: .conflicting,
            state: "Cursor was renamed Grok Build: the SubProvider shows the new name and keeps the id `cursor`; the harness of the Cursor app's own sessions is still Cursor. The Bugbot share label is filed under it and wears its mark (`SharedPoolSummary`, `GrokDashboardUsage`), while status.x.ai lists it under \"Grok Build: Review Agents\". The catalogue has no Bugbot entry.",
            candidates: [
                "Bugbot's parent SubProvider: Grok Build, or Grok.",
                "Bugbot's mark: Cursor's, Grok's, or a new one.",
                "The Cursor harness: keep it separate, or fold it into Grok Build.",
            ]
        ),
        OpenQuestion(
            title: "Grok Bot's usage.",
            status: .unknown,
            state: "Grok Bot's local cache gives sessions only, with no model, tokens or cost. Cursor's dashboard ledger does carry its requests: an event whose `clientType` is \"grok-bot\", or whose model name starts with \"grok-bot\", is stamped harness `grokBot` (`CursorCostUsageFetcher.isGrokBot`) and stored on Cursor's ledger tool with the dashboard's model, tokens and cost. The ledger stores a tool, not a bucket, so those rows are filed with Cursor's: the harness's ledger classification is tool `cursor` under SubProvider Grok Build, and every per-tool or per-SubProvider ledger total counts Grok Bot's usage as Cursor's and cannot separate it — only the rows' harness stamp does. The catalogue therefore records no ledger relation between harness Grok Bot and SubProvider Grok Bot (Cursor's `grok_bot_weekly` bucket); linking them would be an inference the ledger cannot back. What is open is whether the harness stamp should stay.",
            candidates: [
                "(a) Keep it: local sessions without usage, dashboard usage stamped harness Grok Bot and filed with Cursor's (today).",
                "(b) Stop attributing those events to Grok Bot and leave them under Cursor.",
            ]
        ),
        OpenQuestion(
            title: "What is the X Subscription?",
            status: .unknown,
            state: "The catalogue records it as shared pool `x-subscription` — a name (`SyncQuotaSharedPool.xSubscriptionName`) and a mark — and nothing else; on unified billing it is the only quota row SpaceXSI shows. Which accounts form the pool stays the publishing Mac's runtime decision.",
            candidates: [
                "(a) A product or SubProvider whose members are Grok, Grok Build, Grok Bot and Bugbot.",
                "(b) A plan or bundle that stays a pool definition outside the product levels (today).",
            ]
        ),
        OpenQuestion(
            title: "The `grok` SubProvider's name.",
            status: .unknown,
            state: "The SubProvider and its tool name are both \"Grok\", the harness is \"Grok Build\", and the plan brand switches between SuperGrok, X and Grok.",
            candidates: ["Keep \"Grok\".", "Rename the SubProvider to \"Grok Build\" (display name only; the id stays `grok`)."]
        ),
        OpenQuestion(
            title: "Gemini CLI's ledger classification.",
            status: .conflicting,
            state: "The catalogue records Gemini Web because `Harness.quotaTool` files Gemini CLI's rows under `gemini`, while the naming spec says Gemini Web has no local usage.",
            candidates: ["(a) Keep it.", "(b) Gemini CLI has no tracked quota (filed under Google AI only)."]
        ),
        OpenQuestion(
            title: "Claude's SubProviders and groups.",
            status: .unknown,
            state: "claude.ai's \"Cowork\" share matches the Claude Cowork harness but `QuotaProductHarnessTable` has no row for it; Duet, Design, Routine and OAuth apps are L3 groups under Claude.",
            candidates: [
                "Add the Cowork row, or keep \"Claude Code only\".",
                "Keep Duet / Design / Routine / OAuth as L3 groups, or promote some to SubProviders (with marks).",
            ]
        ),
        OpenQuestion(
            title: "Codex surfaces and harnesses.",
            status: .unknown,
            state: "Codex's share labels (Desktop app, CLI, Exec, IDE extensions, Web, Mobile, ChatGPT Work, GitHub code review, Integrations, SDK) map to no harness.",
            candidates: [
                "CLI, Exec, IDE extensions and Desktop app → Codex; ChatGPT Work → ChatGPT Work; Web, Mobile, GitHub, Integrations and SDK have no local harness.",
                "Leave them unmapped.",
            ]
        ),
        OpenQuestion(
            title: "Harnesses with no tracked quota.",
            status: .unknown,
            state: "OpenCode only borrows OpenCode Go's mark; WorkBuddy and CodeBuddy Code are only filed under Tencent; DeepSeek Harness is filed under DeepSeek and uses its own placeholder. The catalogue records the ledger tool `noQuotaHarness`, with no SubProvider, for each. The DeepSeek API wallet is a separate quota source.",
            candidates: [
                "For each: \"same company, no billing relation\" (today), or a relation to a named SubProvider.",
                "Give DeepSeek a company mark, or keep the harness placeholder.",
            ]
        ),
        OpenQuestion(
            title: "Misc providers' names.",
            status: .conflicting,
            state: "Company, menu title, status-page name and long name are written separately and disagree (see the Misc table: Zhipu / Zhipu GLM / Z.ai; ByteDance / Volcengine / Doubao; Tencent / Tencent Hunyuan / Tencent Cloud; \"GitHub - Copilot\"). The mini window also titles Bailian \"QWEN\".",
            candidates: [
                "One company name and one SubProvider name per provider; derive the others.",
                "Keep explicit status-page and long-name fields in the catalogue.",
            ]
        ),
        OpenQuestion(
            title: "Misc providers that are agents.",
            status: .unknown,
            state: "Copilot, Kiro, Warp and Kilo are agents or IDEs with no harness in agent-session-kit.",
            candidates: ["Reserve harness entries marked \"no session adapter\".", "Leave them out until an adapter exists."]
        ),
        OpenQuestion(
            title: "Model-id prefixes and model makers.",
            status: .conflicting,
            state: "Two paths pick a table from a model id, by different rules. The no-quota path (`CostUsagePricing.noQuotaPriceCandidate`) uses the catalogue's prefixes as a plain prefix test — `gpt`, `o3`, `o4`, `codex`, `claude`, `gemini`, `grok` and the Mistral names — so `gpt-oss-120b` is tried in Codex's table and `grok-bot-…` in Grok's, while `o1-…` and `cursor-…` select none; a selected table may still have no row for the id. The LiteLLM import classifies keys by its own rules: bare `gpt-`, `claude-`, `gemini-`, `grok-`, and the prefixed `xai/grok-`, `meta/muse-`, `cognition/` and `mistral/`. The catalogue records only the no-quota candidate lists, not who built a model, and the unpriced providers name no company.",
            candidates: [
                "One prefix list per family, read by both paths, plus a model-maker relation with a priced / unpriced flag.",
                "Keep the two paths separate and the model layer as price families only (today).",
            ]
        ),
        OpenQuestion(
            title: "Price-table labels.",
            status: .unknown,
            state: "`PricingProviderFamily.label` shows a table as \"Company · SubProvider\" (\"OpenAI · ChatGPT Agentic\", \"Cognition · Devin\").",
            candidates: ["Show the model maker only.", "Keep it."]
        ),
        OpenQuestion(
            title: "Harness colour.",
            status: .conflicting,
            state: "`Theme.harnessAccent` uses the ledger tool's accent (Cursor is ink) while `Harness.usageTint` uses the company's (Cursor is Grok's slate). Accents stay outside the catalogue until this is settled.",
            candidates: ["Ledger tool's accent.", "Company's accent."]
        ),
        OpenQuestion(
            title: "Where the SVGs live.",
            status: .unknown,
            state: "The kit names marks (`BrandMarkID`); the Mac ships the files in `Resources/ProviderIcons`, and the contract lists each file's SHA-256 so a copy can be checked; the iPhone has none yet.",
            candidates: [
                "(a) Each client bundles its own copy by resource name (today).",
                "(b) The kit ships the SVGs as resources, copied into the app the way the i18n bundle is.",
            ]
        ),
        OpenQuestion(
            title: "The i18n glossary.",
            status: .conflicting,
            state: "`vibe-bar-i18n`'s `_glossary.json` lacks several harnesses and companies and lists \"Cursor Agent\" and \"Codex CLI\", which the catalogue does not name.",
            candidates: ["Generate or check the glossary from `provider-catalog-v1.json`.", "Keep it hand-written."]
        ),
        OpenQuestion(
            title: "Vibe Bar Desktop's copy.",
            status: .conflicting,
            state: "The Rust `ToolType::hierarchy` lacks chatgptChat, muse, museAgent, devin, mistralVibe and vercelTokenPass.",
            candidates: ["Fill it from this contract.", "Track it separately."]
        ),
        OpenQuestion(
            title: "The Hermes mark.",
            status: .unknown,
            state: "`ProviderIcon-hermes.svg` is used only by the Skills page and is not in the catalogue.",
            candidates: ["Leave it out.", "Add it, marked for replacement."]
        ),
        OpenQuestion(
            title: "The SpaceXSI mark's provenance.",
            status: .conflicting,
            state: "`ProviderIcon-spacexai.svg` says it carries the official mark's paths, while the brand-icon handover asks for an original drawing.",
            candidates: ["Keep the official paths and the note.", "Replace it with an original mark."]
        ),
    ]
}

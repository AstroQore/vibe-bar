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
    /// Semantic version of the file's structure. A new optional field or a
    /// new entity is a minor bump; removing or retyping a field, changing
    /// what one means, or reusing an id is a new schema (`provider-catalog-v2`).
    public static let schemaVersion = "1.0.0"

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
                is lowercase ASCII with hyphens, chosen once, never derived from a display name, never \
                encoding its parent, never renamed or reused. A quota reading (tool, bucket) resolves to the \
                SubProvider whose `only` selector names the bucket, else to the tool's single whole-tool \
                source (`all` / `allExcept`); a null bucket resolves to the whole-tool source. \
                `ledgerClassification` is where the ledger files a harness's usage rows (one tool per row), \
                not proof of what a request was billed to; one usage event is never counted against more \
                than one SubProvider. Price families say which table a model id falls under, not who built \
                the model. A pool here is a name and a mark only: which accounts form it is decided at \
                runtime by the publishing Mac. Marks are named, not drawn: `resourceName` is the asset name \
                without extension, and markAssets lists the SHA-256 of each file under \
                Resources/ProviderIcons so a client can tell whether its copy matches.
                """,
                companies: ProviderCatalog.companies.map(CompanyRow.init),
                products: ProviderCatalog.products.map(ProductRow.init),
                subProviders: ProviderCatalog.subProviders.map(SubProviderRow.init),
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
        let tier: String
        let representativeTool: String?
        let markID: String?

        init(_ company: ProviderCompany) {
            id = company.id.rawValue
            name = company.name
            tier = company.tier.rawValue
            representativeTool = company.representativeTool?.rawValue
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
    }

    struct HarnessRow: Encodable {
        let id: String
        let name: String
        let makerID: String
        let ledgerClassification: LedgerClassificationRow
        let ledgerDefault: Bool
        let markID: String?

        init(_ harness: UsageHarness) {
            id = harness.id.rawValue
            name = harness.displayName
            makerID = harness.makerID.rawValue
            ledgerClassification = LedgerClassificationRow(
                tool: harness.ledgerTool.rawValue,
                subProviderID: harness.ledgerClassification?.rawValue
            )
            ledgerDefault = harness.isLedgerDefault
            markID = harness.markID?.rawValue
        }
    }

    struct PriceFamilyRow: Encodable {
        let id: String
        let pricesTool: String
        let modelIDPrefixes: [String]
        let providerAliases: [String]

        init(_ family: PriceFamily) {
            id = family.id.rawValue
            pricesTool = family.pricesTool.rawValue
            modelIDPrefixes = family.modelIDPrefixes
            providerAliases = family.providerAliases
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
        line("  *maker* (a company) and a *ledger classification*: the SubProvider whose ledger tool its usage")
        line("  rows are filed under. That is a storage classification, not proof of what a request was billed")
        line("  to, and one usage event is never counted against more than one SubProvider. The catalogue")
        line("  records no billing relation; Gemini CLI (Q9), Grok Bot (Q6) and Claude Cowork (Q10) are where")
        line("  the code's other statements make that visible.")
        line("- A **product** is a brand the code states above several SubProviders — today only ChatGPT. It")
        line("  groups SubProviders; it does not replace them in quota lists.")
        line("- **Price families** say which price table a model id falls under. They are not a statement of who")
        line("  built a model.")
        line("- A **shared pool** here is a name and a mark only. Which accounts form a pool is decided at")
        line("  runtime by the publishing Mac (`SyncQuotaSharedPool`), never derived from a shared company.")
        line("- **Marks** are named by a stable id; the asset file (`Resources/ProviderIcons/<resource>.svg`) is")
        line("  an attribute of it, and the contract lists each file's SHA-256. Draw scale, SF Symbol fallbacks")
        line("  and accent borrowing are Apple-client presentation and live only in the Swift API.")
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
        line("  single hyphens, chosen once: never computed from a display name and never encoding its parent.")
        line("- A published id is never renamed or reused. Renaming changes a display name only; moving an")
        line("  entity changes its reference (`companyID`, `productID`), not its id.")
        line("- Each kind has its own identifier type in Swift (`CompanyID`, `ProductID`, `SubProviderID`,")
        line("  `HarnessID`, `PriceFamilyID`, `BrandMarkID`, `PoolID`), and every lookup names its dimension.")

        line()
        line("## Companies")
        line()
        line("A company is the subject Vibe Bar shows a provider under: a display identity, not a legal entity.")
        line()
        line("| Company | id | Tier | Representative tool | Mark |")
        line("| --- | --- | --- | --- | --- |")
        for company in ProviderCatalog.companies {
            let representative = company.representativeTool.map { "`\($0.rawValue)`" }
                ?? missing(.notApplicable)
            line("| \(company.name) | `\(company.id.rawValue)` | \(tierText(company.tier)) | \(representative) | "
                + "\(companyMarkCell(company)) |")
        }

        for company in ProviderCatalog.companies where company.tier == .core {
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
            let harnesses = ProviderCatalog.harnesses(madeBy: company.id)
            if !harnesses.isEmpty {
                line()
                line("**Harnesses made by \(company.name)** (usage axis)")
                line()
                harnessTable(harnesses, into: &out)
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
        for company in ProviderCatalog.companies where company.tier == .misc {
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
        line("## Harnesses with no tracked quota")
        line()
        line("Ledger tool `noQuotaHarness`: no ledger classification, and each request is priced from its model")
        line("label (`<provider>/<model>` or a bare model id). Sharing a company with a SubProvider gives a")
        line("harness no relation to it (Q12).")
        line()
        harnessTable(ProviderCatalog.harnesses.filter { $0.ledgerClassification == nil }, showMaker: true, into: &out)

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
        line("Which price table a model id falls under. A harness's ledger rows are repriced from the family")
        line("whose *prices rows of* tool is its ledger tool; a harness with no tracked quota is priced per request")
        line("from its model label through the prefixes and aliases below. Who built a model is not recorded.")
        line()
        line("| Price family | Prices rows of | Model-id prefixes | Provider aliases | Model maker |")
        line("| --- | --- | --- | --- | --- |")
        for family in ProviderCatalog.priceFamilies {
            line("| `\(family.id.rawValue)` | `\(family.pricesTool.rawValue)` (\(familyToolName(family))) | "
                + "\(labelCell(family.modelIDPrefixes, family)) | \(labelCell(family.providerAliases, family)) | "
                + "\(missing(.unknown, question: 15)) |")
        }
        line()
        line("A label naming one of these providers stays unpriced rather than borrowing another table's rates: "
            + ProviderCatalog.unpricedModelProviders.map { "`\($0)`" }.joined(separator: ", ") + ".")
        line()
        line("AntiGravity's and Devin's tables are reached only through their own rows. A request Devin ran on")
        line("another family's model is priced from that family's table at scan time")
        line("(`CostUsagePricing.devinCostUSD`). Cursor's cost comes from its dashboard, not from a table.")

        line()
        line("## Marks")
        line()
        line("| Mark | Resource | Worn by |")
        line("| --- | --- | --- |")
        for mark in ProviderCatalog.marks {
            let wearers = wearers(of: mark.id)
            line("| `\(mark.id.rawValue)` | `\(mark.resourceName)` | "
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

    private static func tierText(_ tier: ProviderCompany.Tier) -> String {
        switch tier {
        case .core: return "core"
        case .misc: return "misc"
        case .usageOnly: return "harness maker only"
        }
    }

    private static func companyMarkCell(_ company: ProviderCompany) -> String {
        if let markID = company.markID {
            return "`\(markID.rawValue)`" + (company.borrowedMarkReason == nil ? "" : " (borrowed, Q2)")
        }
        // A usage-only company is drawn on no surface yet; whether it gets a
        // mark is open. A misc company is never drawn as a company.
        return company.tier == .usageOnly ? missing(.unknown, question: 12) : missing(.notApplicable)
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
        // The X Subscription spans SpaceXAI's SubProviders; whether it is a
        // product over them is open. Elsewhere the code states no product.
        return subProvider.companyID == .spaceXAI ? missing(.unknown, question: 7) : missing(.notApplicable)
    }

    private static func toolNameCell(_ source: QuotaSource) -> String {
        source.toolName ?? missing(.notApplicable)
    }

    private static func harnessTable(_ harnesses: [UsageHarness], showMaker: Bool = false, into out: inout [String]) {
        if showMaker {
            out.append("| Harness | id | Maker | Ledger classification | Ledger tool | Ledger default | Mark |")
            out.append("| --- | --- | --- | --- | --- | --- | --- |")
        } else {
            out.append("| Harness | id | Ledger classification | Ledger tool | Ledger default | Mark |")
            out.append("| --- | --- | --- | --- | --- | --- |")
        }
        for harness in harnesses {
            let ledger = harness.ledgerSubProvider.map { "\($0.name) (`\($0.id.rawValue)`)" } ?? "no tracked quota"
            let maker = ProviderCatalog.company(harness.makerID)?.name ?? harness.makerID.rawValue
            var cells = ["\(harness.displayName)", "`\(harness.id.rawValue)`"]
            if showMaker { cells.append(maker) }
            cells += [
                ledger,
                "`\(harness.ledgerTool.rawValue)`",
                harness.isLedgerDefault ? "yes" : "no",
                harnessMarkCell(harness),
            ]
            out.append("| " + cells.joined(separator: " | ") + " |")
        }
    }

    private static func harnessMarkCell(_ harness: UsageHarness) -> String {
        if let markID = harness.markID {
            let borrowed = harness.brandTool != nil && harness.ledgerClassification == nil
            return "`\(markID.rawValue)`" + (borrowed ? " (borrowed, Q12)" : "")
        }
        // No asset in this build; DeepSeek's is part of Q12.
        return harness.makerID == .deepSeek ? missing(.unknown, question: 12) : missing(.unknown)
    }

    private static func familyToolName(_ family: PriceFamily) -> String {
        ProviderCatalog.quotaIdentity(tool: family.pricesTool, bucketID: nil)?.subProviderName ?? family.id.rawValue
    }

    private static func labelCell(_ items: [String], _ family: PriceFamily) -> String {
        guard family.isReachableByModelLabel else { return missing(.notApplicable) }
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
            state: "The quota axis says SpaceXAI and Google AI; the price tables call themselves \"xAI Grok\" and \"Google Gemini\" in the bundled `pricing.json` but \"xAI\" and \"Google\" in the importers' defaults (so the catalogue records no table label); agent-session-kit's `Harness.swift` doc table says xAI for Grok Build and Grok Bot, Anysphere for Cursor and Anomaly for OpenCode.",
            candidates: [
                "Use the quota-axis spelling everywhere and change the kit's doc table and the price-table labels.",
                "Add a legal-entity field beside the display name.",
            ]
        ),
        OpenQuestion(
            title: "Cursor and Bugbot.",
            status: .conflicting,
            state: "Cursor is its own SpaceXAI SubProvider and its own harness. The Bugbot share label is filed under Cursor and wears Cursor's mark (`SharedPoolSummary`, `GrokDashboardUsage`), while status.x.ai lists it under \"Grok Build: Review Agents\". The catalogue has no Bugbot entry.",
            candidates: [
                "Bugbot's parent SubProvider: Cursor, or Grok.",
                "Bugbot's mark: Cursor's, Grok's, or a new one.",
                "The Cursor harness: keep it separate, or fold it into Grok Build.",
            ]
        ),
        OpenQuestion(
            title: "Does Grok Bot have usage?",
            status: .conflicting,
            state: "The naming spec says Grok Bot never carries a model, tokens or cost, but Cursor dashboard events with `clientType` \"grok-bot\" are stamped harness `grokBot` (`CursorCostUsageFetcher`), whose ledger classification is Grok Bot on Cursor's ledger tool.",
            candidates: [
                "(a) Record \"no local usage, dashboard usage only\".",
                "(b) Stop attributing those events to Grok Bot.",
            ]
        ),
        OpenQuestion(
            title: "What is the X Subscription?",
            status: .unknown,
            state: "The catalogue records it as shared pool `x-subscription` — a name (`SyncQuotaSharedPool.xSubscriptionName`) and a mark — and nothing else; on unified billing it is the only quota row SpaceXAI shows. Which accounts form the pool stays the publishing Mac's runtime decision.",
            candidates: [
                "(a) A product or SubProvider whose members are Grok, Cursor, Grok Bot and Bugbot.",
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
            candidates: ["(a) Keep it.", "(b) Gemini CLI has no tracked quota (maker Google AI only)."]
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
            state: "OpenCode only borrows OpenCode Go's mark; WorkBuddy and CodeBuddy Code only share Tencent as maker; DeepSeek has no ToolType and no mark. The catalogue records a maker and no ledger classification for each.",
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
            state: "The no-quota path assigns `gpt`/`o3`/`o4`/`codex` and the Mistral family names; the LiteLLM import classifies only `gpt-`, `claude-`, `gemini-`, `grok-` and `xai/`, `meta/`, `cognition/`, `mistral/`. `o1`, `gpt-oss`, `cursor-*` and `grok-bot*` belong to no family. The catalogue records which table a model id falls under, not who built the model, and the unpriced providers name no company.",
            candidates: [
                "One prefix list per family, read by both paths, plus a model-maker relation with a priced / unpriced flag.",
                "Keep the two paths separate and the model layer as price families only.",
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
            title: "The SpaceXAI mark's provenance.",
            status: .conflicting,
            state: "`ProviderIcon-spacexai.svg` says it carries the official mark's paths, while the brand-icon handover asks for an original drawing.",
            candidates: ["Keep the official paths and the note.", "Replace it with an original mark."]
        ),
    ]
}

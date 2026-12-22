import XCTest
@testable import VibeBarCore

/// `ProviderCatalog` holds companies, products, SubProviders, harnesses, price
/// families, pools and marks. These tests hold its identifiers to their rules,
/// its relations to referential integrity, and — where an accessor elsewhere
/// still answers the same question with its own switch — the two to one
/// answer, so a change to either fails until the other agrees.
final class ProviderCatalogTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: - Identifiers

    func testIdentifiersAreUniquePerKind() {
        func assertUnique<ID: Hashable>(_ ids: [ID], _ kind: String) {
            XCTAssertEqual(Set(ids).count, ids.count, "duplicate \(kind) id")
        }
        assertUnique(ProviderCatalog.companies.map(\.id), "company")
        assertUnique(ProviderCatalog.products.map(\.id), "product")
        assertUnique(ProviderCatalog.subProviders.map(\.id), "SubProvider")
        assertUnique(ProviderCatalog.harnesses.map(\.id), "harness")
        assertUnique(ProviderCatalog.priceFamilies.map(\.id), "price family")
        assertUnique(ProviderCatalog.pools.map(\.id), "pool")
        assertUnique(ProviderCatalog.marks.map(\.id), "mark")
        assertUnique(ProviderCatalog.marks.map(\.resourceName), "mark resource")
    }

    func testNewIdentifiersAreLowercaseHyphenatedSlugs() {
        let slugs = ProviderCatalog.companies.map(\.id.rawValue)
            + ProviderCatalog.products.map(\.id.rawValue)
            + ProviderCatalog.subProviders.map(\.id.rawValue)
            + ProviderCatalog.pools.map(\.id.rawValue)
            + ProviderCatalog.marks.map(\.id.rawValue)
        for slug in slugs {
            XCTAssertTrue(CompanyID.isWellFormedSlug(slug), "\(slug) is not lowercase ASCII with hyphens")
        }
        XCTAssertFalse(CompanyID.isWellFormedSlug("Google-AI"))
        XCTAssertFalse(CompanyID.isWellFormedSlug("google--ai"))
        XCTAssertFalse(CompanyID.isWellFormedSlug("-google"))
        XCTAssertFalse(CompanyID.isWellFormedSlug(""))
    }

    /// Identifiers that already exist elsewhere are reused verbatim.
    func testExistingIdentifiersAreReusedVerbatim() {
        XCTAssertEqual(ProviderCatalog.harnesses.map(\.id.rawValue), Harness.allCases.map(\.rawValue))
        XCTAssertEqual(ProviderCatalog.priceFamilies.map(\.id.rawValue), PricingProviderFamily.allCases.map(\.rawValue))
    }

    // MARK: - The Core bridge to the session library

    func testTheBridgeCoversExactlyTheSessionLibrarysHarnesses() {
        XCTAssertEqual(ProviderCatalog.harnesses.map(\.id), Harness.allCases.map(\.catalogID))
        for harness in Harness.allCases {
            XCTAssertEqual(harness.catalogID.harness, harness)
            XCTAssertEqual(ProviderCatalog.harness(for: harness)?.id, harness.catalogID)
            XCTAssertEqual(ProviderCatalog.harness(id: harness.rawValue)?.id, harness.catalogID)
        }
        XCTAssertNil(HarnessID(rawValue: "notAHarness").harness)
        XCTAssertNil(ProviderCatalog.harness(id: "notAHarness"))
    }

    /// The kit projects the session library's display names; this proves the
    /// projection equal, so the iPhone can read names without the library.
    func testHarnessNamesAndClassificationsMatchTheSessionLibrary() {
        for harness in Harness.allCases {
            guard let entry = ProviderCatalog.harness(for: harness) else {
                XCTFail("no catalogue entry for \(harness.rawValue)"); continue
            }
            XCTAssertEqual(entry.displayName, harness.displayName, "HarnessCatalog spells it differently")
            XCTAssertEqual(entry.ledgerTool, harness.ledgerTool, harness.rawValue)
            XCTAssertEqual(entry.ledgerClassification != nil, harness.hasQuota, harness.rawValue)
            XCTAssertEqual(ProviderCatalog.company(entry.makerID)?.name, harness.companyName, harness.rawValue)
        }
    }

    func testLedgerDefaultsMatchTheLedgerBackfill() {
        for tool in ToolType.allCases {
            XCTAssertEqual(ProviderCatalog.ledgerDefaultHarness(for: tool)?.id.rawValue,
                           Harness.defaultHarness(for: tool)?.rawValue, tool.rawValue)
        }
    }

    // MARK: - Quota sources and the resolver

    func testEveryQuotaToolHasExactlyOneWholeToolSource() {
        var wholeTools: [ToolType] = []
        for subProvider in ProviderCatalog.subProviders {
            for source in subProvider.quotaSources where source.buckets.coversWholeTool {
                wholeTools.append(source.tool)
            }
        }
        XCTAssertEqual(wholeTools, ToolType.quotaProviderCases,
                       "one whole-tool source per quota tool, in ToolType declaration order")
        XCTAssertNil(ProviderCatalog.quotaIdentity(tool: .noQuotaHarness, bucketID: nil),
                     "the no-quota ledger identity is not on the quota axis")
    }

    func testBucketScopedSourcesClaimBucketsTheirToolGivesUp() {
        for subProvider in ProviderCatalog.subProviders {
            for source in subProvider.quotaSources {
                guard case .only(let buckets) = source.buckets else { continue }
                let owner = ProviderCatalog.quotaIdentity(tool: source.tool, bucketID: nil)
                XCTAssertNotEqual(owner?.subProvider.id, subProvider.id)
                for bucket in buckets {
                    XCTAssertEqual(ProviderCatalog.quotaIdentity(tool: source.tool, bucketID: bucket)?.subProvider.id,
                                   subProvider.id)
                    XCTAssertFalse(owner?.source.buckets.contains(bucket) ?? true,
                                   "\(owner?.subProvider.id.rawValue ?? "?") still claims \(bucket)")
                }
            }
        }
    }

    func testTheResolverAgreesWithEveryForwardingAccessor() {
        for tool in ToolType.quotaProviderCases {
            for bucket in [nil, "weekly", ProviderCatalog.grokBotBucketID] as [String?] {
                guard let identity = ProviderCatalog.quotaIdentity(tool: tool, bucketID: bucket) else {
                    XCTFail("\(tool.rawValue) did not resolve"); continue
                }
                XCTAssertEqual(identity.tool, tool)
                XCTAssertEqual(identity.bucketID, bucket)
                XCTAssertEqual(identity.companyName, tool.vendorName, tool.rawValue)
                XCTAssertEqual(identity.subProviderName, tool.quotaSubProviderName(bucketID: bucket), tool.rawValue)
                XCTAssertEqual(identity.subProvider.brandMark, BrandMark.subProvider(tool: tool, bucketID: bucket))
                XCTAssertEqual(identity.company.brandMark, BrandMark.company(for: tool))
                XCTAssertEqual(identity.mark.markID, identity.markID, "\(tool.rawValue): label and mark disagree")
            }
            let whole = ProviderCatalog.quotaIdentity(tool: tool, bucketID: nil)
            XCTAssertEqual(whole?.toolName, tool.toolName, tool.rawValue)
            XCTAssertEqual(whole?.grouping, .grouped, tool.rawValue)
        }
        let grokBot = ProviderCatalog.quotaIdentity(tool: .cursor, bucketID: ProviderCatalog.grokBotBucketID)
        XCTAssertEqual(grokBot?.subProvider.id, .grokBot)
        XCTAssertEqual(grokBot?.grouping, .ungrouped)
        XCTAssertEqual(grokBot?.markID, .grokBot)
    }

    func testEverySourceOfOneSubProviderWearsTheSameMark() {
        for subProvider in ProviderCatalog.subProviders where subProvider.brandMark == nil {
            let marks = Set(subProvider.quotaSources.map(\.tool.markID))
            XCTAssertEqual(marks.count, 1, "\(subProvider.id.rawValue)'s sources wear different marks")
        }
    }

    // MARK: - Products

    func testProductsGroupSubProvidersOfTheirOwnCompany() {
        for subProvider in ProviderCatalog.subProviders {
            guard let productID = subProvider.productID else { continue }
            let product = ProviderCatalog.product(productID)
            XCTAssertNotNil(product, "\(subProvider.id.rawValue) names an unknown product")
            XCTAssertEqual(product?.companyID, subProvider.companyID)
        }
        for product in ProviderCatalog.products {
            XCTAssertGreaterThan(ProviderCatalog.subProviders(ofProduct: product.id).count, 1,
                                 "a product is recorded only where the code groups several SubProviders")
        }
        XCTAssertEqual(ProviderCatalog.product(.chatGPT)?.name, ToolType.chatGPTQuotaTitle)
        XCTAssertEqual(ToolType.allCases.filter(\.isChatGPTQuotaSource), [.codex, .chatgptChat])
    }

    // MARK: - Harnesses

    func testLedgerClassificationsPointAtSingleSourceSubProviders() {
        for harness in ProviderCatalog.harnesses {
            guard let id = harness.ledgerClassification else {
                XCTAssertEqual(harness.ledgerTool, .noQuotaHarness, harness.id.rawValue)
                continue
            }
            guard let subProvider = ProviderCatalog.subProvider(id) else {
                XCTFail("\(harness.id.rawValue) is classified under an unknown SubProvider"); continue
            }
            XCTAssertEqual(subProvider.quotaSources.count, 1,
                           "the ledger stores one tool per row, so a classification names one source")
            XCTAssertEqual(subProvider.companyID, harness.makerID,
                           "\(harness.id.rawValue) is made by one company and filed under another's SubProvider")
        }
    }

    // MARK: - Companies

    func testCompanyNamesAndMembershipAgreeWithTheQuotaAxis() {
        for tool in ToolType.quotaProviderCases {
            let company = ProviderCatalog.quotaIdentity(tool: tool, bucketID: nil)?.company
            XCTAssertEqual(company?.name, tool.vendorName, tool.rawValue)
            if company?.tier == .core {
                XCTAssertEqual(company?.representativeTool, tool.coreProviderRepresentative, tool.rawValue)
            } else {
                XCTAssertNil(tool.coreProviderRepresentative, tool.rawValue)
            }
        }
        for representative in ToolType.coreProviderRepresentatives {
            let company = ProviderCatalog.quotaIdentity(tool: representative, bucketID: nil)!.company
            let members = ProviderCatalog.subProviders(ofCompany: company.id).flatMap { subProvider in
                subProvider.quotaSources.filter(\.buckets.coversWholeTool).map(\.tool)
            }
            XCTAssertEqual(members, representative.coreProviderMembers,
                           "\(company.name)'s SubProviders are its card's members, in its card's order")
        }
        for subProvider in ProviderCatalog.subProviders {
            XCTAssertNotNil(ProviderCatalog.company(subProvider.companyID), subProvider.id.rawValue)
        }
    }

    func testMiscCompaniesFollowTheMiscPage() {
        var seen: [CompanyID] = []
        for tool in ToolType.miscPageProviders {
            let id = ProviderCatalog.quotaIdentity(tool: tool, bucketID: nil)!.company.id
            if !seen.contains(id) { seen.append(id) }
        }
        XCTAssertEqual(ProviderCatalog.companies.filter { $0.tier == .misc }.map(\.id), seen)
    }

    func testEveryCoreCompanyHasAMarkOrSaysWhyItBorrowsOne() {
        for company in ProviderCatalog.companies where company.tier == .core {
            XCTAssertNotNil(company.representativeTool, company.name)
            XCTAssertNotNil(company.markID, company.name)
            XCTAssertTrue(
                (company.brandMark == nil) != (company.borrowedMarkReason == nil),
                "\(company.name): a company either has its own mark or states why it borrows one"
            )
        }
    }

    // MARK: - Marks

    func testEveryReferencedMarkIsDefinedAndShipsWithTheMac() {
        var referenced = Set(BrandMark.allCases.map(\.id))
        referenced.formUnion(ToolType.allCases.compactMap(\.markID))
        referenced.formUnion(ProviderCatalog.companies.compactMap(\.markID))
        referenced.formUnion(ProviderCatalog.products.map(\.markID))
        referenced.formUnion(ProviderCatalog.subProviders.map(\.markID))
        referenced.formUnion(ProviderCatalog.harnesses.compactMap(\.markID))
        referenced.formUnion(ProviderCatalog.pools.map(\.markID))
        XCTAssertEqual(referenced, Set(ProviderCatalog.marks.map(\.id)),
                       "every mark is referenced and every reference is defined")

        let icons = repositoryRoot.appendingPathComponent("Resources/ProviderIcons")
        for mark in ProviderCatalog.marks {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: icons.appendingPathComponent("\(mark.resourceName).svg").path),
                "\(mark.resourceName).svg is missing from Resources/ProviderIcons"
            )
        }
    }

    // MARK: - Pools

    func testPoolsAreNamesTheSyncVocabularyAllows() {
        for pool in ProviderCatalog.pools {
            XCTAssertTrue(SyncQuotaSharedPool.names.contains(pool.name), pool.id.rawValue)
        }
        XCTAssertEqual(ProviderCatalog.pool(.xSubscription)?.name, SyncQuotaSharedPool.xSubscriptionName)
        XCTAssertEqual(ProviderCatalog.pool(.xSubscription)?.brandMark, .xSubscription)
    }

    // MARK: - Price families

    func testPriceFamiliesAreThePriceTables() {
        for family in PricingProviderFamily.allCases {
            let entry = ProviderCatalog.priceFamily(PriceFamilyID(rawValue: family.rawValue))
            XCTAssertEqual(entry?.pricesTool, family.tool, family.rawValue)
        }
    }

    /// The no-quota path reads the catalogue; these labels pin that it still
    /// sends each one to the same table it always did.
    func testNoQuotaHarnessLabelsStillFindTheirTables() {
        let cases: [(String, String?)] = [
            ("anthropic/claude-sonnet-4-5", "claude"),
            ("claude-sonnet-4-5", "claude"),
            ("openai/gpt-5", "codex"),
            ("gpt-5", "codex"),
            ("google/gemini-2.5-pro", "gemini"),
            ("xai/grok-4", "grok"),
            ("deepseek/deepseek-chat", nil),
            ("moonshotai/kimi-k2", nil),
        ]
        for (label, family) in cases {
            let resolved = CostUsagePricing.noQuotaHarnessPricing(for: label, dataSet: PricingResolver.builtIn)
            let name: String?
            switch resolved {
            case .claude?: name = "claude"
            case .codex?: name = "codex"
            case .gemini?: name = "gemini"
            case .grok?: name = "grok"
            case nil: name = nil
            }
            if family == nil {
                XCTAssertNil(name, label)
            } else if name != nil {
                // A model the built-in table does not list resolves to nil; only
                // a resolved answer can name the wrong table.
                XCTAssertEqual(name, family, label)
            }
        }
    }
}

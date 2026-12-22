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
            XCTAssertEqual(ProviderCatalog.harness(rawValue: harness.rawValue)?.id, harness.catalogID)
        }
        XCTAssertNil(HarnessID(rawValue: "notAHarness").harness)
        XCTAssertNil(ProviderCatalog.harness(rawValue: "notAHarness"))
    }

    /// The kit projects the session library's display names; this proves the
    /// projection equal, so the iPhone can read names without the library.
    func testHarnessNamesAndClassificationsMatchTheSessionLibrary() {
        for harness in Harness.allCases {
            guard let entry = ProviderCatalog.harness(for: harness) else {
                XCTFail("no catalogue entry for \(harness.rawValue)"); continue
            }
            XCTAssertEqual(entry.displayName, harness.displayName, "HarnessCatalog spells it differently")
            // The company a harness is filed under for display — what
            // `Harness.companyName` shows — not who made it.
            XCTAssertEqual(ProviderCatalog.company(entry.companyID)?.name, harness.companyName, harness.rawValue)
        }
    }

    func testLedgerDefaultsMatchTheLedgerBackfill() {
        for tool in ToolType.allCases {
            XCTAssertEqual(ProviderCatalog.ledgerDefaultHarness(for: tool)?.id.rawValue,
                           Harness.defaultHarness(for: tool)?.rawValue, tool.rawValue)
        }
    }

    /// Every flagged harness is counted, not just the first one found, so a
    /// second default for a tool cannot hide behind the lookup.
    func testAtMostOneLedgerDefaultHarnessPerTool() {
        var defaults: [ToolType: [HarnessID]] = [:]
        for harness in ProviderCatalog.harnesses where harness.ledgerClassification.defaultForTool {
            defaults[harness.ledgerClassification.tool, default: []].append(harness.id)
        }
        for (tool, harnesses) in defaults {
            XCTAssertEqual(harnesses.count, 1, "\(tool.rawValue) has several default harnesses: \(harnesses)")
        }
        XCTAssertNil(defaults[.noQuotaHarness], "a no-quota row always carries its harness")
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

    /// The reverse of the test below: every bucket an `allExcept` source gives
    /// up is claimed by exactly one `only` source of the same tool, so no
    /// bucket falls into a gap between selectors.
    func testEveryExcludedBucketIsClaimedByExactlyOneOnlySource() {
        let sources = ProviderCatalog.subProviders.flatMap { subProvider in
            subProvider.quotaSources.map { (subProvider: subProvider.id, source: $0) }
        }
        var checked = 0
        for (_, source) in sources {
            guard case .allExcept(let excluded) = source.buckets else { continue }
            for bucket in excluded {
                let claimants = sources.filter { candidate in
                    guard candidate.source.tool == source.tool, case .only(let ids) = candidate.source.buckets else {
                        return false
                    }
                    return ids.contains(bucket)
                }
                XCTAssertEqual(claimants.count, 1, "\(source.tool.rawValue)'s \(bucket) is claimed by \(claimants.count)")
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 0, "Cursor's grok_bot_weekly is an excluded bucket")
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
            XCTAssertEqual(whole?.grouping, .byNamingRules, tool.rawValue)
            XCTAssertEqual(ProviderCatalog.quotaGrouping(tool: tool, bucketID: nil), whole?.grouping, tool.rawValue)
        }
        let grokBot = ProviderCatalog.quotaIdentity(tool: .cursor, bucketID: ProviderCatalog.grokBotBucketID)
        XCTAssertEqual(grokBot?.subProvider.id, .grokBot)
        XCTAssertEqual(grokBot?.grouping, .ungrouped)
        XCTAssertEqual(ProviderCatalog.quotaGrouping(tool: .cursor, bucketID: ProviderCatalog.grokBotBucketID), .ungrouped)
        XCTAssertNil(ProviderCatalog.quotaGrouping(tool: .noQuotaHarness, bucketID: nil))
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

    func testALedgerClassificationsToolBelongsToItsSubProvider() {
        for harness in ProviderCatalog.harnesses {
            let classification = harness.ledgerClassification
            guard let id = classification.subProviderID else { continue }
            guard let subProvider = ProviderCatalog.subProvider(id) else {
                XCTFail("\(harness.id.rawValue) is classified under an unknown SubProvider"); continue
            }
            XCTAssertNotEqual(classification.tool, .noQuotaHarness, harness.id.rawValue)
            XCTAssertTrue(subProvider.quotaSources.map(\.tool).contains(classification.tool),
                          "\(harness.id.rawValue)'s ledger tool is not one of \(id.rawValue)'s sources")
            XCTAssertTrue(classification.isConsistent(with: subProvider), harness.id.rawValue)
            XCTAssertEqual(harness.ledgerSubProvider?.id, id)
        }
    }

    /// The ledger stores a tool, not a bucket, so a harness's rows can only
    /// be filed under the SubProvider its ledger tool as a whole resolves to.
    /// A bucket-scoped SubProvider (Grok Bot's `grok_bot_weekly`) is never a
    /// ledger classification.
    func testALedgerClassificationIsTheSubProviderItsToolResolvesTo() {
        for harness in ProviderCatalog.harnesses {
            let classification = harness.ledgerClassification
            guard let id = classification.subProviderID else { continue }
            XCTAssertEqual(ProviderCatalog.quotaIdentity(tool: classification.tool, bucketID: nil)?.subProvider.id, id,
                           harness.id.rawValue)
        }
    }

    /// Grok Bot's dashboard rows sit on Cursor's ledger tool and are filed
    /// with Cursor's; the harness keeps its own name and mark.
    func testGrokBotsUsageIsFiledWithCursors() throws {
        let grokBot = try XCTUnwrap(ProviderCatalog.harness(.grokBot))
        XCTAssertEqual(grokBot.ledgerClassification,
                       LedgerClassification(tool: .cursor, subProviderID: .cursor, defaultForTool: false))
        XCTAssertEqual(grokBot.displayName, "Grok Bot")
        XCTAssertEqual(grokBot.mark, .brand(.grokBot))
        XCTAssertEqual(ProviderCatalog.harnesses(ledgerClassifiedUnder: .cursor).map(\.id), [.cursor, .grokBot])
        XCTAssertEqual(ProviderCatalog.harnesses(ledgerClassifiedUnder: .grokBot), [])
        XCTAssertEqual(ProviderCatalog.ledgerDefaultHarness(for: .cursor)?.id, .cursor)
        // Every harness on one ledger tool shares that tool's SubProvider, so
        // a per-tool total and a per-SubProvider total agree.
        let byTool = Dictionary(grouping: ProviderCatalog.harnesses.filter { $0.ledgerClassification.subProviderID != nil },
                                by: \.ledgerTool)
        for (tool, harnesses) in byTool {
            XCTAssertEqual(Set(harnesses.compactMap(\.ledgerClassification.subProviderID)).count, 1, tool.rawValue)
        }
    }

    func testTheNoQuotaLedgerToolHasNoSubProvider() {
        for harness in ProviderCatalog.harnesses {
            let classification = harness.ledgerClassification
            XCTAssertEqual(classification.subProviderID == nil, classification.tool == .noQuotaHarness,
                           "\(harness.id.rawValue): a SubProvider exactly when a quota tool")
        }
    }

    /// The catalogue's classification is the session library bridge's
    /// answer, harness for harness.
    func testLedgerClassificationsEqualTheHarnessLedgerTool() {
        for harness in Harness.allCases {
            guard let entry = ProviderCatalog.harness(for: harness) else {
                XCTFail("no catalogue entry for \(harness.rawValue)"); continue
            }
            XCTAssertEqual(entry.ledgerClassification.tool, harness.ledgerTool, harness.rawValue)
            XCTAssertEqual(entry.ledgerTool, harness.ledgerTool, harness.rawValue)
            XCTAssertEqual(entry.ledgerClassification.subProviderID == nil ? nil : entry.ledgerClassification.tool,
                           harness.quotaTool, harness.rawValue)
            XCTAssertEqual(entry.ledgerClassification.subProviderID != nil, harness.hasQuota, harness.rawValue)
        }
    }

    /// The ledger tool is held, not read from the SubProvider's sources, so
    /// their order is irrelevant — and a SubProvider read from two adapters
    /// can be referenced at all.
    func testReorderingASubProvidersSourcesChangesNoClassification() throws {
        for harness in ProviderCatalog.harnesses {
            guard let subProvider = harness.ledgerSubProvider else { continue }
            let classification = harness.ledgerClassification
            XCTAssertTrue(classification.isConsistent(withSubProvider: subProvider.id,
                                                      sources: subProvider.quotaSources.reversed()),
                          harness.id.rawValue)
            XCTAssertEqual(harness.ledgerTool, classification.tool, harness.id.rawValue)
        }
        let hunyuan = try XCTUnwrap(ProviderCatalog.subProvider(.hunyuan))
        XCTAssertEqual(hunyuan.quotaSources.count, 2)
        for source in hunyuan.quotaSources {
            let classification = LedgerClassification(tool: source.tool, subProviderID: .hunyuan, defaultForTool: false)
            XCTAssertTrue(classification.isConsistent(with: hunyuan), source.tool.rawValue)
            XCTAssertTrue(classification.isConsistent(withSubProvider: .hunyuan, sources: hunyuan.quotaSources.reversed()),
                          source.tool.rawValue)
        }
        XCTAssertFalse(LedgerClassification(tool: .claude, subProviderID: .hunyuan, defaultForTool: false)
            .isConsistent(with: hunyuan))
    }

    // MARK: - Mark identifiers

    /// Marks that depict a company and are worn only by that company's sole
    /// SubProvider. Each is a reading of the artwork (its provenance comment
    /// or `<title>`), so it is pinned here rather than inferred.
    private let companyMarksWornBySoleSubProvider: Set<BrandMarkID> = [.iflytek, .vercel, .zhipu]

    /// The mark rule: a mark's id is the id of the entity it stands for — a
    /// company, product, SubProvider or pool that wears it, a harness when
    /// only harnesses wear it, or (pinned above) the company whose only
    /// SubProvider wears it. Never an asset name, adapter name or compound.
    func testAMarksIDIsTheIDOfTheEntityItStandsFor() {
        for mark in ProviderCatalog.marks {
            let id = mark.id.rawValue
            let companies = ProviderCatalog.companies.filter { $0.markID == mark.id }.map(\.id.rawValue)
            let products = ProviderCatalog.products.filter { $0.markID == mark.id }.map(\.id.rawValue)
            let subProviders = ProviderCatalog.subProviders.filter { $0.markID == mark.id }
            let pools = ProviderCatalog.pools.filter { $0.markID == mark.id }.map(\.id.rawValue)
            let harnesses = ProviderCatalog.harnesses.filter { $0.markID == mark.id }.map(\.id.rawValue)
            let nonHarness = companies + products + subProviders.map(\.id.rawValue) + pools
            XCTAssertFalse(nonHarness.isEmpty && harnesses.isEmpty, "\(id) is worn by nothing")

            if companyMarksWornBySoleSubProvider.contains(mark.id) {
                let owner = subProviders.first {
                    $0.companyID.rawValue == id && ProviderCatalog.subProviders(ofCompany: $0.companyID).count == 1
                }
                XCTAssertNotNil(owner, "\(id) must be the company of the only SubProvider that wears it")
                XCTAssertNotNil(ProviderCatalog.company(CompanyID(rawValue: id)), id)
                continue
            }
            let candidates = nonHarness.isEmpty ? harnesses : nonHarness
            XCTAssertTrue(candidates.contains(id),
                          "\(id) (\(mark.resourceName)) is not the id of an entity that wears it: \(candidates)")
        }
    }

    // MARK: - Relation indexes

    /// The indexed relations answer exactly what a scan of the tables does.
    func testRelationLookupsEqualAScanOfTheTables() {
        for company in ProviderCatalog.companies {
            XCTAssertEqual(ProviderCatalog.products(ofCompany: company.id),
                           ProviderCatalog.products.filter { $0.companyID == company.id })
            XCTAssertEqual(ProviderCatalog.subProviders(ofCompany: company.id),
                           ProviderCatalog.subProviders.filter { $0.companyID == company.id })
            XCTAssertEqual(ProviderCatalog.harnesses(ofCompany: company.id),
                           ProviderCatalog.harnesses.filter { $0.companyID == company.id })
        }
        for product in ProviderCatalog.products {
            XCTAssertEqual(ProviderCatalog.subProviders(ofProduct: product.id),
                           ProviderCatalog.subProviders.filter { $0.productID == product.id })
        }
        for subProvider in ProviderCatalog.subProviders {
            XCTAssertEqual(ProviderCatalog.harnesses(ledgerClassifiedUnder: subProvider.id),
                           ProviderCatalog.harnesses.filter { $0.ledgerClassification.subProviderID == subProvider.id })
        }
        for tool in ToolType.allCases {
            XCTAssertEqual(ProviderCatalog.ledgerDefaultHarness(for: tool),
                           ProviderCatalog.harnesses.first {
                               $0.ledgerClassification.defaultForTool && $0.ledgerClassification.tool == tool
                           })
        }
        XCTAssertEqual(ProviderCatalog.noQuotaLabelCandidateFamilies, ProviderCatalog.priceFamilies.filter(\.isNoQuotaLabelCandidate))
        XCTAssertEqual(ProviderCatalog.products(ofCompany: CompanyID(rawValue: "not-a-company")), [])
        XCTAssertEqual(ProviderCatalog.harnesses(ledgerClassifiedUnder: SubProviderID(rawValue: "not-one")), [])
    }

    // MARK: - Companies

    func testCompanyNamesAndMembershipAgreeWithTheQuotaAxis() {
        for tool in ToolType.quotaProviderCases {
            let company = ProviderCatalog.quotaIdentity(tool: tool, bucketID: nil)?.company
            XCTAssertEqual(company?.name, tool.vendorName, tool.rawValue)
            if company?.quotaPlacement == .dedicated {
                XCTAssertEqual(company?.quotaRepresentativeTool, tool.coreProviderRepresentative, tool.rawValue)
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
        XCTAssertEqual(ProviderCatalog.companies.filter { $0.quotaPlacement == .misc }.map(\.id), seen)
    }

    func testEveryCoreCompanyHasAMarkOrSaysWhyItBorrowsOne() {
        for company in ProviderCatalog.companies where company.quotaPlacement == .dedicated {
            XCTAssertNotNil(company.quotaRepresentativeTool, company.name)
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

    /// An iPhone screen draws every kind of subject from the entity itself,
    /// and any id from the lookup, without reaching through a child.
    func testEveryEntityAndEveryMarkIDGivesTheFullAppleMark() {
        for mark in ProviderCatalog.marks {
            guard let resolved = ProviderCatalog.providerMark(mark.id) else {
                XCTFail("\(mark.id.rawValue) has no ProviderMark"); continue
            }
            XCTAssertEqual(resolved.markID, mark.id)
            XCTAssertEqual(resolved.resourceName, mark.resourceName)
        }
        XCTAssertNil(ProviderCatalog.providerMark(BrandMarkID(rawValue: "not-a-mark")))
        for mark in BrandMark.allCases {
            XCTAssertEqual(ProviderCatalog.providerMark(mark.id), .brand(mark))
        }
        XCTAssertEqual(ProviderCatalog.providerMark(.chatGPT), .tool(.codex), "the first tool that wears it")

        for company in ProviderCatalog.companies {
            XCTAssertEqual(company.mark?.markID, company.markID, company.name)
        }
        for product in ProviderCatalog.products {
            XCTAssertEqual(product.mark.markID, product.markID, product.name)
        }
        for subProvider in ProviderCatalog.subProviders {
            XCTAssertEqual(subProvider.mark.markID, subProvider.markID, subProvider.name)
            if let brandMark = subProvider.brandMark { XCTAssertEqual(subProvider.mark, .brand(brandMark)) }
        }
        for harness in ProviderCatalog.harnesses {
            XCTAssertEqual(harness.mark.markID, harness.markID, harness.displayName)
        }
        for pool in ProviderCatalog.pools {
            XCTAssertEqual(pool.mark, .brand(pool.brandMark))
            XCTAssertEqual(pool.mark.markID, pool.markID)
        }
        XCTAssertEqual(ProviderCatalog.product(.chatGPT)?.mark.resourceName, "ProviderIcon-codex")
        XCTAssertEqual(ProviderCatalog.subProvider(.grokBot)?.mark, .brand(.grokBot))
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
            XCTAssertEqual(entry?.pricingTool, family.tool, family.rawValue)
        }
    }

    /// The tables a no-quota label can select are exactly the catalogue's
    /// label-candidate families: a family the pricer cannot name, or the
    /// reverse, would silently drop labels.
    func testNoQuotaCandidateTablesAreTheLabelCandidateFamilies() {
        XCTAssertEqual(Set(ProviderCatalog.noQuotaLabelCandidateFamilies.map(\.id.rawValue)),
                       Set(CostUsagePricing.NoQuotaPriceTable.allCases.map(\.rawValue)))
    }

    /// Candidate-table selection, tested directly: every positive case must
    /// select its table and model id, so a broken selector cannot pass by
    /// returning `nil`. Whether the table then has a price is the price
    /// data's business, not this one's.
    func testNoQuotaLabelsSelectTheirCandidateTable() {
        let cases: [(label: String, table: String?, model: String?)] = [
            // Provider aliases.
            ("anthropic/claude-sonnet-4-5", "claude", "claude-sonnet-4-5"),
            ("openai/gpt-5", "codex", "gpt-5"),
            ("google/gemini-2.5-pro", "gemini", "gemini-2.5-pro"),
            ("vertexai/gemini-2.5-flash", "gemini", "gemini-2.5-flash"),
            ("xai/grok-4", "grok", "grok-4"),
            ("x-ai/grok-4", "grok", "grok-4"),
            ("meta/muse-spark", "muse", "muse-spark"),
            ("meta-llama/llama-4-maverick", "muse", "llama-4-maverick"),
            ("mistralai/mistral-medium-3", "mistral", "mistral-medium-3"),
            ("mistral/devstral-medium", "mistral", "devstral-medium"),
            // Bare model ids, by a plain prefix test.
            ("claude-sonnet-4-5", "claude", "claude-sonnet-4-5"),
            ("gpt-5", "codex", "gpt-5"),
            ("gpt-oss-120b", "codex", "gpt-oss-120b"),
            ("o3-mini", "codex", "o3-mini"),
            ("o4-mini", "codex", "o4-mini"),
            ("codex-mini-latest", "codex", "codex-mini-latest"),
            ("gemini-2.5-pro", "gemini", "gemini-2.5-pro"),
            ("grok-4", "grok", "grok-4"),
            ("grok-bot-1", "grok", "grok-bot-1"),
            ("mistral-large-latest", "mistral", "mistral-large-latest"),
            ("devstral-small-2505", "mistral", "devstral-small-2505"),
            ("codestral-latest", "mistral", "codestral-latest"),
            ("magistral-medium", "mistral", "magistral-medium"),
            ("ministral-8b", "mistral", "ministral-8b"),
            // An alias wins over the model id's own prefix.
            ("openai/claude-sonnet-4-5", "codex", "claude-sonnet-4-5"),
            ("anthropic/gpt-5", "claude", "gpt-5"),
            // Gateways are peeled off, at most four hops.
            ("openrouter/anthropic/claude-sonnet-4-5", "claude", "claude-sonnet-4-5"),
            ("openrouter/gpt-5", "codex", "gpt-5"),
            ("my-proxy/openrouter/xai/grok-4", "grok", "grok-4"),
            ("a/b/c/claude-sonnet-4-5", "claude", "claude-sonnet-4-5"),
            ("a/b/c/d/claude-sonnet-4-5", nil, nil),
            // Normalised input.
            ("  Anthropic/Claude-Sonnet-4-5 ", "claude", "claude-sonnet-4-5"),
            // Unpriced providers stop, even behind a gateway.
            ("deepseek/deepseek-chat", nil, nil),
            ("moonshotai/kimi-k2", nil, nil),
            ("openrouter/deepseek/deepseek-chat", nil, nil),
            // No candidate.
            ("o1-preview", nil, nil),
            ("cursor-small", nil, nil),
            ("ollama/llama3", nil, nil),
            ("muse-spark", nil, nil),
            ("anthropic/", nil, nil),
            ("", nil, nil),
        ]
        for (label, table, model) in cases {
            let candidate = CostUsagePricing.noQuotaPriceCandidate(for: label)
            XCTAssertEqual(candidate?.table.rawValue, table, "table for \(label)")
            XCTAssertEqual(candidate?.modelID, model, "model id for \(label)")
        }
    }

    /// The pricer prices exactly from the candidate table: a label whose
    /// candidate the built-in data lists resolves to that table's case.
    func testNoQuotaHarnessPricingFollowsItsCandidate() {
        let data = PricingResolver.builtIn
        let claude = CostUsagePricing.noQuotaHarnessPricing(for: "anthropic/claude-sonnet-4-5", dataSet: data)
        let codex = CostUsagePricing.noQuotaHarnessPricing(for: "openai/gpt-5", dataSet: data)
        guard case .claude? = claude else { return XCTFail("claude-sonnet-4-5 did not price from Claude's table") }
        guard case .codex? = codex else { return XCTFail("gpt-5 did not price from Codex's table") }
        XCTAssertNil(CostUsagePricing.noQuotaHarnessPricing(for: "deepseek/deepseek-chat", dataSet: data))
        XCTAssertNil(CostUsagePricing.noQuotaHarnessPricing(for: "cursor-small", dataSet: data))
    }
}

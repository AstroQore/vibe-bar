import XCTest
@testable import VibeBarCore

/// `docs/contracts/provider-catalog-v1.json` and `docs/provider-catalog.md`
/// are rendered from `ProviderCatalog` by `ProviderCatalogDocument`. This
/// regenerates both and fails when the committed copies differ, so the files a
/// second client and a reader rely on cannot drift from the tables the app
/// runs on — nor from the mark files their digests describe.
/// `quota-naming-v1.json`'s hierarchy is generated from the JSON in turn
/// (`QuotaNamingContractTests`).
///
/// Regenerate with:
///
///     VIBEBAR_WRITE_PROVIDER_CATALOG=1 swift test --filter ProviderCatalogContractTests
final class ProviderCatalogContractTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private var contractURL: URL {
        repositoryRoot.appendingPathComponent("docs/contracts/provider-catalog-v1.json")
    }

    private var markdownURL: URL {
        repositoryRoot.appendingPathComponent("docs/provider-catalog.md")
    }

    private var iconsURL: URL {
        repositoryRoot.appendingPathComponent("Resources/ProviderIcons")
    }

    private var writes: Bool {
        ProcessInfo.processInfo.environment["VIBEBAR_WRITE_PROVIDER_CATALOG"] == "1"
    }

    func testContractIsWhatTheCatalogueSays() throws {
        let generated = try ProviderCatalogDocument.contractJSON(markAssetsDirectory: iconsURL)
        if writes { try generated.write(to: contractURL) }
        let committed = try Data(contentsOf: contractURL)
        XCTAssertEqual(
            String(decoding: generated, as: UTF8.self),
            String(decoding: committed, as: UTF8.self),
            "provider-catalog-v1.json is stale; run VIBEBAR_WRITE_PROVIDER_CATALOG=1 swift test --filter ProviderCatalogContractTests"
        )
    }

    func testDocumentIsWhatTheCatalogueSays() throws {
        let generated = ProviderCatalogDocument.markdown()
        if writes { try Data(generated.utf8).write(to: markdownURL) }
        let committed = try String(contentsOf: markdownURL, encoding: .utf8)
        XCTAssertEqual(
            generated, committed,
            "docs/provider-catalog.md is stale; run VIBEBAR_WRITE_PROVIDER_CATALOG=1 swift test --filter ProviderCatalogContractTests"
        )
    }

    func testOutputIsDeterministic() throws {
        XCTAssertEqual(try ProviderCatalogDocument.contractJSON(markAssetsDirectory: iconsURL),
                       try ProviderCatalogDocument.contractJSON(markAssetsDirectory: iconsURL))
        XCTAssertEqual(ProviderCatalogDocument.markdown(), ProviderCatalogDocument.markdown())
    }

    /// The parts a second implementation reads, asserted from the file rather
    /// than from the encoder, so a wrong encoder cannot agree with itself.
    func testTheContractKeepsTheAxesApartAndItsReferencesWhole() throws {
        let text = try String(contentsOf: contractURL, encoding: .utf8)
        let document = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        )
        XCTAssertEqual(document["schema"] as? String, "provider-catalog-v1")
        XCTAssertEqual(document["schemaVersion"] as? String, ProviderCatalogDocument.schemaVersion)

        func rows(_ key: String) throws -> [[String: Any]] {
            try XCTUnwrap(document[key] as? [[String: Any]], key)
        }
        func ids(_ key: String) throws -> Set<String> {
            Set(try rows(key).compactMap { $0["id"] as? String })
        }
        let companies = try ids("companies")
        let products = try ids("products")
        let subProviders = try rows("subProviders")
        let subProviderIDs = try ids("subProviders")
        let harnesses = try rows("harnesses")
        let markIDs = try ids("marks")

        XCTAssertEqual(Set(harnesses.compactMap { $0["id"] as? String }), Set(Harness.allCases.map(\.rawValue)))
        for subProvider in subProviders {
            XCTAssertTrue(companies.contains(subProvider["companyID"] as? String ?? ""))
            if let product = subProvider["productID"] as? String { XCTAssertTrue(products.contains(product)) }
            XCTAssertTrue(markIDs.contains(subProvider["markID"] as? String ?? ""))
            XCTAssertNil(subProvider["ledgerClassification"], "a SubProvider is not a harness")
        }
        for harness in harnesses {
            XCTAssertNil(harness["quotaSources"], "a harness has no quota sources: it is not a SubProvider")
            XCTAssertTrue(companies.contains(harness["companyID"] as? String ?? ""))
            XCTAssertNil(harness["makerID"], "the catalogue states no maker")
            let ledger = try XCTUnwrap(harness["ledgerClassification"] as? [String: Any])
            let tool = ledger["tool"] as? String ?? ""
            XCTAssertNotNil(ToolType(rawValue: tool), "the ledger tool is one ToolType")
            XCTAssertNotNil(ledger["defaultForTool"] as? Bool, "defaultForTool sits inside the classification")
            if let subProvider = ledger["subProviderID"] as? String {
                XCTAssertTrue(subProviderIDs.contains(subProvider))
                let row = try XCTUnwrap(subProviders.first { $0["id"] as? String == subProvider })
                let tools = (row["quotaSources"] as? [[String: Any]] ?? []).compactMap { $0["tool"] as? String }
                XCTAssertTrue(tools.contains(tool), "\(subProvider) has no \(tool) source")
            } else {
                XCTAssertEqual(tool, ToolType.noQuotaHarness.rawValue)
            }
            if let mark = harness["markID"] as? String { XCTAssertTrue(markIDs.contains(mark)) }
        }
        for company in try rows("companies") {
            XCTAssertTrue(["dedicated", "misc", "none"].contains(company["quotaPlacement"] as? String ?? ""))
        }
        for family in try rows("priceFamilies") {
            XCTAssertNotNil(family["noQuotaModelIDPrefixes"] as? [String])
            XCTAssertNotNil(family["noQuotaProviderAliases"] as? [String])
            XCTAssertNotNil(ToolType(rawValue: family["pricingTool"] as? String ?? ""))
        }
        for pool in try rows("pools") {
            XCTAssertNil(pool["members"], "pool membership is a runtime decision")
            XCTAssertTrue(markIDs.contains(pool["markID"] as? String ?? ""))
        }

        let grokBot = try XCTUnwrap(subProviders.first { $0["id"] as? String == "grok-bot" })
        let source = try XCTUnwrap((grokBot["quotaSources"] as? [[String: Any]])?.first)
        let buckets = try XCTUnwrap(source["buckets"] as? [String: Any])
        XCTAssertEqual(source["tool"] as? String, "cursor")
        XCTAssertEqual(buckets["kind"] as? String, "only")
        XCTAssertEqual(buckets["ids"] as? [String], ["grok_bot_weekly"])
        XCTAssertEqual(source["grouping"] as? String, "ungrouped")
        XCTAssertEqual(grokBot["name"] as? String, ToolType.cursor.quotaSubProviderName(bucketID: "grok_bot_weekly"))

        let assets = try rows("markAssets")
        let resourceFiles = Set(try rows("marks").compactMap { ($0["resourceName"] as? String).map { "\($0).svg" } })
        XCTAssertEqual(Set(assets.compactMap { $0["file"] as? String }), resourceFiles)
        for asset in assets {
            let digest = asset["sha256"] as? String ?? ""
            XCTAssertEqual(digest.count, 64)
            XCTAssertTrue(digest.allSatisfy { "0123456789abcdef".contains($0) })
        }
    }

    /// Apple-only presentation stays in the Swift API.
    func testTheContractCarriesNoAppleOnlyDetails() throws {
        let text = try String(contentsOf: contractURL, encoding: .utf8)
        for key in ["drawScale", "fallbackSymbol", "accentTool", "placeholderSymbol", "brandTool"] {
            XCTAssertFalse(text.contains("\"\(key)\""), "\(key) is Apple-client presentation")
        }
    }
}

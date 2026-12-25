import AppKit
import XCTest
import VibeBarCore

final class ProviderIconResourcesTests: XCTestCase {
    func testProviderIconSVGsExistAndLoad() throws {
        let root = try repoRoot()
        let resources = root
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("ProviderIcons", isDirectory: true)

        let slugs = [
            "codex",
            "claude",
            "alibaba",
            "gemini",
            "antigravity",
            "copilot",
            "zai",
            "minimax",
            "kimi",
            "cursor",
            "mimo",
            "iflytek",
            "tencentHunyuan",
            "volcengine",
            "vercel",
            "opencodego",
            "kilo",
            "kiro",
            "ollama",
            "openrouter",
            "muse",
            "museagent",
            // Brand marks that are not a tool's own — see `BrandMark`.
            "spacexai",
            "googleai",
            "anthropic",
            "grokbot",
            "xsubscription",
            "metaai",
            "codex-session"
        ]

        for slug in slugs {
            let url = resources.appendingPathComponent("ProviderIcon-\(slug).svg")
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: url.path),
                "Missing SVG for \(slug)"
            )
            XCTAssertNotNil(NSImage(contentsOf: url), "Could not load SVG for \(slug)")
        }
    }

    func testMiscProviderTemplateArtwork() throws {
        let directory = try repoRoot().appendingPathComponent("Resources/ProviderIcons")
        var owners: [String: (BrandMarkID, String)] = [:]
        for tool in ToolType.miscPageProviders {
            let id = try XCTUnwrap(tool.markID, tool.rawValue)
            let name = try XCTUnwrap(tool.markResourceName, tool.rawValue)
            XCTAssertEqual(tool.markDrawScale, 1, name)
            let variants = tool == .tencentTokenPlan ? TencentTokenPlanVariant.allCases.map(\.iconResourceName) : []
            for resource in [name] + variants {
                let artwork = try templateArtwork(in: directory, name: resource)
                // Only plans of one brand may reuse its artwork.
                if let previous = owners.updateValue((id, resource), forKey: artwork) {
                    XCTAssertEqual(previous.0, id, resource)
                    XCTAssertEqual(previous.1, resource)
                }
            }
        }
    }

    func testTencentEditionArtworkFollowsSettingsAndBucketIDs() {
        var instance = MiscProviderInstance.defaultInstance(for: .tencentTokenPlan)
        XCTAssertEqual(instance.tokenPlanVariant, .generic)
        instance.displayName = "Generic"
        instance.settings.region = "hy"
        XCTAssertEqual(instance.tokenPlanVariant, .hunyuan)
        XCTAssertNil(MiscProviderInstance.defaultInstance(for: .tencentHunyuan).tokenPlanVariant)
        XCTAssertNil(TencentTokenPlanVariant.from(bucketID: "other.generic.x"))
        for variant in TencentTokenPlanVariant.allCases {
            XCTAssertEqual(TencentTokenPlanVariant.from(bucketID: "tencentTokenPlan.\(variant.rawValue).x"), variant)
        }
    }

    private func templateArtwork(in directory: URL, name: String) throws -> String {
        let url = directory.appendingPathComponent(name + ".svg")
        let svg = try String(contentsOf: url, encoding: .utf8)
        let header = String(svg.prefix { !$0.isNewline })
        XCTAssertTrue(header.hasPrefix("<!-- Source: ") && header.hasSuffix("-->"), name)
        XCTAssertTrue(header.contains("retrieved ") || header.contains("created "), name)
        XCTAssertNotNil(NSImage(contentsOf: url), name)

        let root = try XCTUnwrap(try XMLDocument(xmlString: svg).rootElement(), name)
        XCTAssertEqual(root.localName, "svg", name)
        XCTAssertEqual(root.attribute(forName: "viewBox")?.stringValue, "0 0 24 24", name)
        let elements = try root.nodes(forXPath: "descendant-or-self::*")
        XCTAssertGreaterThan(elements.count, 1, name)
        for element in elements {
            XCTAssertTrue(["svg", "path", "circle", "rect"].contains(element.localName ?? ""), name)
            for attribute in (element as? XMLElement)?.attributes ?? [] {
                XCTAssertFalse(["style", "class", "href", "opacity", "fill-opacity"]
                    .contains(attribute.localName ?? ""), name)
            }
        }
        return root.xmlString
    }

    private func repoRoot() throws -> URL {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<12 {
            let candidate = dir.appendingPathComponent("Package.swift")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return dir
            }
            dir.deleteLastPathComponent()
        }
        throw NSError(
            domain: "ProviderIconResourcesTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Could not locate repo root from \(#filePath)"]
        )
    }
}

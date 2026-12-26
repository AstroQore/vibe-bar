import AppKit
import XCTest
@testable import VibeBarCore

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

    /// A badge's fractional size used to leave a faint square of tint around
    /// every misc mark, which are drawn edge to edge. Wherever the artwork is
    /// clear, the tinted glyph has to be clear too.
    @MainActor
    func testTintedMarksLeaveNoFrame() throws {
        let directory = try repoRoot().appendingPathComponent("Resources/ProviderIcons")
        for side in [17, 22, 22.1, 20.4] as [CGFloat] {
            let size = NSSize(width: side, height: side)
            for tool in ToolType.miscPageProviders {
                let name = try XCTUnwrap(tool.markResourceName, tool.rawValue)
                let source = try XCTUnwrap(NSImage(contentsOf: directory.appendingPathComponent(name + ".svg")), name)
                source.size = size
                let tinted = BrandGlyphRenderer.tinted(source, in: NSRect(origin: .zero, size: size), size: size, tint: .black)
                let plain = NSImage(size: size)
                plain.lockFocus()
                source.draw(in: NSRect(origin: .zero, size: size))
                plain.unlockFocus()
                XCTAssertEqual(try edgeCoverage(tinted), try edgeCoverage(plain), accuracy: 0.05, "\(name) at \(side)")
            }
        }
    }

    /// Summed opacity of the outermost pixels.
    private func edgeCoverage(_ image: NSImage) throws -> Double {
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        let (right, top) = (bitmap.pixelsWide - 1, bitmap.pixelsHigh - 1)
        let edge = (0...right).flatMap { [($0, 0), ($0, top)] } + (0...top).flatMap { [(0, $0), (right, $0)] }
        return edge.reduce(0) { $0 + Double(bitmap.colorAt(x: $1.0, y: $1.1)?.alphaComponent ?? 0) }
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

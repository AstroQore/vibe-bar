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

    /// Every mark, at the sizes the app draws, on 1x and 2x pixels: the
    /// outermost ring of a tinted glyph holds nothing the artwork itself does
    /// not put there. A tint step that fills first leaves a faint line along
    /// the top and right of each misc mark at the fractional sizes.
    func testTintedMarksLeaveNoFrame() throws {
        let directory = try repoRoot().appendingPathComponent("Resources/ProviderIcons")
        var marks: [String: CGFloat] = [:]
        for tool in ToolType.allCases {
            if let name = tool.markResourceName { marks[name] = CGFloat(tool.markDrawScale) }
        }
        for mark in BrandMark.allCases { marks[mark.resourceName] = CGFloat(mark.drawScale) }
        for variant in TencentTokenPlanVariant.allCases { marks[variant.iconResourceName] = 1 }
        XCTAssertGreaterThan(marks.count, 30)

        for (name, overscan) in marks {
            for side in [11, 12, 13, 15, 16, 17, 18, 18.7, 20, 20.4, 22, 22.1, 24] as [CGFloat] {
                let source = try XCTUnwrap(NSImage(contentsOf: directory.appendingPathComponent(name + ".svg")), name)
                let canvas = NSRect(x: 0, y: 0, width: side, height: side)
                source.size = canvas.size
                let inset = side * (1 - overscan) / 2
                let rect = canvas.insetBy(dx: inset, dy: inset)
                for scale in [1, 2] as [CGFloat] {
                    let artwork = try edgeAlpha(canvas, scale: scale) { _ in
                        source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
                    }
                    for tint in [NSColor.black, .white] {
                        let glyph = try edgeAlpha(canvas, scale: scale) { context in
                            BrandGlyphCompositor.draw(in: context, canvas: canvas, tint: tint.cgColor) {
                                source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
                            }
                        }
                        let excess = zip(glyph, artwork).map { $0 - $1 }.max() ?? 0
                        XCTAssertLessThanOrEqual(excess, 1.5 / 255, "\(name) at \(side) pt, \(scale)x")
                    }
                }
            }
        }
    }

    /// Opacity of the outermost pixels of what `draw` puts on a clear canvas,
    /// whose bitmap covers a fractional size as a backing store does.
    private func edgeAlpha(_ canvas: NSRect, scale: CGFloat, draw: (CGContext) -> Void) throws -> [Double] {
        let pixels = Int((canvas.width * scale).rounded(.up))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = NSSize(width: CGFloat(pixels) / scale, height: CGFloat(pixels) / scale)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.current = context
        draw(context.cgContext)
        let last = pixels - 1
        let edge = (0...last).flatMap { [($0, 0), ($0, last), (0, $0), (last, $0)] }
        return edge.map { Double(bitmap.colorAt(x: $0.0, y: $0.1)?.alphaComponent ?? 0) }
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

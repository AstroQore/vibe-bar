import XCTest
@testable import VibeBarCore

/// The menu-bar mark is drawn from constants; the design sources are SVGs.
/// These tests keep the two from drifting apart and pin the pixel-grid rule.
final class VibeBarMenuGlyphTests: XCTestCase {
    private func designSVG(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = root.appendingPathComponent("design/app-icon/Cadence/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func bars(in svg: String) throws -> [VibeBarMenuGlyph.Bar] {
        let pattern = #"<rect x="([\d.]+)" y="([\d.]+)" width="([\d.]+)" height="([\d.]+)" rx="([\d.]+)"/>"#
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(svg.startIndex..., in: svg)
        return regex.matches(in: svg, range: range).map { match in
            let value: (Int) -> Double = { index in
                Double(svg[Range(match.range(at: index), in: svg)!])!
            }
            return VibeBarMenuGlyph.Bar(
                x: value(1), y: value(2), width: value(3), height: value(4), cornerRadius: value(5)
            )
        }
    }

    func testConstantsMatchTheDesignSources() throws {
        XCTAssertEqual(try bars(in: designSVG("Menu16Template.svg")), VibeBarMenuGlyph.menu16.bars)
        XCTAssertEqual(try bars(in: designSVG("Menu18Template.svg")), VibeBarMenuGlyph.menu18.bars)
        XCTAssertTrue(try designSVG("Menu16Template.svg").contains(#"viewBox="0 0 16 16""#))
        XCTAssertTrue(try designSVG("Menu18Template.svg").contains(#"viewBox="0 0 18 18""#))
    }

    func testEveryStraightEdgeSitsOnAWholePoint() {
        for artwork in [VibeBarMenuGlyph.menu16, VibeBarMenuGlyph.menu18] {
            XCTAssertEqual(artwork.bars.count, 5)
            for bar in artwork.bars {
                for edge in [bar.x, bar.y, bar.x + bar.width, bar.y + bar.height] {
                    XCTAssertEqual(edge, edge.rounded(), "\(bar) in the \(artwork.canvas)pt drawing")
                }
                XCTAssertGreaterThanOrEqual(bar.x, 0)
                XCTAssertGreaterThanOrEqual(bar.y, 0)
                XCTAssertLessThanOrEqual(bar.x + bar.width, artwork.canvas)
                XCTAssertLessThanOrEqual(bar.y + bar.height, artwork.canvas)
            }
        }
    }

    func testNativeSizesUseTheirOwnDrawingUnscaled() {
        let at16 = VibeBarMenuGlyph.placement(side: 16)
        XCTAssertEqual(at16.artwork, VibeBarMenuGlyph.menu16)
        XCTAssertEqual(at16.scale, 1)
        XCTAssertEqual(at16.offset, 0)

        let at18 = VibeBarMenuGlyph.placement(side: 18)
        XCTAssertEqual(at18.artwork, VibeBarMenuGlyph.menu18)
        XCTAssertEqual(at18.scale, 1)
        XCTAssertEqual(at18.offset, 0)
    }

    func testInBetweenSizesStayOnTheGrid() {
        let at17 = VibeBarMenuGlyph.placement(side: 17)
        XCTAssertEqual(at17.artwork, VibeBarMenuGlyph.menu16)
        XCTAssertEqual(at17.scale, 1)
        XCTAssertEqual(at17.offset, 0)

        let at19 = VibeBarMenuGlyph.placement(side: 19)
        XCTAssertEqual(at19.artwork, VibeBarMenuGlyph.menu18)
        XCTAssertEqual(at19.scale, 1)
    }

    func testOtherSizesScaleTheNearerDrawingToFill() {
        let small = VibeBarMenuGlyph.placement(side: 12)
        XCTAssertEqual(small.artwork, VibeBarMenuGlyph.menu16)
        XCTAssertEqual(small.scale, 0.75, accuracy: 0.0001)

        let large = VibeBarMenuGlyph.placement(side: 24)
        XCTAssertEqual(large.artwork, VibeBarMenuGlyph.menu18)
        XCTAssertEqual(large.scale, 24.0 / 18.0, accuracy: 0.0001)
    }

    // MARK: - Pixel snapping

    func testNativeSizesDrawTheExistingDrawingsExactly() {
        for scale in [1.0, 2.0, 3.0] {
            XCTAssertEqual(VibeBarMenuGlyph.bars(side: 16, backingScale: scale), VibeBarMenuGlyph.menu16.bars)
            XCTAssertEqual(VibeBarMenuGlyph.bars(side: 18, backingScale: scale), VibeBarMenuGlyph.menu18.bars)
        }
    }

    func testScaledSizesSnapToThePixelGrid() {
        for side in [10.0, 12.0, 14.0, 20.0] {
            for scale in [1.0, 2.0] {
                let label = "\(side)pt at \(scale)x"
                let artwork = VibeBarMenuGlyph.placement(side: side).artwork
                let bars = VibeBarMenuGlyph.bars(side: side, backingScale: scale)
                XCTAssertEqual(bars.count, artwork.bars.count, label)

                // Every straight edge on a whole pixel.
                let px = bars.map { bar in
                    (left: bar.x * scale, top: bar.y * scale,
                     right: (bar.x + bar.width) * scale, bottom: (bar.y + bar.height) * scale)
                }
                for edges in px {
                    for edge in [edges.left, edges.top, edges.right, edges.bottom] {
                        XCTAssertEqual(edge, edge.rounded(), accuracy: 1e-9, label)
                    }
                    // At least one pixel wide and tall, inside the slot.
                    XCTAssertGreaterThanOrEqual(edges.right - edges.left, 1, label)
                    XCTAssertGreaterThanOrEqual(edges.bottom - edges.top, 1, label)
                    XCTAssertGreaterThanOrEqual(edges.left, 0, label)
                    XCTAssertGreaterThanOrEqual(edges.top, 0, label)
                    XCTAssertLessThanOrEqual(edges.right, side * scale + 1e-9, label)
                    XCTAssertLessThanOrEqual(edges.bottom, side * scale + 1e-9, label)
                }

                // Order kept, every gap at least one pixel.
                for index in px.indices.dropFirst() {
                    XCTAssertGreaterThanOrEqual(px[index].left - px[index - 1].right, 1, label)
                }

                // Relative heights kept: a taller bar is never shorter, equal
                // bars stay equal.
                for i in bars.indices {
                    for j in bars.indices {
                        let a = artwork.bars[i].height, b = artwork.bars[j].height
                        if a == b {
                            XCTAssertEqual(bars[i].height, bars[j].height, label)
                        } else if a > b {
                            XCTAssertGreaterThan(bars[i].height, bars[j].height, label)
                        }
                    }
                }

                // Round caps.
                for bar in bars {
                    XCTAssertEqual(bar.cornerRadius, min(bar.width, bar.height) / 2, accuracy: 1e-9, label)
                }
            }
        }
    }

    func testTenPointSlotAtTwoXDoesNotStraddlePixels() {
        // The case that motivated snapping: 2-point bars scaled to 1.25
        // points would be 2.5 pixels wide at 2x.
        let bars = VibeBarMenuGlyph.bars(side: 10, backingScale: 2)
        for bar in bars {
            XCTAssertEqual(bar.width * 2, (bar.width * 2).rounded(), accuracy: 1e-9)
            XCTAssertNotEqual(bar.width, 1.25)
        }
    }
}

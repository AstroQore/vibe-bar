import Foundation

/// Vibe Bar's own mark in the menu bar: "Cadence", five rounded bars of
/// uneven height — the menu-bar counterpart of the app icon.
///
/// The geometry is the two hand-fitted template drawings under
/// `design/app-icon/Cadence/` (`Menu16Template.svg`, `Menu18Template.svg`),
/// copied here as numbers so the app draws them as vector paths rather than
/// decoding a file. `VibeBarMenuGlyphTests` holds the two in step: edit the
/// SVG and the constant together.
///
/// Both drawings put every straight edge on a whole point, so at their own
/// size they land on the pixel grid at 1x and 2x. At any other size
/// `bars(side:backingScale:)` snaps the scaled drawing to the destination's
/// pixel grid. Coordinates are the SVGs': origin top-left, y down.
public enum VibeBarMenuGlyph {
    public struct Bar: Equatable, Sendable {
        public let x: Double
        public let y: Double
        public let width: Double
        public let height: Double
        public let cornerRadius: Double

        public init(x: Double, y: Double, width: Double, height: Double, cornerRadius: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
            self.cornerRadius = cornerRadius
        }
    }

    public struct Artwork: Equatable, Sendable {
        /// The square canvas the drawing was fitted to, in points.
        public let canvas: Double
        public let bars: [Bar]
    }

    /// Where one artwork goes inside a square of `side` points.
    public struct Placement: Equatable, Sendable {
        public let artwork: Artwork
        /// Points per artwork unit. `1` keeps the drawing on its grid.
        public let scale: Double
        /// Top-left offset of the artwork canvas, in points.
        public let offset: Double
    }

    /// `Menu16Template.svg`.
    public static let menu16 = Artwork(canvas: 16, bars: [
        Bar(x: 1, y: 6, width: 2, height: 4, cornerRadius: 1),
        Bar(x: 4, y: 2, width: 2, height: 10, cornerRadius: 1),
        Bar(x: 7, y: 5, width: 2, height: 6, cornerRadius: 1),
        Bar(x: 10, y: 4, width: 2, height: 10, cornerRadius: 1),
        Bar(x: 13, y: 6, width: 2, height: 4, cornerRadius: 1),
    ])

    /// `Menu18Template.svg`.
    public static let menu18 = Artwork(canvas: 18, bars: [
        Bar(x: 2, y: 7, width: 2, height: 4, cornerRadius: 1),
        Bar(x: 5, y: 3, width: 2, height: 10, cornerRadius: 1),
        Bar(x: 8, y: 6, width: 2, height: 6, cornerRadius: 1),
        Bar(x: 11, y: 5, width: 2, height: 10, cornerRadius: 1),
        Bar(x: 14, y: 7, width: 2, height: 4, cornerRadius: 1),
    ])

    /// The drawing for a square of `side` points.
    ///
    /// At 16 and 18 points — the icon-only status item draws at 16 — the
    /// matching artwork is used unscaled. Up to two points larger, the same
    /// artwork stays unscaled on a whole-point offset rather than being
    /// stretched off the grid. Anything else (a composed strip's glyph follows
    /// its type size) scales the nearer artwork to fill the square.
    public static func placement(side: Double) -> Placement {
        let side = max(1, side)
        switch side {
        case 18..<20:
            return Placement(artwork: menu18, scale: 1, offset: ((side - 18) / 2).rounded(.down))
        case 16..<18:
            return Placement(artwork: menu16, scale: 1, offset: ((side - 16) / 2).rounded(.down))
        case ..<16:
            return Placement(artwork: menu16, scale: side / 16, offset: 0)
        default:
            return Placement(artwork: menu18, scale: side / 18, offset: 0)
        }
    }

    /// The bars to draw in a square of `side` points on a destination with
    /// `backingScale` pixels per point, relative to the square's top-left
    /// corner (y down), in points.
    ///
    /// Where `placement(side:)` keeps a drawing unscaled (16 up to 20 points)
    /// the result is that drawing on its whole-point offset, untouched — at 16
    /// and 18 points exactly `menu16` / `menu18`.
    ///
    /// Anywhere else the drawing is scaled, and a 2-point bar scaled to a
    /// 10-point slot is 1.25 points — 2.5 pixels at 2x — so its straight edges
    /// would fall between pixels. There every edge is snapped to the backing
    /// pixel grid instead:
    ///
    /// - each bar keeps its own width and height, rounded to whole pixels and
    ///   at least one pixel, so bars of equal size stay equal and a taller bar
    ///   never comes out shorter than a lower one; widths round down instead
    ///   when rounding would not leave room for the one-pixel gaps;
    /// - left edges are rounded to the nearest pixel, then pushed right as
    ///   needed so every gap is at least one pixel, then pulled back from the
    ///   far edge so nothing passes the slot's last whole pixel;
    /// - a bar's top is rounded and moved up if its bottom would leave the
    ///   slot;
    /// - the corner radius is half the snapped width (or height, if smaller),
    ///   so the caps stay round.
    ///
    /// Five bars and four gaps need nine pixels; a slot narrower than that is
    /// drawn as well as it fits, clamped at the left edge.
    public static func bars(side: Double, backingScale: Double) -> [Bar] {
        let placement = placement(side: side)
        let artwork = placement.artwork
        if placement.scale == 1 {
            let offset = placement.offset
            return artwork.bars.map { bar in
                Bar(
                    x: bar.x + offset,
                    y: bar.y + offset,
                    width: bar.width,
                    height: bar.height,
                    cornerRadius: bar.cornerRadius
                )
            }
        }

        let pixelsPerPoint = backingScale > 0 && backingScale.isFinite ? backingScale : 1
        // Artwork units to pixels.
        let factor = placement.scale * pixelsPerPoint
        // The last whole pixel inside the slot. The small tolerance keeps a
        // slot that is a whole number of pixels from losing one to rounding.
        let limit = max(1, (max(1, side) * pixelsPerPoint + 1e-9).rounded(.down))

        // Bar widths: rounded, unless five bars and four one-pixel gaps would
        // then overflow the slot (a 2-point bar is 1.5 pixels in a 12-point
        // slot at 1x, and 2 + 1 + 2 ... is 14), in which case rounded down,
        // and at worst one pixel.
        let gapCount = Double(artwork.bars.count - 1)
        let sources: [Double] = artwork.bars.map { $0.width }
        let rounded: [Double] = sources.map { Double.maximum(1, ($0 * factor).rounded()) }
        let floored: [Double] = sources.map { Double.maximum(1, ($0 * factor).rounded(.down)) }
        let single: [Double] = sources.map { _ in 1 }
        func fits(_ candidate: [Double]) -> Bool {
            let total: Double = candidate.reduce(0, +) + gapCount
            return total <= limit
        }
        let widths: [Double] = fits(rounded) ? rounded : (fits(floored) ? floored : single)
        let heights: [Double] = artwork.bars.map { bar in
            let scaled: Double = (bar.height * factor).rounded()
            return Double.maximum(1, Double.minimum(limit, scaled))
        }

        var lefts: [Double] = artwork.bars.map { ($0.x * factor).rounded() }
        // Forward: in the slot, and at least one pixel after the previous bar.
        for index in lefts.indices {
            let earliest: Double = index == 0 ? 0 : lefts[index - 1] + widths[index - 1] + 1
            lefts[index] = max(lefts[index], earliest)
        }
        // Backward: nothing past the slot, gaps kept.
        for index in lefts.indices.reversed() {
            let latest: Double = index == lefts.count - 1
                ? limit - widths[index]
                : lefts[index + 1] - 1 - widths[index]
            lefts[index] = min(lefts[index], latest)
        }
        // A slot too narrow for every bar and gap: hold the left edge.
        if let first = lefts.first, first < 0 {
            lefts = lefts.map { $0 - first }
        }

        return artwork.bars.indices.map { index in
            let bar = artwork.bars[index]
            let height = heights[index]
            let scaledTop: Double = (bar.y * factor).rounded()
            let top: Double = Double.maximum(0, Double.minimum(scaledTop, limit - height))
            let width = widths[index]
            return Bar(
                x: lefts[index] / pixelsPerPoint,
                y: top / pixelsPerPoint,
                width: width / pixelsPerPoint,
                height: height / pixelsPerPoint,
                cornerRadius: min(width, height) / 2 / pixelsPerPoint
            )
        }
    }
}

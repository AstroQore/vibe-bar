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
/// size they land on the pixel grid at 1x and 2x. Coordinates are the SVGs':
/// origin top-left, y down.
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
}

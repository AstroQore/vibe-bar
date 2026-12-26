import CoreGraphics

/// The pixel step behind a one-colour brand mark: the artwork first, then the
/// tint only where the artwork is.
///
/// The order matters. Filling the canvas and then cutting the mark out of it
/// leaves tint on every edge pixel the mark's rectangle covers only in part.
/// At a badge's fractional size that is the top and right edges: a faint
/// frame around every mark drawn at the canvas's own size. A mark with
/// overscan hid it, because its rectangle ends outside the canvas.
///
/// Core Graphics only. Loading the artwork and wrapping the result in an
/// image are the app's part (`ProviderBrandIcon`).
package enum BrandGlyphCompositor {
    /// Into `context`, which starts out clear. `artwork` draws the mark there.
    package static func draw(in context: CGContext, canvas: CGRect, tint: CGColor, artwork: () -> Void) {
        artwork()
        context.saveGState()
        context.setBlendMode(.sourceIn)
        context.setFillColor(tint)
        // Past the canvas, so that no edge pixel gets part of the tint.
        context.fill(canvas.insetBy(dx: -1, dy: -1))
        context.restoreGState()
    }
}

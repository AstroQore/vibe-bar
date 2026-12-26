#if canImport(AppKit)
import AppKit

/// Paints a one-colour brand mark: the artwork first, then the tint only
/// where the artwork is.
///
/// The order matters. Filling the canvas and then cutting the mark out of it
/// leaves tint on every edge pixel the mark's rectangle covers only in part.
/// At a badge's fractional size that is the top and right edges: a faint
/// frame around every mark drawn at the canvas's own size. A mark with
/// overscan hid it, because its rectangle ends outside the canvas.
package enum BrandGlyphRenderer {
    @MainActor
    package static func tinted(_ source: NSImage, in sourceRect: NSRect, size: NSSize, tint: NSColor) -> NSImage {
        let image = NSImage(size: size)
        image.lockFocus()
        draw(source, in: sourceRect, canvas: NSRect(origin: .zero, size: size), tint: tint)
        image.unlockFocus()
        image.isTemplate = false
        return image
    }

    /// Into the current context, which starts out clear.
    @MainActor
    static func draw(_ source: NSImage, in sourceRect: NSRect, canvas: NSRect, tint: NSColor) {
        source.draw(in: sourceRect, from: .zero, operation: .sourceOver, fraction: 1)
        tint.setFill()
        // Past the canvas, so that no edge pixel gets part of the tint.
        canvas.insetBy(dx: -1, dy: -1).fill(using: .sourceIn)
    }
}
#endif

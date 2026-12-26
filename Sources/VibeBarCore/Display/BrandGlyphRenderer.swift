#if canImport(AppKit)
import AppKit

/// Paints a one-colour brand mark: the artwork first, then the tint only
/// where the artwork is.
///
/// Filling the canvas and cutting the mark out of it leaves tint behind on
/// any edge pixel the artwork covers in part. At a badge's fractional size
/// that was a faint square around every mark drawn edge to edge.
package enum BrandGlyphRenderer {
    @MainActor
    package static func tinted(_ source: NSImage, in sourceRect: NSRect, size: NSSize, tint: NSColor) -> NSImage {
        let image = NSImage(size: size)
        image.lockFocus()
        source.draw(in: sourceRect, from: .zero, operation: .sourceOver, fraction: 1)
        tint.setFill()
        NSRect(origin: .zero, size: size).fill(using: .sourceIn)
        image.unlockFocus()
        image.isTemplate = false
        return image
    }
}
#endif

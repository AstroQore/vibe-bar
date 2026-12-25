import Foundation

/// Saved arrangements, minus what is switched off. These return copies to
/// draw from; the saved layout keeps every field, so switching a source back
/// on restores the arrangement as it was.
extension DisplayVisibility {
    /// Whether a menu-bar, mini-window or E-ink field may be drawn. An id no
    /// provider of a company owns is left to the surface that saved it.
    public func showsField(_ fieldID: String) -> Bool {
        guard let selector = EInkDataAssembler.selector(fieldID: fieldID) else { return true }
        return showsBucket(tool: selector.tool, id: selector.bucketID)
    }

    /// `composition` without the blocks that belong to a hidden source. A
    /// group goes with its last quota, so its caption and separators do not
    /// stay behind; a logo goes with its provider.
    public func project(_ composition: MenuBarComposition) -> MenuBarComposition {
        guard composition.tokens.contains(where: hides) else { return composition }
        var projected = composition
        projected.segments = composition.segments.compactMap { segment in
            let quotas = segment.tokens.filter { $0.quotaFieldId != nil }
            if !quotas.isEmpty, quotas.allSatisfy(hides) { return nil }
            var kept = segment
            kept.top.removeAll(where: hides)
            kept.bottom?.removeAll(where: hides)
            return kept.isEmpty ? nil : kept
        }
        return projected
    }

    /// `item` as the menu bar draws it, or nil when everything it was
    /// arranged to show is switched off: the bar then shows the app's icon.
    public func project(_ item: MenuBarItemSettings) -> MenuBarItemSettings? {
        var projected = item
        if let strip = item.composition, strip.isEnabled {
            let kept = project(strip)
            guard !kept.segments.isEmpty || strip.segments.isEmpty else { return nil }
            projected.composition = kept
            return projected
        }
        projected.selectedFieldIds.removeAll { !showsField($0) }
        if projected.selectedFieldIds.isEmpty, !item.selectedFieldIds.isEmpty { return nil }
        return projected
    }

    /// `layout` without the elements bound to a hidden source.
    public func project(_ layout: MiniCanvasLayout) -> MiniCanvasLayout {
        guard layout.elements.contains(where: { $0.fieldID.map { !showsField($0) } ?? false }) else { return layout }
        var projected = layout
        projected.elements.removeAll { $0.fieldID.map { !showsField($0) } ?? false }
        return projected
    }

    /// A saved field order after an editor that shows only `shown` reordered
    /// them: the fields it could not show keep their places.
    public static func reordering(_ saved: [String], to shown: [String]) -> [String] {
        let moved = Set(shown)
        var next = shown.makeIterator()
        return saved.map { moved.contains($0) ? next.next() ?? $0 : $0 }
    }

    private func hides(_ token: MenuBarToken) -> Bool {
        switch token.kind {
        case let .quota(fieldID, _): !showsField(fieldID)
        case let .logo(tool): !showsQuota(tool)
        case let .brandLogo(logo):
            if let bucketID = logo.bucketId { !showsBucket(tool: logo.tool, id: bucketID) }
            else { !logo.tool.coreProviderMembers.contains(where: showsQuota) }
        default: false
        }
    }
}

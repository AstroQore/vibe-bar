extension SyncFeedPage {
    /// Preserve feed positions and contents while deferring stream validation.
    init(holding page: SyncFeedPage) {
        changes = page.changes
        next = page.next
        drained = false
    }

    var changedCollections: some Sequence<String> {
        changes.lazy.filter { $0.kind == .head }.compactMap { $0.object["collection"]?.text }
    }
}

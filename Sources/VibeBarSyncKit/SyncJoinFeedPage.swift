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

    /// Diagnose a rolled-back page only on validation failure. A bad head,
    /// record or packet is retryable during enrollment; roster errors keep
    /// their original classification. Walk the same order as the store.
    func firstInvalidJoinChangeIsData(workspace: String, device: String, pin: SyncRosterPin) -> Bool {
        var pin = pin
        for change in changes {
            do {
                switch change.kind {
                case .roster:
                    let roster = try SyncRoster(change.object)
                    try syncRequire(roster.workspace == workspace, "wrong_workspace")
                    _ = try pin.observe(change.object)
                case .head:
                    try syncRequire(try SyncHead(change.object).scope.workspace == workspace, "wrong_workspace")
                case .record:
                    try syncRequire(try SyncRecord(change.object).scope.workspace == workspace, "wrong_workspace")
                case .keyPacket:
                    let packet = try SyncKeyPacket(change.object)
                    try syncRequire(packet.workspace == workspace && packet.index.recipient == device, "wrong_recipient")
                }
            } catch {
                return change.kind != .roster
            }
        }
        return false
    }
}

import Foundation

struct SyncLibraryJournal: Codable, Equatable, Sendable {
    struct Dismissal: Codable, Equatable, Sendable {
        let local: String?
        let remotes: Set<String>
    }

    struct Receipt: Codable, Equatable, Sendable {
        let activity: DeviceSyncLibraryActivity
        let previousHash: String?
        let resultHash: String
        let previousSetting: Data?
        let resultSettingContentHash: String?
        let previousInstructionRevision: String?
        let resultInstructionHash: String?
        let sourceHash: String
        var undone = false
    }

    struct Pending: Codable, Equatable, Sendable {
        let receipt: Receipt
        let content: Data
        let base: String?
        let undo: Bool

        var item: DeviceSyncLibraryItemID { receipt.activity.item }
    }

    var preferences = DeviceSyncLibraryPreferences()
    var confirmed: Set<String> = []
    var excluded: Set<String> = []
    var versions: [DeviceSyncLibraryItemID: SyncLibraryVersion] = [:]
    var lineage: [DeviceSyncLibraryItemID: SyncLibraryLineage] = [:]
    var instructionHistory: [InstructionVersion] = []
    var instructionResolution: InstructionResolution?
    var dismissed: [DeviceSyncLibraryItemID: Dismissal] = [:]
    var lastPublish: [DeviceSyncLibraryScope: Date] = [:]
    var lastReceive: [DeviceSyncLibraryScope: Date] = [:]
    var receipts: [Receipt] = []
    var pending: Pending?
    var paused: [DeviceSyncLibraryItemID: Pending] = [:]

    struct InstructionResolution: Codable, Equatable, Sendable {
        let device: String
        let remote: String
        let local: String?
        var choices: [String: DeviceSyncLibrarySectionChoice]

        func matches(device: String, remote: String, local: String?) -> Bool {
            self.device == device && self.remote == remote && self.local == local
        }
    }

    struct InstructionVersion: Codable, Equatable, Sendable {
        let hash: String
        let text: Data
    }

    mutating func observe(_ version: SyncLibraryValue, item: DeviceSyncLibraryItemID) {
        lineage[item, default: SyncLibraryLineage()].observe(version.version)
        guard item == .instructions, !instructionHistory.contains(where: { $0.hash == version.version.hash }) else { return }
        instructionHistory.append(.init(hash: version.version.hash, text: version.content))
        if instructionHistory.count > 32 { instructionHistory.removeFirst() }
    }

    mutating func localValue(_ value: SyncLibraryValue, item: DeviceSyncLibraryItemID) -> SyncLibraryValue {
        let previous = versions[item]
        let setting = item.scope == .settings
        if let previous, let known = SyncLibraryValue(value.content, version: previous, setting: setting) {
            observe(known, item: item)
            return known
        }
        var base = previous?.hash
        // Content hashes can repeat after a revert, especially for toggles.
        // A reversion cannot add a back edge that makes both versions newer.
        if !setting, let previous, lineage[item]?.ancestors(of: previous.hash)[value.version.hash] != nil { base = nil }
        let next = SyncLibraryValue(value.content, base: base, setting: setting)
        versions[item] = next.version
        observe(next, item: item)
        return next
    }

    func instruction(_ hash: String?) -> String? {
        guard let hash, let bytes = instructionHistory.first(where: { $0.hash == hash })?.text else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    mutating func applied(_ operation: Pending) {
        if operation.undo {
            if let index = receipts.lastIndex(where: { $0.activity.id == operation.receipt.activity.id }) {
                receipts[index].undone = true
            }
            let receipt = operation.receipt
            let restored = receipt.previousSetting.map(SyncLibraryArchive.digest) ?? receipt.previousHash
            dismissed[operation.item] = .init(local: restored, remotes: [receipt.sourceHash])
            versions[operation.item] = lineage[operation.item]?.versions.last { $0.hash == receipt.previousHash }
        } else {
            let next = SyncLibraryValue(operation.content, base: operation.base, setting: operation.item.scope == .settings)
            versions[operation.item] = next.version
            observe(next, item: operation.item)
            dismissed[operation.item] = nil
            receipts.append(operation.receipt)
            if receipts.count > 40 { receipts.removeFirst() }
        }
        pending = nil
    }
}

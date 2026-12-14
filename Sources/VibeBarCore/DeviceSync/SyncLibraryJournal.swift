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
        var previousContentHash: String? = nil
        var resultContentHash: String? = nil
    }

    struct Pending: Codable, Equatable, Sendable {
        let receipt: Receipt
        let content: Data
        let base: String?
        let undo: Bool
        var version: SyncLibraryVersion? = nil

        var item: DeviceSyncLibraryItemID { receipt.activity.item }
    }

    var confirmed: Set<String> = []
    var excluded: Set<String> = []
    var versions: [DeviceSyncLibraryItemID: SyncLibraryVersion] = [:]
    var lineage: [DeviceSyncLibraryItemID: SyncLibraryLineage] = [:]
    var instructionHistory: [InstructionVersion] = []
    var instructionResolution: InstructionResolution?
    var dismissed: [DeviceSyncLibraryItemID: Dismissal] = [:]
    var acknowledgedRemovals: [DeviceSyncLibraryItemID: Set<String>]?
    var skillRemovalsToPublish: Set<String>?
    var lastPublish: [DeviceSyncLibraryScope: Date] = [:]
    var lastReceive: [DeviceSyncLibraryScope: Date] = [:]
    var receipts: [Receipt] = []
    var pending: Pending?
    var paused: [DeviceSyncLibraryItemID: Pending] = [:]

    mutating func acknowledgeRemoval(_ item: DeviceSyncLibraryItemID, devices: Set<String>) {
        if acknowledgedRemovals == nil { acknowledgedRemovals = [:] }
        acknowledgedRemovals?[item, default: []].formUnion(devices)
    }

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
        if let previous, let known = SyncLibraryValue(value.content, version: previous, setting: setting, modifiedAt: value.modifiedAt) {
            observe(known, item: item)
            return known
        }
        var next: SyncLibraryValue
        if let previous, previous.parents != nil {
            next = revision(value.content, parents: [previous.hash], item: item)
        } else {
            var base = previous?.hash
            // A repeated legacy content hash must not create a back edge.
            if !setting, let previous, lineage[item]?.ancestors(of: previous.hash)[value.version.hash] != nil { base = nil }
            next = SyncLibraryValue(value.content, base: base, setting: setting)
        }
        next.modifiedAt = value.modifiedAt
        versions[item] = next.version
        observe(next, item: item)
        return next
    }

    func revision(_ content: Data, parents: Set<String>, item: DeviceSyncLibraryItemID) -> SyncLibraryValue {
        let lineage = lineage[item] ?? SyncLibraryLineage()
        var history: [String: Int] = [:]
        for parent in parents {
            history.merge(lineage.ancestors(of: parent), uniquingKeysWith: min)
        }
        let carried = history.keys.filter { !parents.contains($0) }
            .sorted { (history[$0, default: 0], $0) < (history[$1, default: 0], $1) }
            .prefix(SyncLibraryVersion.ancestryLimit)
        var resolutions: [String: String] = [:]
        for version in lineage.versions.reversed() where history[version.hash] != nil {
            for (fork, decision) in version.decisions.sorted(by: { $0.key < $1.key }) {
                if let previous = resolutions[fork] {
                    resolutions[fork] = max(previous, decision)
                } else if resolutions.count < SyncLibraryVersion.resolutionLimit {
                    resolutions[fork] = decision
                }
            }
        }
        return SyncLibraryValue(content, parents: Array(parents), history: Array(carried), resolutions: resolutions)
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
            let setting = operation.item.scope == .settings
            let next = operation.version.flatMap { SyncLibraryValue(operation.content, version: $0, setting: setting) }
                ?? SyncLibraryValue(operation.content, base: operation.base, setting: setting)
            versions[operation.item] = next.version
            observe(next, item: operation.item)
            dismissed[operation.item] = nil
            receipts.append(operation.receipt)
            if receipts.count > 40 { receipts.removeFirst() }
        }
        pending = nil
    }
}

import Foundation

extension DeviceSyncEngine {
    struct LibraryMembership: Equatable, Sendable {
        let workspace: String
        let owner: String
        let hasCollection: Bool
        let peers: [String: SyncDeviceKind]
    }

    func libraryMembership() -> LibraryMembership? {
        guard let current = context, current.configuration.phase == .member,
              let roster = current.pin?.latest, roster.devices[current.device]?.kind == .full else { return nil }
        let peers = roster.devices.filter {
            $0.key != current.device && $0.value.active && $0.value.writes(SyncLibraryRecords.collection)
        }.mapValues(\.kind)
        return LibraryMembership(workspace: current.workspace, owner: current.device,
                                 hasCollection: roster.collections[SyncLibraryRecords.collection] != nil,
                                 peers: peers)
    }

    func libraryVisibleHead(owner: String, workspace: String) async throws -> Int64? {
        guard libraryMembership()?.workspace == workspace else { throw DeviceSyncLibraryError.unavailable }
        let scope = SyncScope(workspace: workspace, collection: SyncLibraryRecords.collection, owner: owner)
        return try await store.head(scope, phase: .visible)?.number
    }

    func libraryPeerRecords(owner: String, workspace: String) async throws -> [SyncJSON] {
        guard let current = context, current.workspace == workspace,
              current.pin?.latest?.devices[current.device]?.reads(SyncLibraryRecords.collection) == true else {
            throw DeviceSyncLibraryError.unavailable
        }
        let rows = try await store.libraryVisibleRows(owner: owner)
        return try rows.compactMap { payload, body in
            try Task.checkCancellation()
            if let payload { return try SyncJSON.parse(payload) }
            // An older client could verify these records without knowing
            // the collection. Reuse its visible encrypted bodies on upgrade.
            return try current.identity.decrypt(SyncRecord(SyncJSON.parse(body)))
        }
    }

    func libraryMetadata(_ key: String, workspace: String) async throws -> Data? {
        guard libraryMembership()?.workspace == workspace else { throw DeviceSyncLibraryError.unavailable }
        return try await store.libraryState(key)
    }

    func writeLibraryMetadata(_ bytes: Data, key: String, workspace: String) async throws {
        guard libraryMembership()?.workspace == workspace else { throw DeviceSyncLibraryError.unavailable }
        try await store.writeLibraryState(bytes, key: key)
    }
}

struct SyncLibraryPublisher {
    let engine: DeviceSyncEngine

    /// Publish immutable chunks before the manifest. A reader continues to
    /// see the old complete skill until the new manifest is committed.
    func reconcile(
        local: [DeviceSyncLibraryItemID: SyncLibraryValue],
        enabled: DeviceSyncLibraryPreferences,
        excluded: Set<String>,
        blocked: Set<DeviceSyncLibraryItemID>,
        unavailable: Set<DeviceSyncLibraryScope>,
        membership: DeviceSyncEngine.LibraryMembership
    ) async throws -> Set<DeviceSyncLibraryScope> {
        let current = try await engine.libraryWriterRecords(membership)
        var changes: Set<DeviceSyncLibraryScope> = []
        let active = Set(local.keys.compactMap { item -> String? in
            guard case let .skill(name) = item else { return nil }
            return name
        })
        let published = Set(current.keys.compactMap { id -> String? in
            guard id.hasPrefix("skill/"), !id.dropFirst(6).contains("/") else { return nil }
            return String(id.dropFirst(6))
        })
        let partial = Set(current.keys.compactMap { id -> String? in
            guard id.hasPrefix("skill/"), let slash = id.dropFirst(6).firstIndex(of: "/") else { return nil }
            return String(id[id.index(id.startIndex, offsetBy: 6)..<slash])
        })
        for name in active.union(published).union(partial).sorted() where !enabled.skills || !unavailable.contains(.skills) {
            try Task.checkCancellation()
            let item = DeviceSyncLibraryItemID.skill(name)
            let id = item.identifier
            let old = current[id]
            let oldParts = current.keys.filter { $0.hasPrefix(id + "/part/") }
            if enabled.skills, !excluded.contains(name), !blocked.contains(item), let value = local[item] {
                let count = (value.content.count + SyncLibraryRecords.chunkSize - 1) / SyncLibraryRecords.chunkSize
                let needed = Set((0..<count).map { SyncLibraryRecords.partID(id, value.version.hash, $0) })
                if old?["hash"] != .string(value.version.hash) || !needed.isSubset(of: current.keys) {
                    let manifest = old?["hash"] == nil ? SyncLibraryValue(value.content) : value
                    let records = SyncLibraryRecords.skill(id, manifest)
                    try await commit(needed.filter { records[$0] != current[$0] }.sorted().map {
                        SyncMutation(identifier: $0, payload: records[$0])
                    }, membership)
                    try await commit([SyncMutation(identifier: id, payload: records[id])], membership)
                    changes.insert(.skills)
                }
                let orphaned = oldParts.filter { !needed.contains($0) }
                if !orphaned.isEmpty {
                    try await commit(orphaned.map { SyncMutation(identifier: $0, payload: nil) }, membership)
                    changes.insert(.skills)
                }
            } else {
                let removeRecord = !enabled.skills || excluded.contains(name) || blocked.contains(item)
                let marker = removeRecord ? nil : SyncLibraryRecords.record(id, kind: "skill", fields: ["removed": .bool(true)])
                if old != nil, old != marker {
                    try await commit([SyncMutation(identifier: id, payload: marker)], membership)
                    changes.insert(.skills)
                }
                if !oldParts.isEmpty {
                    try await commit(oldParts.map { SyncMutation(identifier: $0, payload: nil) }, membership)
                    changes.insert(.skills)
                }
            }
        }
        let previousInstructions = current["instructions"]
        let instructions = enabled.instructions && !blocked.contains(.instructions) ? local[.instructions].map { value in
            SyncLibraryRecords.instructions(previousInstructions == nil ? SyncLibraryValue(value.content) : value)
        } : nil
        if (!enabled.instructions || !unavailable.contains(.instructions)),
           instructions?["hash"] != previousInstructions?["hash"] {
            try await commit([SyncMutation(identifier: "instructions", payload: instructions)], membership)
            changes.insert(.instructions)
        }
        let settings = enabled.settings ? DeviceSyncLibrarySetting.allCases.reduce(into: [:]) {
            $0[$1] = local[.setting($1)]
        } : [:]
        let record = settings.isEmpty ? nil : SyncLibraryRecords.settings(settings)
        if (!enabled.settings || !unavailable.contains(.settings)), record != current["settings"] {
            try await commit([SyncMutation(identifier: "settings", payload: record)], membership)
            changes.insert(.settings)
        }
        return changes
    }

    private func commit(_ changes: [SyncMutation], _ membership: DeviceSyncEngine.LibraryMembership) async throws {
        for offset in stride(from: 0, to: changes.count, by: 4) {
            try Task.checkCancellation()
            try await engine.submitLibrary(Array(changes[offset..<min(offset + 4, changes.count)]), in: membership)
        }
    }
}

extension DeviceSyncEngine: DeviceSyncLibraryCollectionEnsuring {
    public static let currentCollections: Set<String> = ["quota", "session", "transcript", "request", "library", SyncQuotaForecast.collection]

    public func ensureCurrentCollections() async throws {
        try await ensureCollections(Self.currentCollections)
    }

    /// Add missing v2 collections with historical grants and keys intact.
    /// A competing roster publication is resolved against the verified feed.
    public func ensureCollections(_ names: Set<String>) async throws {
        guard !names.isEmpty else { return }
        for name in names { _ = try SyncJSON.string(name).collection() }
        try await exclusive {
            for _ in 0..<3 {
                let loaded = try await member()
                if names.isSubset(of: loaded.pin!.latest!.collections.keys),
                   names.allSatisfy({ name in
                       let roster = loaded.pin!.latest!
                       return roster.devices[loaded.device]?.reads(name) != true
                           || loaded.identity.keys[.generation(name, 1)] != nil
                   }) { return }

                // This also recovers a publication accepted before its receipt was lost.
                try await catchUp()
                let current = try await member()
                let old = current.pin!.latest!
                let missing = names.subtracting(old.collections.keys)
                guard !missing.isEmpty else { return }
                _ = try await member(writing: true)
                try Self.requireFull(current)
                try syncRequire(old.collections.count + missing.count <= 64, "invalid_collection_count")

                var next = current
                let rings = try Self.rotatedRings(names: missing, old: old, identity: &next.identity)
                let grants = SyncJSON.object(Dictionary(uniqueKeysWithValues: missing.map {
                    (SyncJSONKey($0), .string(SyncGrant.readWrite.rawValue))
                }))
                let viewerGrants = SyncJSON.object(Dictionary(uniqueKeysWithValues: missing.compactMap { name in
                    SyncJoinRole.viewerGrants[name].map { (SyncJSONKey(name), .string($0.rawValue)) }
                }))
                let devices = old.wire["devices"]!.items!.map { device in
                    guard device["status"] == .string("active") else { return device }
                    if device["kind"] == .string("full") {
                        return device.setting("grants", device["grants"]!.merging(grants))
                    }
                    // A viewer follows the collections people look at.
                    if let id = device["id"]?.text, old.devices[id]?.isViewer == true {
                        return device.setting("grants", device["grants"]!.merging(viewerGrants))
                    }
                    return device
                }
                let unsigned = Self.successor(old, signer: current.device)
                    .setting("devices", .array(devices)).setting("collections", .array(rings))
                let roster = try SyncRoster.signed(unsigned, by: current.identity.signing)
                let publication = try Self.publication(roster, previous: old, keys: next.identity.keys)
                do {
                    try await publishRoster(publication, expected: roster, current: current)
                } catch SyncRelayError.rosterConflict {
                    continue
                }
                try await confirmRoster(roster, current: current)
                try await saveIdentityWithNewKeys(next.identity.keys)
                return
            }
            try await catchUp()
            let latest = try await member().pin!.latest!
            guard names.isSubset(of: latest.collections.keys) else { throw SyncRelayError.rosterConflict }
        }
    }
}

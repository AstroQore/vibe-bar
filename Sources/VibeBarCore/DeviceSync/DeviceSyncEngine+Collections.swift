extension DeviceSyncEngine: DeviceSyncLibraryCollectionEnsuring {
    public static let currentCollections: Set<String> = ["quota", "session", "transcript", "request", "library", SyncQuotaForecast.collection]

    public func ensureCurrentCollections() async throws {
        let names = legacyUsageEnabled ? Self.currentCollections.union([SyncCollection.usageSummary]) : Self.currentCollections
        try await ensureCollections(names)
    }

    /// Add missing v2 collections with historical grants and keys intact.
    /// A competing roster publication is resolved against the verified feed.
    public func ensureCollections(_ names: Set<String>) async throws {
        let names = legacyUsageEnabled ? names : names.subtracting([SyncCollection.usageSummary])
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
                   }), Self.viewerGaps(loaded.pin!.latest!, names: names).isEmpty { return }

                // This also recovers a publication accepted before its receipt was lost.
                try await catchUp()
                let current = try await member()
                let old = current.pin!.latest!
                let missing = names.subtracting(old.collections.keys)
                // A full device older than viewers adds a collection for
                // full devices only; give viewers the grant it left out.
                let gaps = Self.viewerGaps(old, names: names)
                guard !missing.isEmpty || !gaps.isEmpty else { return }
                // Only a full device signs rosters; a viewer waits for one.
                guard !missing.isEmpty || old.devices[current.device]?.kind == .full else { return }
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
                        let owed = SyncJSON.object(Dictionary(uniqueKeysWithValues: (gaps[id] ?? [:]).map {
                            (SyncJSONKey($0.key), .string($0.value.rawValue))
                        }))
                        return device.setting("grants", device["grants"]!.merging(viewerGrants).merging(owed))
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

    /// Viewer grants an active viewer lacks for collections that already exist.
    static func viewerGaps(_ roster: SyncRoster, names: Set<String>) -> [String: [String: SyncGrant]] {
        var gaps: [String: [String: SyncGrant]] = [:]
        for device in roster.devices.values where device.isViewer {
            for name in names where roster.collections[name] != nil && device.grants[name] == nil {
                if let grant = SyncJoinRole.viewerGrants[name] { gaps[device.id, default: [:]][name] = grant }
            }
        }
        return gaps
    }
}

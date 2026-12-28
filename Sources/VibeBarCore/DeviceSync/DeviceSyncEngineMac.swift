import Foundation

extension DeviceSyncEngine {
    public init(homeDirectory: String = RealHomeDirectory.path,
                usageAvailability: UsageSummaryAvailability = .production,
                usageSyncAllowed: @escaping @Sendable () -> Bool = { true },
                allowsQuotaAmounts: @escaping @Sendable () -> Bool = { true },
                privacyPaused: @escaping @Sendable () -> Bool = { false }) {
        let settingsURL = VibeBarLocalStore.baseDirectory(homeDirectory: homeDirectory)
            .appendingPathComponent("settings.json")
        self.init(store: SyncStore(homeDirectory: homeDirectory), vault: SyncIdentityStore(), attempts: 5, usageAvailability: usageAvailability,
                  usageSyncAllowed: usageSyncAllowed, systemEvents: { SyncSystemEvent.live() }, disabled: { DemoMode.isEnabled },
                  privacyPaused: privacyPaused, quotaPublicationPolicy: {
                      let saved = DeviceSyncPreferences.publicationPolicy(from: settingsURL)
                      return .init(quotaEnabled: saved.quotaEnabled,
                                   includesAmounts: saved.includesAmounts && allowsQuotaAmounts())
                  })
    }

    func indexedCostContribution(now: Date, calendar: Calendar, scope: SyncUsageAttachment?, excludingMirrorsOf probeIDs: Set<String>) async throws -> DeviceSyncCostContribution {
        guard context?.configuration.phase == .member else { return .empty }
        return try await store.costContribution(now: now, calendar: calendar, scope: scope, excludingMirrorsOf: probeIDs)
    }

    func hasVisibleUsageCoverage() async throws -> Bool {
        guard let current = context, current.configuration.phase == .member else { return false }
        let key = try SyncCrypto.binary(.string(SyncCrypto.recordKey(current.identity.recordSecret, SyncUsage.coverageID)), 32)
        return try await store.hasVisibleUsageCoverage(owner: current.device, key: key)
    }

    func indexVisibleUsage(identityBatch: [SyncLocalUsageID]?, floors: [ToolType: Date],
                           now: Date, prepareAuthority: Bool = false) async throws -> (SyncUsageAttachment?, Bool) {
        guard let current = context, current.configuration.phase == .member,
              let latest = current.pin?.latest,
              latest.devices[current.device]?.reads("usage") == true else { return (nil, false) }
        let devices = latest.devices.mapValues(\.kind)
        if legacyUsageEnabled || prepareAuthority {
            let usageHeads = try await store.visibleHeads(collection: "usage")
            let summaryHeads = try await store.visibleHeads(collection: SyncCollection.usageSummary)
            func readable(_ entry: SyncRoster.Device, collection: String, heads: [String: Data]) throws -> Bool {
                if entry.active { return true }
                guard let bytes = heads[entry.id] else { return false }
                let head = try SyncHead(SyncJSON.parse(bytes))
                return head.complete && entry.last?[collection] == head.checkpoint
            }
            let full = latest.devices.values.filter { $0.kind == .full }
            let usage = try Set(full.filter { try readable($0, collection: "usage", heads: usageHeads) }.map(\.id))
            let summary = try Set(full.filter { try readable($0, collection: SyncCollection.usageSummary, heads: summaryHeads) }.map(\.id))
            _ = try await store.legacyUsageIndex(usageOwners: usage, summaryOwners: summary, readHistory: false)
        }
        let peers = Set(devices.keys).subtracting([current.device])
        guard !peers.isEmpty || prepareAuthority else { return (nil, false) }
        var bounds: UsageAuthorityBounds?
        if legacyUsageEnabled || (readsSharedUsage && prepareAuthority) {
            let accepted = try await store.acceptedUsageSummary(workspace: current.workspace)
            let recovery = try await store.usageAdoptionRecoveryRequired(workspace: current.workspace, result: accepted)
            if accepted != nil || recovery {
                let state = try await usageDecisionState(current, now: Int64(now.timeIntervalSince1970), allowMissingAccepted: true)
                bounds = UsageAuthorityBounds(state.resolved)
            }
        }
        let changed = try await store.updateUsageIndex(local: current.device, devices: devices, identityBatch: identityBatch,
                                                      floors: floors, now: now, recordAuthorityRetention: prepareAuthority, bounds: bounds)
        guard !peers.isEmpty || bounds != nil else { return (nil, changed) }
        let published = try await store.usesPublishedUsage(local: current.device)
        let revoked = Set(latest.devices.values.filter { !$0.active }.map(\.id))
        return (SyncUsageAttachment(url: await store.databaseURL, localDevice: current.device,
                                    devices: peers, published: published,
                                    authoritative: try await store.hasCostAuthority(local: current.device),
                                    revokedDevices: revoked), changed)
    }

    func usagePublicationState() async throws -> SyncUsagePublicationState {
        try await exclusive {
            let current = try await member(writing: true)
            try await flush("usage")
            let scope = SyncScope(workspace: current.workspace, collection: "usage", owner: current.device)
            let complete = try await store.head(scope, phase: .writer)?.complete ?? false
            return try await SyncUsagePublicationState(complete: complete, receipts: store.publishedUsage(now: timing.wallSeconds()),
                                                       rulesDigest: store.metadata("usage_project_rules")?.text,
                                                       archivePricing: store.metadata("usage_archive_pricing")?.text)
        }
    }

    func recordUsageArchivePricing(_ revision: String) async throws {
        try await store.setMetadata("usage_archive_pricing", .string(revision))
    }

    func usageArchivedPart(_ id: String) async throws -> SyncMutation? {
        try await exclusive {
            let current = try await member(writing: true)
            let key = try SyncCrypto.binary(.string(SyncCrypto.recordKey(current.identity.recordSecret, id)), 32)
            guard let (record, projects) = try await store.usageArchivePart(id: id, key: key, owner: current.device),
                  let payload = try current.identity.decrypt(record) else { return nil }
            return SyncMutation(identifier: id, payload: payload, originalProjects: projects)
        }
    }

    func updateLocalUsageProjects(_ unchanged: [SyncMutation], rules: String?) async throws {
        try await exclusive {
            _ = try await member(writing: true)
            try await store.updateLocalUsageProjects(unchanged, rules: rules)
        }
    }

    func libraryWriterRecords(_ membership: LibraryMembership) async throws -> [String: SyncJSON] {
        try await exclusive {
            let current = try await member(writing: true)
            guard current.workspace == membership.workspace, current.device == membership.owner else {
                throw DeviceSyncLibraryError.changed
            }
            try await flush(SyncLibraryRecords.collection)
            let scope = SyncScope(workspace: current.workspace, collection: SyncLibraryRecords.collection, owner: current.device)
            let head = try await store.head(scope, phase: .writer)?.number
            if let cache = libraryWriterCache, cache.owner == current.device, cache.head == head { return cache.records }
            let records = try await store.libraryWriterBodies(owner: current.device)
            var decoded: [String: SyncJSON] = [:]
            for record in records {
                if let payload = try current.identity.decrypt(record), let id = payload["id"]?.text {
                    decoded[id] = payload
                }
            }
            libraryWriterCache = (current.device, head, decoded)
            return decoded
        }
    }

    func submitLibrary(_ changes: [SyncMutation], in membership: LibraryMembership) async throws {
        try await exclusive {
            let current = try await member(writing: true)
            guard current.workspace == membership.workspace, current.device == membership.owner else {
                throw DeviceSyncLibraryError.changed
            }
            let collection = SyncLibraryRecords.collection
            try await flush(collection)
            let pending = try await makeCommit(collection, work: Self.plaintext(changes, reset: false, complete: true))
            try await store.save(pending)
            try await send(pending)
        }
    }
}

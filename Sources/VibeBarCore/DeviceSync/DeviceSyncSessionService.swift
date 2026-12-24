import Foundation

public actor DeviceSyncSessionService {
    private let engine: DeviceSyncEngine
    private let homeDirectory: String
    private let ledger: UsageEventLedger?
    private var publication: [String: SyncSession.Block]?
    private var lastRevision: Revision?
    private var indexedPeers: Set<String>?
    private var indexedRevision: UInt64?
    private var indexedMetadata: (generation: UInt64, day: Int64, rows: [SessionSummary])?
    private var projectedMetadata: [SyncSessionIdentity: Projected] = [:]
    private var localIdentityCache: (generation: UInt64, identities: Set<SyncSessionIdentity>)?

    private struct Projected {
        let row: SessionSummary
        let tokens: Int64?
        let entry: SyncSession.Entry?
    }

    private struct Revision: Equatable {
        let generation: UInt64
        let ledgerRevision: UInt64?
        let rules: DeviceSyncPreferences.ProjectRules
        let day: Int64
        let shareTranscripts: Bool
    }

    public init(engine: DeviceSyncEngine, homeDirectory: String = RealHomeDirectory.path, ledger: UsageEventLedger? = nil) {
        self.engine = engine
        self.homeDirectory = homeDirectory
        self.ledger = ledger
    }

    public func detach() {
        publication = nil
        lastRevision = nil
        localIdentityCache = nil
        indexedMetadata = nil
        projectedMetadata = [:]
        indexedPeers = nil
        indexedRevision = nil
    }

    public func publish(index: SessionIndexStore?, generation: UInt64,
                        preferences: DeviceSyncPreferences, shareTranscripts: Bool = false, now: Date = Date()) async throws {
        guard await engine.collectionKey(SyncSession.collection) != nil,
              let time = SyncQuota.seconds(now) else { return }
        if !preferences.syncSessions {
            if publication == nil { try await restorePublication() }
            if publication?.isEmpty == false {
                try await engine.submit(collection: SyncSession.collection, changes: [], reset: true)
            }
            publication = [:]
            lastRevision = nil
            return
        }
        guard let index else { return }
        let rules = DeviceSyncPreferences.ProjectRules(preferences.excludedDirectories, homeDirectory: homeDirectory)
        let revision = Revision(generation: generation, ledgerRevision: await ledger?.localContentRevision(), rules: rules,
                                day: time / 86_400, shareTranscripts: shareTranscripts)
        guard revision != lastRevision else { return }
        if publication == nil { try await restorePublication() }
        let since = Date(timeIntervalSince1970: Double(time - SyncSession.retainedSeconds))
        let tokens = try await ledger?.syncSessionTokenTotals(since: since) ?? [:]
        let rows: [SessionSummary]
        if let cached = indexedMetadata, cached.generation == generation, cached.day == revision.day {
            rows = cached.rows
        } else {
            rows = Array(SyncSession.representatives(try await Self.sessionPages(index, filter: .init(from: since),
                                                                               includeHidden: true)).values)
            indexedMetadata = (generation, revision.day, rows)
        }
        let old = !rules.hasExclusions && lastRevision?.rules == rules && lastRevision?.shareTranscripts == shareTranscripts
            ? projectedMetadata : [:]
        var entries: [SyncSession.Entry] = []
        var projected: [SyncSessionIdentity: Projected] = [:]
        for row in rows {
            try Task.checkCancellation()
            guard SessionVisibleRows.isListed(row), let active = (row.lastActiveAt ?? row.createdAt).flatMap(SyncQuota.seconds),
                  active >= time - SyncSession.retainedSeconds, active <= time + 300 else { continue }
            let id = SyncSessionIdentity(row)
            guard projected[id] == nil else { continue }
            let total = tokens["\(row.effectiveHarness.rawValue):\(row.sessionID)"]
            let entry: SyncSession.Entry?
            if let prior = old[id], prior.row == row, prior.tokens == total {
                entry = prior.entry
            } else {
                entry = SyncSession.Entry(row, home: homeDirectory, rules: rules,
                                          tokens: total, shareTranscripts: shareTranscripts, now: time)
            }
            projected[id] = Projected(row: row, tokens: total, entry: entry)
            if let entry { entries.append(entry) }
        }
        let next = SyncSession.blocks(entries)
        do {
            try await submitChanges(next)
            projectedMetadata = projected
            lastRevision = revision
        } catch {
            publication = nil
            throw error
        }
    }

    private func restorePublication() async throws {
        let actual = try await engine.publishedRecords(collection: SyncSession.collection)
        let blocks = actual.compactMap(SyncSession.Block.init)
        publication = Dictionary(blocks.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func submitChanges(_ next: [String: SyncSession.Block]) async throws {
        let published = publication ?? [:]
        let removals = published.keys.filter { next[$0] == nil }.sorted()
        for start in stride(from: 0, to: removals.count, by: 128) {
            try Task.checkCancellation()
            let batch = removals[start..<min(start + 128, removals.count)].map { SyncMutation(identifier: $0, payload: nil) }
            try await engine.submit(collection: SyncSession.collection, changes: batch)
        }

        var batch: [SyncMutation] = []
        var bytes = 0
        for (id, block) in next.sorted(by: { $0.key < $1.key }) where published[id] != block {
            try Task.checkCancellation()
            let wire = block.wire
            let size = try wire.encoded().count
            try syncRequire(size <= SyncSession.maximumBlockBytes, "session_block_size")
            if bytes + size > 1_500_000 || batch.count >= 128 {
                try await engine.submit(collection: SyncSession.collection, changes: batch)
                batch = []
                bytes = 0
            }
            batch.append(.init(identifier: id, payload: wire))
            bytes += size
        }
        if !batch.isEmpty { try await engine.submit(collection: SyncSession.collection, changes: batch) }
        publication = next
    }

    @discardableResult
    public func indexRemote(enabled: Bool) async throws -> Bool {
        guard await engine.collectionKey(SyncSession.collection) != nil else {
            let changed = indexedRevision != nil
            indexedRevision = nil
            indexedPeers = nil
            return changed
        }
        let peers: Set<String> = enabled
            ? Set(await engine.devices().filter { !$0.isLocal && $0.state != .revoked }.map(\.id)) : []
        let revision = await engine.collectionRevision(SyncSession.collection)
        guard indexedRevision != revision || indexedPeers != peers else { return false }
        // Keep a verified encrypted/feed cache; the search projection is
        // empty while the range is disabled.
        try await engine.store.indexSessionBlocks(peers: peers)
        indexedRevision = revision
        indexedPeers = peers
        return true
    }

    public func origins() async -> [String: DeviceSyncOrigin] {
        guard await engine.collectionKey(SyncSession.collection) != nil else { return [:] }
        return Dictionary(uniqueKeysWithValues: await engine.devices().map { ($0.id, DeviceSyncOrigin($0)) })
    }

    public func remoteSummary(sessionID: String, provider: SessionProvider, device: String, now: Date = Date()) async throws -> SessionSummary? {
        guard let id = SyncSession.sessionID(sessionID), let time = SyncQuota.seconds(now),
              let origin = await origins()[device], origin.isRemote else { return nil }
        return try await engine.store.remoteSession(owner: device, provider: provider, id: id,
            since: time - SyncSession.retainedSeconds, through: time + 300)?.row(source: origin).summary
    }

    public func remoteRows(index: SessionIndexStore?, generation: UInt64, query: String? = nil,
                           filter: SessionQueryFilter = .init(), devices: UsageDeviceSelection = .all,
                           now: Date = Date()) async throws -> [DeviceSyncSessionRow] {
        guard !filter.matchesNothing, devices != .local, let time = SyncQuota.seconds(now) else { return [] }
        let origins = await origins()
        let owners = Set(origins.values.filter { $0.isRemote }.map(\.deviceID))
        let selected: Set<String>
        switch devices {
        case .all: selected = owners
        case .local: return []
        case let .devices(ids): selected = owners.intersection(ids)
        }
        guard !selected.isEmpty else { return [] }
        let rows = try await engine.store.sessionRows(since: time - SyncSession.retainedSeconds,
                                                       through: time + 300, owners: selected)
        guard !rows.isEmpty else { return [] }
        let local = try await localIdentities(index: index, generation: generation)
        var seen = local
        var output: [DeviceSyncSessionRow] = []
        let needle = query?.trimmingCharacters(in: .whitespacesAndNewlines)
        for (owner, entry) in rows {
            try Task.checkCancellation()
            guard let source = origins[owner] else { continue }
            let row = entry.row(source: source)
            // Dedup before filtering, so changing filters does not resurrect a
            // remote copy of a session that this Mac has.
            guard seen.insert(SyncSessionIdentity(row.summary)).inserted, filter.matches(row.summary) else { continue }
            if let needle, !needle.isEmpty,
               ![entry.title, entry.project, entry.id, entry.model].contains(where: {
                   $0?.range(of: needle, options: .caseInsensitive) != nil
               }) { continue }
            output.append(row)
        }
        return output
    }

    /// One typed query for local and synchronized sessions. The store
    /// supplies local FTS matches; peer search covers metadata.
    public func query(index: SessionIndexStore?, generation: UInt64, text: String? = nil,
                      filter: SessionQueryFilter = .init(), offset: Int = 0, limit: Int = 50,
                      now: Date = Date(), order: SessionSummaryOrder? = nil) async throws -> DeviceSyncSessionPage {
        let local: [SessionSummary]
        // A device filter that leaves this Mac out needs none of its rows.
        if let index, !filter.matchesNothing, await includesLocal(filter.devices) {
            if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let hits = try await index.search(text: text, providers: filter.providers, harnesses: filter.harnesses,
                                                  projectIncludes: filter.projectIncludes, limit: 500)
                local = hits.map(\.summary).filter(SessionVisibleRows.isListed)
            } else {
                local = try await Self.sessionPages(index, filter: filter)
            }
        } else {
            local = []
        }
        return try await combinedPage(local: local, index: index, generation: generation, query: text, filter: filter,
                                      devices: filter.devices, offset: offset, limit: limit, now: now, order: order)
    }

    private static func sessionPages(_ index: SessionIndexStore, filter: SessionQueryFilter, includeHidden: Bool = false) async throws -> [SessionSummary] {
        var rows: [SessionSummary] = []
        var offset = 0
        while true {
            try Task.checkCancellation()
            let page = try await index.summaryPage(providers: filter.providers, harnesses: filter.harnesses,
                since: filter.from, projectIncludes: filter.projectIncludes, excludingProviderVariantPrefix: nil,
                offset: offset, limit: 500)
            rows.append(contentsOf: includeHidden ? page.summaries : page.summaries.filter(SessionVisibleRows.isListed))
            offset += page.summaries.count
            if page.summaries.isEmpty || offset >= page.totalCount { return rows }
        }
    }

    /// Combine native indexed results with synchronized metadata. A caller
    /// can inject local rows, including existing FTS hits, before paging.
    public func combinedPage(local: [SessionSummary], index: SessionIndexStore?, generation: UInt64,
                             query: String? = nil, filter: SessionQueryFilter = .init(),
                             devices: UsageDeviceSelection = .all, offset: Int, limit: Int,
                             now: Date = Date(), order: SessionSummaryOrder? = nil) async throws -> DeviceSyncSessionPage {
        let origins = await origins()
        let thisMac = origins.values.first { !$0.isRemote } ?? .init(deviceID: UsageDeviceSelection.localIdentifier, isRemote: false)
        let includeLocal: Bool
        switch devices {
        case .all, .local: includeLocal = true
        case let .devices(ids): includeLocal = ids.contains(thisMac.deviceID) || ids.contains(UsageDeviceSelection.localIdentifier)
        }
        let known = Set(local.map(SyncSessionIdentity.init))
        let remote = try await remoteRows(index: index, generation: generation, query: query, filter: filter, devices: devices, now: now)
            .filter { !known.contains(SyncSessionIdentity($0.summary)) }
        let localRows = includeLocal ? local.filter(filter.matches).map {
            DeviceSyncSessionRow(summary: $0, source: thisMac, hasTranscript: true)
        } : []
        let result = (localRows + remote).sorted { lhs, rhs in
            guard let order else { return Self.recentFirst(lhs, rhs) }
            return DeviceSyncSessionOrder.precedes(lhs.summary, rhs.summary, order: order)
        }
        let offset = max(0, offset)
        let page = Array(result.dropFirst(offset).prefix(max(0, limit)))
        return .init(rows: page, totalCount: result.count, offset: offset, hasMore: offset < result.count - page.count)
    }

    private func includesLocal(_ devices: UsageDeviceSelection) async -> Bool {
        guard case let .devices(ids) = devices else { return true }
        if ids.contains(UsageDeviceSelection.localIdentifier) { return true }
        return await origins().values.contains { !$0.isRemote && ids.contains($0.deviceID) }
    }

    private func localIdentities(index: SessionIndexStore?, generation: UInt64) async throws -> Set<SyncSessionIdentity> {
        guard let index else { return [] }
        if let cached = localIdentityCache, cached.generation == generation { return cached.identities }
        let rows = try await index.allSummaries()
        try Task.checkCancellation()
        let identities = Set(rows.map(SyncSessionIdentity.init))
        localIdentityCache = (generation, identities)
        return identities
    }

    public static func recentFirst(_ lhs: DeviceSyncSessionRow, _ rhs: DeviceSyncSessionRow) -> Bool {
        let left = lhs.summary.lastActiveAt ?? lhs.summary.createdAt ?? .distantPast
        let right = rhs.summary.lastActiveAt ?? rhs.summary.createdAt ?? .distantPast
        if left != right { return left > right }
        if lhs.isRemote != rhs.isRemote { return !lhs.isRemote }
        return lhs.id < rhs.id
    }
}

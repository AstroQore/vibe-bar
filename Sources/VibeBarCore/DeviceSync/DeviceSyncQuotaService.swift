import Foundation

public actor DeviceSyncQuotaService {
    private let engine: DeviceSyncEngine
    private struct Peer: Sendable {
        var head: Data
        var entries: [SyncQuota.Entry]
    }

    private struct ForecastPeer {
        let head: Data
        let lanes: [String: SyncQuotaForecast.Lane]
    }

    private struct LocalLanes {
        let day: Int64
        let accounts: [DeviceSyncLocalQuota]
        let lanes: [String: SyncQuotaForecast.Lane]
    }

    private var localLanes: LocalLanes?
    private var forecastPeers: [String: ForecastPeer] = [:]
    private var forecastPublication: [String: SyncJSON]?
    private var forecastPublishing = false
    private var forecastPending = false
    private var readForecastRevision: UInt64?
    private var readDay: Int64?
    private var peers: [String: Peer] = [:]
    private var readRevision: UInt64?
    private var readMembers: [DeviceSyncOrigin] = []
    private var readLocal: [DeviceSyncLocalQuota] = []
    private var previousSelection = DeviceSyncQuotaSelection()
    private var pending = false
    private var publishing = false
    private var workspace: String?
    private var didLoadPublication = false
    private var publication: SyncQuota.Record?
    /// The payload last committed, `published_at` left out: what a viewer
    /// reads apart from the time. A change test that only sees the decoded
    /// record cannot tell that a record shed its additions to fit, so the
    /// bytes decide whether a change reaches the Relay.
    private var publishedShape: SyncJSON?

    public init(engine: DeviceSyncEngine) {
        self.engine = engine
    }

    public func detach() {
        workspace = nil
        peers = [:]
        readRevision = nil
        readForecastRevision = nil
        readDay = nil
        forecastPeers = [:]
        localLanes = nil
        forecastPublication = nil
        forecastPending = false
        readMembers = []
        readLocal = []
        previousSelection = .init()
        pending = false
        didLoadPublication = false
        publication = nil
        publishedShape = nil
    }

    public func hasPendingPublication() -> Bool { pending || forecastPending }

    public func read(local: [DeviceSyncLocalQuota], enabled: Bool, now: Date = Date()) async throws -> DeviceSyncQuotaSelection {
        guard enabled, let group = await group(), let time = SyncQuota.seconds(now) else { return .init() }
        let revision = await engine.collectionRevision(SyncQuota.collection)
        let members = ([group.local] + group.peers).map(DeviceSyncOrigin.init)
        let forecastRevision = await engine.collectionRevision(SyncQuotaForecast.collection)
        let day = time / SyncQuotaForecast.day
        if readRevision == revision, readForecastRevision == forecastRevision,
           readMembers == members, readLocal == local, readDay == day { return previousSelection }
        let heads = try await engine.store.visibleHeads(collection: SyncQuota.collection)
        let memberIDs = Set(group.peers.map(\.id))
        peers = peers.filter { memberIDs.contains($0.key) && heads[$0.key] != nil }
        for device in group.peers {
            try Task.checkCancellation()
            guard let head = heads[device.id], peers[device.id]?.head != head else { continue }
            // There is one record per owner. It is not possible to address its
            // encrypted record key from another device.
            let rows = try await engine.store.visible(owner: device.id, collection: SyncQuota.collection,
                                                      limit: 2, maximumPayloadBytes: SyncQuota.limit)
            let entries = rows.count == 1 ? SyncQuota.Record(rows[0], now: time)?.entries ?? [] : []
            peers[device.id] = Peer(head: head, entries: entries)
        }

        var winners: [SyncQuota.Key: DeviceSyncQuotaSnapshot] = [:]
        for device in group.peers.sorted(by: { $0.id < $1.id }) {
            for entry in peers[device.id]?.entries ?? [] where entry.fetchedAt <= time {
                let snapshot = entry.snapshot(source: DeviceSyncOrigin(device))
                if let existing = winners[entry.key], existing.fetchedAt >= snapshot.fetchedAt { continue }
                winners[entry.key] = snapshot
            }
        }

        try await readForecastPeers(group.peers, now: time)
        let localLanes = forecastLanes(local, scalar: group.scalar, device: group.local.id, now: time)
        var matches: [String: DeviceSyncQuotaSnapshot] = [:]
        var shared: [String: DeviceSyncQuotaSnapshot] = [:]
        var evidence: [SubscriptionHistoryKey: DeviceSyncQuotaEvidence] = [:]
        for account in local {
            let hash = SyncQuota.accountHash(account, scalar: group.scalar, device: group.local.id)
            let key = SyncQuota.Key(tool: account.identity.tool, accountHash: hash)
            guard let candidate = winners.removeValue(forKey: key) else { continue }
            let own = SyncQuota.entry(account, scalar: group.scalar, device: group.local.id, now: time)
                .flatMap { $0.buckets.isEmpty ? nil : $0.snapshot(source: DeviceSyncOrigin(group.local)) }
            let selected: DeviceSyncQuotaSnapshot
            if let own, candidate.buckets.isEmpty || own.fetchedAt > candidate.fetchedAt
                || (own.fetchedAt == candidate.fetchedAt && own.source.deviceID < candidate.source.deviceID) {
                selected = own
            } else {
                selected = candidate
                matches[account.identity.id] = candidate
            }
            shared[account.identity.id] = selected
            for bucket in selected.buckets {
                let id = SyncQuotaForecast.laneID(tool: key.tool, account: hash, bucket: bucket.id)
                let lanes = [localLanes[id]].compactMap { $0 }
                    + group.peers.compactMap { forecastPeers[$0.id]?.lanes[id] }
                evidence[.init(accountId: account.identity.id, bucketId: bucket.id)] =
                    SyncQuotaForecast.Lane.merged(lanes, accountID: account.identity.id, now: time)
            }
        }
        readForecastRevision = forecastRevision
        readDay = day
        readRevision = revision
        readMembers = members
        readLocal = local
        previousSelection = .init(localDevice: DeviceSyncOrigin(group.local), preferredRemoteByLocalAccountID: matches,
            remoteOnly: winners.values.sorted { ($0.tool.rawValue, $0.accountHash) < ($1.tool.rawValue, $1.accountHash) },
            sharedSnapshots: shared, forecastEvidence: evidence)
        return previousSelection
    }

    /// `presentation` is how this Mac arranges its quota surfaces and
    /// `sharedPool` which of its accounts it draws as one pool; both travel
    /// with the record for viewers, and a change to either is a change to
    /// publish. The pool is published only when every account it names is in
    /// the record (a member that is not is left out of it).
    public func publish(local: [DeviceSyncLocalQuota], enabled: Bool, presentation: SyncQuotaPresentation? = nil,
                        sharedPool: DeviceSyncQuotaSharedPool? = nil, now: Date = Date()) async throws {
        guard !publishing, let group = await group(), let time = SyncQuota.seconds(now), !publishing else { return }
        publishing = true
        defer { publishing = false }
        if !didLoadPublication {
            let rows = try await engine.publishedRecords(collection: SyncQuota.collection)
            let stored = rows.first { SyncQuota.Record($0, now: time) != nil }
            publication = stored.flatMap { SyncQuota.Record($0, now: time) }
            publishedShape = stored.map(Self.shape)
            didLoadPublication = true
        }
        var entries: [SyncQuota.Key: SyncQuota.Entry] = [:]
        if enabled {
            for account in local {
                guard let entry = SyncQuota.entry(account, scalar: group.scalar, device: group.local.id, now: time),
                      entries[entry.key].map({ $0.fetchedAt < entry.fetchedAt }) ?? true else { continue }
                entries[entry.key] = entry
            }
        }
        let previous = publication?.entries ?? []
        var removed = false
        var changed = false
        for old in previous {
            guard let new = entries[old.key] else { removed = true; continue }
            // `last_attempt_at` alone is not a change; see `Entry.differs`.
            if !new.differs(from: old) || old.fetchedAt > new.fetchedAt {
                entries[old.key] = old
            } else {
                changed = true
            }
        }
        var arrangement = enabled ? presentation : nil
        var pool = enabled ? SyncQuota.sharedPool(sharedPool, local: local, entries: entries,
                                                  scalar: group.scalar, device: group.local.id) : nil
        // Only a record that will exist carries the arrangement.
        if !entries.isEmpty, arrangement != publication?.presentation || pool != publication?.sharedPool { changed = true }
        pending = changed || removed || entries.count > previous.count
        guard pending else { return }
        var deferred = false
        // Account removal has no throttle. For a mixed update, publish the
        // removals immediately and defer the retained/new values to the next tick.
        if let publication, time < publication.publishedAt + SyncQuota.minimumInterval {
            guard removed else { return }
            deferred = changed || entries.keys.contains { key in !previous.contains(where: { $0.key == key }) }
            entries = Dictionary(uniqueKeysWithValues: previous.filter { entries[$0.key] != nil }.map { ($0.key, $0) })
            arrangement = publication.presentation
            // The published decision stays while every account it names does.
            let kept = Set(entries.keys.map { $0.tool.rawValue + "/" + $0.accountHash })
            pool = publication.sharedPool.flatMap { pool in
                ([pool.row, pool.percentFrom].compactMap { $0 } + pool.members).allSatisfy { kept.contains($0.accountID) }
                    ? pool : nil
            }
        }
        let sorted = entries.values.sorted { ($0.tool.rawValue, $0.accountHash) < ($1.tool.rawValue, $1.accountHash) }
        let next = SyncQuota.Record(publishedAt: time, entries: sorted, presentation: arrangement, sharedPool: pool)
        var payload: SyncJSON?
        if !sorted.isEmpty {
            // Product splits are dropped before the record is refused.
            payload = try next.fittedWire()
            try syncRequire(payload != nil, "quota_payload_size")
        }
        // A record that sheds its additions to fit reads back without them,
        // so the change test above sees a difference that the bytes do not
        // carry (after a restart, or while the shed parts move). Nothing a
        // viewer can read changed: keep the payload that is there.
        if let payload, !deferred, Self.shape(payload) == publishedShape {
            // Nothing was committed now: the throttle still counts from the
            // payload that is there.
            publication = SyncQuota.Record(publishedAt: publication?.publishedAt ?? time, entries: sorted,
                                           presentation: arrangement, sharedPool: pool)
            pending = false
            return
        }
        do {
            try await engine.submit(collection: SyncQuota.collection, changes: [
                .init(identifier: SyncQuota.identifier, payload: payload)
            ])
            publication = sorted.isEmpty ? nil : next
            publishedShape = payload.map(Self.shape)
            pending = deferred
        } catch {
            // The Relay may have accepted this commit. Reconcile the outbox
            // and acknowledged writer state before reconsidering the payload.
            didLoadPublication = false
            throw error
        }
    }

    private static func shape(_ payload: SyncJSON) -> SyncJSON { payload.setting("published_at", nil) }

    private func readForecastPeers(_ members: [SyncDeviceInfo], now: Int64) async throws {
        let heads = try await engine.store.visibleHeads(collection: SyncQuotaForecast.collection)
        let memberIDs = Set(members.map(\.id))
        forecastPeers = forecastPeers.filter { memberIDs.contains($0.key) && heads[$0.key] != nil }
        for member in members {
            try Task.checkCancellation()
            guard let head = heads[member.id], forecastPeers[member.id]?.head != head else { continue }
            let rows = try await engine.store.visible(owner: member.id, collection: SyncQuotaForecast.collection,
                                                     limit: SyncQuotaForecast.maximumLanes + 1,
                                                     maximumPayloadBytes: SyncQuotaForecast.maximumBytes)
            var lanes: [String: SyncQuotaForecast.Lane] = [:]
            var duplicates: Set<String> = []
            if rows.count <= SyncQuotaForecast.maximumLanes {
                for row in rows {
                    guard let lane = SyncQuotaForecast.Lane(row, now: now) else { continue }
                    let id = lane.id
                    if lanes.updateValue(lane, forKey: id) != nil { duplicates.insert(id) }
                }
            }
            for duplicate in duplicates { lanes.removeValue(forKey: duplicate) }
            forecastPeers[member.id] = ForecastPeer(head: head, lanes: lanes)
        }
    }

    public func publishForecast(local: [DeviceSyncLocalQuota], enabled: Bool, now: Date = Date()) async throws {
        let collection = SyncQuotaForecast.collection
        guard !forecastPublishing, let group = await group(),
              await engine.collectionKey(collection) != nil, let time = SyncQuota.seconds(now),
              !forecastPublishing else { return }
        forecastPublishing = true
        defer { forecastPublishing = false }
        if !enabled {
            forecastPending = true
            try await engine.clearPublishedCollection(collection)
            forecastPublication = [:]
            forecastPending = false
            return
        }
        if forecastPublication == nil {
            let rows = try await engine.publishedRecords(collection: collection)
            forecastPublication = Dictionary(rows.compactMap { row in
                SyncQuotaForecast.Lane(row, now: time, allowExpired: true).map { ($0.id, row) }
            }, uniquingKeysWith: { first, _ in first })
        }
        let desired = forecastLanes(local, scalar: group.scalar, device: group.local.id, now: time).mapValues(\.wire)
        let previous = forecastPublication ?? [:]
        let deletes = previous.keys.filter { desired[$0] == nil }.sorted()
        let updates = desired.keys.filter { previous[$0] != desired[$0] }.sorted()
        let changed = deletes + updates
        forecastPending = !changed.isEmpty
        do {
            for start in stride(from: 0, to: changed.count, by: SyncQuotaForecast.batchSize) {
                try Task.checkCancellation()
                let batch = changed[start..<min(start + SyncQuotaForecast.batchSize, changed.count)]
                try await engine.submit(collection: collection, changes: batch.map {
                    .init(identifier: $0, payload: desired[$0])
                })
            }
            forecastPublication = desired
            forecastPending = false
        } catch {
            forecastPublication = nil
            throw error
        }
    }

    private func forecastLanes(_ accounts: [DeviceSyncLocalQuota], scalar: Data, device: String,
                               now: Int64) -> [String: SyncQuotaForecast.Lane] {
        let day = now / SyncQuotaForecast.day
        if let localLanes, localLanes.day == day, localLanes.accounts == accounts { return localLanes.lanes }
        var lanes: [String: SyncQuotaForecast.Lane] = [:]
        for account in accounts {
            guard SyncQuota.portableAccountFields(account) != nil,
                  let entry = SyncQuota.entry(account, scalar: scalar, device: device, now: now) else { continue }
            for bucket in entry.buckets {
                guard let evidence = account.evidence[bucket.id] else { continue }
                let lane = SyncQuotaForecast.Lane(tool: entry.tool, account: entry.accountHash,
                                                  bucket: bucket.id, evidence: evidence, now: now)
                guard !lane.points.isEmpty || !lane.cycles.isEmpty else { continue }
                lanes[lane.id] = lane
            }
        }
        let bounded = Dictionary(uniqueKeysWithValues: lanes.keys.sorted().prefix(SyncQuotaForecast.maximumLanes)
            .compactMap { id in lanes[id].map { (id, $0) } })
        localLanes = LocalLanes(day: day, accounts: accounts, lanes: bounded)
        return bounded
    }

    private func group() async -> (local: SyncDeviceInfo, peers: [SyncDeviceInfo], scalar: Data)? {
        guard let current = await engine.context, let scalar = await engine.collectionKey(SyncQuota.collection) else { return nil }
        let devices = await engine.devices()
        guard let local = devices.first(where: \.isLocal), local.id == current.device else { return nil }
        if workspace != current.workspace {
            detach()
            workspace = current.workspace
        }
        return (local, devices.filter { !$0.isLocal && $0.state != .revoked }, scalar)
    }
}

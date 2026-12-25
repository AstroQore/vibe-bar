import Foundation

public actor DeviceSyncQuotaService {
    private let engine: DeviceSyncEngine
    private struct Peer: Sendable {
        var head: Data
        var entries: [SyncQuota.Entry]
        var accountTags: [String: String]?
    }

    private struct ForecastPeer {
        let head: Data
        let lanes: [String: SyncQuotaForecast.Lane]
    }

    private struct LocalLanes {
        let time: Int64
        let day: Int64
        let nextExpiration: Int64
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
    private var readAt: Int64?
    private var nextReadChange = Int64.max
    private var peers: [String: Peer] = [:]
    private var readRevision: UInt64?
    private struct QuotaMember: Equatable {
        let origin: DeviceSyncOrigin
        let role: SyncDeviceRole?
    }
    private var readMembers: [QuotaMember] = []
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
    // Local-only writer metadata. Both values are existing quota HMACs.
    private var publicationAccounts: [String: String] = [:]
    private static let publicationAccountsKey = "quota_publication_accounts"

    public init(engine: DeviceSyncEngine) {
        self.engine = engine
    }

    public func detach() {
        workspace = nil
        peers = [:]
        readRevision = nil
        readForecastRevision = nil
        readDay = nil
        readAt = nil
        nextReadChange = .max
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
        publicationAccounts = [:]
    }

    public func hasPendingPublication() -> Bool { pending || forecastPending }

    public func read(local: [DeviceSyncLocalQuota], enabled: Bool, now: Date = Date()) async throws -> DeviceSyncQuotaSelection {
        guard enabled, let group = await group(), let time = SyncQuota.seconds(now) else { return .init() }
        let revision = await engine.collectionRevision(SyncQuota.collection)
        let members = ([group.local] + group.peers).map {
            QuotaMember(origin: DeviceSyncOrigin($0), role: $0.role)
        }
        let forecastRevision = await engine.collectionRevision(SyncQuotaForecast.collection)
        let day = time / SyncQuotaForecast.day
        if readRevision == revision, readForecastRevision == forecastRevision,
           readMembers == members, readLocal == local, readDay == day,
           let readAt, readAt <= time, time < nextReadChange { return previousSelection }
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
            let tags = rows.count == 1 ? SyncQuotaReceipt.accountTags(rows[0]) : nil
            peers[device.id] = Peer(head: head, entries: entries.filter { !RetiredQuotaProviders.contains($0.tool) },
                                    accountTags: tags)
        }

        var nextChange = Int64.max
        var winners: [SyncQuota.Key: DeviceSyncQuotaSnapshot] = [:]
        for device in group.peers.sorted(by: { $0.id < $1.id }) {
            for entry in peers[device.id]?.entries ?? [] where SyncQuota.isRecent(entry.fetchedAt, now: time) {
                if entry.fetchedAt > time {
                    nextChange = min(nextChange, entry.fetchedAt)
                    continue
                }
                nextChange = min(nextChange, SyncQuota.expiresAt(entry.fetchedAt))
                let snapshot = entry.snapshot(source: DeviceSyncOrigin(device))
                if let existing = winners[entry.key], existing.fetchedAt >= snapshot.fetchedAt { continue }
                winners[entry.key] = snapshot
            }
        }

        try await readForecastPeers(group.peers, now: time)
        var matches: [String: DeviceSyncQuotaSnapshot] = [:]
        var shared: [String: DeviceSyncQuotaSnapshot] = [:]
        var evidence: [SubscriptionHistoryKey: DeviceSyncQuotaEvidence] = [:]
        var boundReadingIDs: [String: UUID] = [:]
        for account in local {
            let hash = SyncQuota.accountHash(account, scalar: group.scalar, device: group.local.id)
            let key = SyncQuota.Key(tool: account.identity.tool, accountHash: hash)
            guard let candidate = winners.removeValue(forKey: key) else { continue }
            let ownEntry = SyncQuota.entry(account, scalar: group.scalar, device: group.local.id, now: time)
            let own = ownEntry.flatMap { entry -> DeviceSyncQuotaSnapshot? in
                guard !entry.buckets.isEmpty else { return nil }
                return entry.snapshot(source: DeviceSyncOrigin(group.local))
            }
            let selected: DeviceSyncQuotaSnapshot
            if let own, candidate.buckets.isEmpty || own.fetchedAt > candidate.fetchedAt
                || (own.fetchedAt == candidate.fetchedAt && own.source.deviceID < candidate.source.deviceID) {
                selected = own
            } else {
                selected = candidate
                matches[account.identity.id] = candidate
            }
            shared[account.identity.id] = selected
            if account.trustedIntervals != nil, let readingID = account.snapshot?.readingID {
                boundReadingIDs[account.identity.id] = readingID
            }
            for bucket in selected.buckets {
                let id = SyncQuotaForecast.laneID(tool: key.tool, account: hash, bucket: bucket.id)
                // Local evidence never travels through the publication gate.
                let ownLane = account.trustedEvidence(for: bucket.id).map {
                    SyncQuotaForecast.Lane(tool: key.tool, account: hash, bucket: bucket.id, evidence: $0, now: time)
                }
                let lanes = [ownLane].compactMap { $0 } + group.peers.compactMap { forecastPeers[$0.id]?.lanes[id] }
                evidence[.init(accountId: account.identity.id, bucketId: bucket.id)] =
                    SyncQuotaForecast.Lane.merged(lanes, accountID: account.identity.id, now: time)
            }
        }
        let capacitySources = try await capacitySources(local: local, group: group, heads: heads, time: time)
        readForecastRevision = forecastRevision
        readDay = day
        readAt = time
        nextReadChange = nextChange
        readRevision = revision
        readMembers = members
        readLocal = local
        previousSelection = .init(localDevice: DeviceSyncOrigin(group.local), preferredRemoteByLocalAccountID: matches,
            remoteOnly: winners.values.sorted { ($0.tool.rawValue, $0.accountHash) < ($1.tool.rawValue, $1.accountHash) },
            sharedSnapshots: shared, forecastEvidence: evidence).bindingReadings(boundReadingIDs).bindingCapacitySources(capacitySources)
        return previousSelection
    }

    private func capacitySources(
        local: [DeviceSyncLocalQuota], group: (local: SyncDeviceInfo, peers: [SyncDeviceInfo], scalar: Data),
        heads: [String: Data], time: Int64
    ) async throws -> [String: QuotaCapacitySources] {
        let full = Set(group.peers.filter { $0.role == .full }.map(\.id))
        let writers = Set(group.peers.filter { $0.role == .writer }.map(\.id))
        let received = try await engine.store.quotaReceipts(owners: full, matchingHeads: heads)
        let localEntries = local.compactMap {
            SyncQuota.publishableEntry($0, scalar: group.scalar, device: group.local.id, now: time)
        }
        var sources: [String: QuotaCapacitySources] = [:]
        for account in local {
            guard let snapshot = account.snapshot, SyncQuota.portableAccountFields(account) != nil else { continue }
            let tool = account.identity.tool
            let tag = SyncQuota.accountHash(account, scalar: group.scalar, device: group.local.id)
            let own = localEntries.filter { $0.tool == tool }
            let provider = tool.rawValue
            let writerMatch = own.count == 1 && own[0].accountHash == tag && !own[0].extras.deviceLocal
                && full.isSubset(of: received.completeOwners)
                && full.allSatisfy { device in
                    guard let current = peers[device]?.accountTags else { return false }
                    return current[provider].map { $0 == tag } ?? true
                }
            sources[account.identity.id] = .init(reading: .init(snapshot), provider: provider, tag: tag,
                fullDevices: full, receipts: received.versions, writerDevices: writers, writersMatchCurrentAccounts: writerMatch)
        }
        return sources
    }

    /// `presentation` is how this Mac arranges its quota surfaces and
    /// `sharedPool` which of its accounts it draws as one pool; both travel
    /// with the record for viewers, and a change to either is a change to
    /// publish. The pool is published only when every account it names is in
    /// the record (a member that is not is left out of it).
    private static let legacyForecastTagsKey = "quota_legacy_forecast_tags"

    /// Freeze the acknowledged pre-migration tags before this version can
    /// withdraw a lane while it waits for the provider's first trusted read.
    private func legacyForecastTags() async throws -> Set<String> {
        if let saved = try await engine.store.metadata(Self.legacyForecastTagsKey)?.items {
            return Set(saved.compactMap(\.text))
        }
        guard let context = await engine.context else { throw SyncProtocolError("quota_context_unavailable") }
        let rows = try await engine.store.writerRecords(collection: SyncQuotaForecast.collection, owner: context.device)
        let tags = Set(try rows.compactMap { row -> String? in
            guard let payload = try context.identity.decrypt(row),
                  let tool = payload["provider"]?.text, let tag = payload["account"]?.text else { return nil }
            return tool + "/" + tag
        })
        try await engine.store.setMetadata(Self.legacyForecastTagsKey, .array(tags.sorted().map(SyncJSON.string)))
        return tags
    }

    public func hasPublishedForecastLane(tool: ToolType, email: String) async -> Bool? {
        guard let scalar = await engine.collectionKey(SyncQuota.collection),
              let tags = try? await legacyForecastTags() else { return nil }
        let hash = SyncQuota.accountHash(tool: tool, fields: [.text("email"), .text(email)], scalar: scalar)
        return tags.contains(tool.rawValue + "/" + hash)
    }

    public func publish(local: [DeviceSyncLocalQuota], enabled: Bool, presentation: SyncQuotaPresentation? = nil,
                        sharedPool: DeviceSyncQuotaSharedPool? = nil, identityReady: Bool = true,
                        now: Date = Date()) async throws {
        guard identityReady, !publishing, let group = await group(), let time = SyncQuota.seconds(now), !publishing else { return }
        publishing = true
        defer { publishing = false }
        if !didLoadPublication {
            let rows = try await engine.publishedRecords(collection: SyncQuota.collection)
            let stored = rows.first { SyncQuota.Record($0, now: time) != nil }
            publication = stored.flatMap { SyncQuota.Record($0, now: time) }
            publishedShape = stored.map(Self.shape)
            publicationAccounts = try await engine.store.metadata(Self.publicationAccountsKey)?
                .dictionary?.reduce(into: [:]) { $0[$1.key.text] = $1.value.text } ?? [:]
            didLoadPublication = true
        }
        var entries: [SyncQuota.Key: SyncQuota.Entry] = [:]
        var desiredAccounts: [String: String] = [:]
        var replacements: [String: SyncQuota.Key] = [:]
        var knownAccounts = publicationAccounts
        if enabled {
            for account in local {
                guard let entry = SyncQuota.publishableEntry(account, scalar: group.scalar, device: group.local.id, now: time),
                      entries[entry.key].map({ $0.fetchedAt < entry.fetchedAt }) ?? true else { continue }
                entries[entry.key] = entry
                let localHash = SyncQuota.deviceLocalAccountHash(account, scalar: group.scalar, device: group.local.id)
                desiredAccounts[entry.accountHash] = localHash
                replacements[localHash] = entry.key
                // Before this version a writer may have no metadata yet.
                knownAccounts[localHash] = localHash
                if let email = account.lastTrustedEmail {
                    let hash = SyncQuota.accountHash(tool: entry.tool, fields: [.text("email"), .text(email)],
                                                     scalar: group.scalar)
                    if knownAccounts[hash] == nil { knownAccounts[hash] = localHash }
                }
            }
        }
        let previous = publication?.entries ?? []
        var removed = false
        var changed = false
        var retagged: Set<SyncQuota.Key> = []
        var switchedSubject = false
        let localCounts = Dictionary(grouping: local, by: { $0.identity.tool }).mapValues(\.count)
        for old in previous {
            guard let new = entries[old.key] else {
                if let localHash = knownAccounts[old.accountHash], let replacement = replacements[localHash] {
                    retagged.insert(old.key)
                    switchedSubject = switchedSubject || (old.accountHash != localHash && replacement.accountHash != localHash)
                    if !SyncQuota.isRecent(old.fetchedAt, now: time) { switchedSubject = true }
                } else if knownAccounts[old.accountHash] == nil, localCounts[old.tool] == 1,
                          previous.filter({ $0.tool == old.tool }).count == 1,
                          entries.keys.contains(where: { $0.tool == old.tool }),
                          SyncQuota.isRecent(old.fetchedAt, now: time) {
                    retagged.insert(old.key)
                } else {
                    removed = true
                }
                continue
            }
            guard SyncQuota.isRecent(old.fetchedAt, now: time) else { removed = true; continue }
            // `last_attempt_at` alone is not a change; see `Entry.differs`.
            if !new.differs(from: old) || old.fetchedAt > new.fetchedAt {
                entries[old.key] = old
            } else {
                changed = true
            }
        }
        func withRetiredProviders(_ presentation: SyncQuotaPresentation?) -> SyncQuotaPresentation {
            var result = presentation ?? SyncQuotaPresentation()
            result.hiddenProviders = (result.hiddenProviders ?? []).union(RetiredQuotaProviders.tools)
            return result
        }
        var arrangement = enabled ? withRetiredProviders(presentation) : nil
        let localGrok = local.first { $0.identity.tool == .grok }?.snapshot
        let unified = XSubscriptionPolicy.isUnified(grok: localGrok)
        let decision = localGrok?.xSubscription == false && sharedPool?.name == SyncQuotaSharedPool.xSubscriptionName
            && sharedPool?.percentFrom == nil ? nil : sharedPool
        var pool = enabled ? SyncQuota.sharedPool(decision, local: local, entries: entries,
                                                  scalar: group.scalar, device: group.local.id) : nil
        // Only a record that will exist carries the arrangement.
        if !entries.isEmpty, arrangement != publication?.presentation || pool != publication?.sharedPool { changed = true }
        pending = changed || removed || !retagged.isEmpty || entries.count > previous.count
        guard pending else { return }
        var deferred = false
        // Account removal has no throttle. For a mixed update, publish the
        // removals immediately and defer the retained/new values to the next tick.
        let replacesCursorWithGrok = unified && pool?.row.tool == .grok
            && previous.contains { $0.tool == .cursor && entries[$0.key] == nil }
            && !previous.contains { old in
                old.tool == .grok && entries[old.key] != nil && SyncQuota.isRecent(old.fetchedAt, now: time)
            }
        let exitsUnifiedPool = localGrok?.xSubscription == false && pool != publication?.sharedPool
            && publication?.sharedPool?.name == SyncQuotaSharedPool.xSubscriptionName
            && publication?.sharedPool?.percentFrom == nil
        let replacesExpired = previous.contains { entries[$0.key] != nil && !SyncQuota.isRecent($0.fetchedAt, now: time) }
        if let publication, time < publication.publishedAt + SyncQuota.minimumInterval,
           !replacesCursorWithGrok, !exitsUnifiedPool, !replacesExpired, !switchedSubject {
            guard removed else { return }
            let retained = previous.filter {
                (entries[$0.key] != nil || retagged.contains($0.key)) && SyncQuota.isRecent($0.fetchedAt, now: time)
            }
            deferred = changed || !retagged.isEmpty || entries.count > retained.count
            entries = Dictionary(uniqueKeysWithValues: retained.map { ($0.key, $0) })
            arrangement = enabled ? withRetiredProviders(publication.presentation) : nil
            // Keep the previous pool when all its rows survive. When Cursor
            // leaves a unified pool, derive the current Grok-only decision
            // from the retained entries before deferring the other changes.
            let kept = Set(entries.keys.map { $0.tool.rawValue + "/" + $0.accountHash })
            pool = publication.sharedPool.flatMap { pool in
                guard localGrok?.xSubscription != false || pool.row.tool != .grok else { return nil as SyncQuotaSharedPool? }
                return ([pool.row, pool.percentFrom].compactMap { $0 } + pool.members).allSatisfy { kept.contains($0.accountID) }
                    ? pool : nil
            } ?? SyncQuota.sharedPool(decision, local: local, entries: entries,
                                     scalar: group.scalar, device: group.local.id)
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
        // Persist both sides before submission. If the process exits in the
        // submit, the acknowledged record decides which of the keys was kept.
        var associations: [String: String] = [:]
        for entry in previous + sorted {
            associations[entry.accountHash] = desiredAccounts[entry.accountHash] ?? knownAccounts[entry.accountHash]
        }
        if associations != publicationAccounts {
            try await engine.store.setMetadata(Self.publicationAccountsKey, .object(Dictionary(
                uniqueKeysWithValues: associations.map { (SyncJSONKey($0.key), .string($0.value)) }
            )))
            publicationAccounts = associations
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

    public func publishForecast(local: [DeviceSyncLocalQuota], enabled: Bool, identityReady: Bool = true,
                                now: Date = Date()) async throws {
        let collection = SyncQuotaForecast.collection
        guard identityReady, !forecastPublishing, let group = await group(),
              await engine.collectionKey(collection) != nil, let time = SyncQuota.seconds(now),
              !forecastPublishing else { return }
        forecastPublishing = true
        defer { forecastPublishing = false }
        if forecastPublication == nil { _ = try await legacyForecastTags() }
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
        let desired = forecastLanes(local, scalar: group.scalar, device: group.local.id, now: time).lanes.mapValues(\.wire)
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
                               now: Int64) -> LocalLanes {
        let day = now / SyncQuotaForecast.day
        if let localLanes, localLanes.day == day, localLanes.accounts == accounts,
           localLanes.time <= now, now < localLanes.nextExpiration { return localLanes }
        var nextExpiration = Int64.max
        var lanes: [String: SyncQuotaForecast.Lane] = [:]
        for account in accounts {
            guard SyncQuota.portableAccountFields(account) != nil,
                  let entry = SyncQuota.publishableEntry(account, scalar: scalar, device: device, now: now)
            else { continue }
            nextExpiration = min(nextExpiration, SyncQuota.expiresAt(entry.fetchedAt))
            for bucket in entry.buckets {
                guard let evidence = account.trustedEvidence(for: bucket.id) else { continue }
                let lane = SyncQuotaForecast.Lane(tool: entry.tool, account: entry.accountHash,
                                                  bucket: bucket.id, evidence: evidence, now: now)
                guard !lane.points.isEmpty || !lane.cycles.isEmpty else { continue }
                lanes[lane.id] = lane
            }
        }
        let bounded = Dictionary(uniqueKeysWithValues: lanes.keys.sorted().prefix(SyncQuotaForecast.maximumLanes)
            .compactMap { id in lanes[id].map { (id, $0) } })
        let result = LocalLanes(time: now, day: day, nextExpiration: nextExpiration, accounts: accounts, lanes: bounded)
        localLanes = result
        return result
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

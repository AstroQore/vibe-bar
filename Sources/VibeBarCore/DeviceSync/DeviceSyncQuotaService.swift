import Foundation

public actor DeviceSyncQuotaService {
    private let engine: DeviceSyncEngine
    private struct Peer: Sendable {
        var head: Data
        var entries: [SyncQuota.Entry]
    }

    private var peers: [String: Peer] = [:]
    private var readRevision: UInt64?
    private var readMembers: [SyncDeviceInfo] = []
    private var readLocal: [DeviceSyncLocalQuota] = []
    private var previousSelection = DeviceSyncQuotaSelection()
    private var pending = false
    private var publishing = false
    private var workspace: String?
    private var didLoadPublication = false
    private var publication: SyncQuota.Record?

    public init(engine: DeviceSyncEngine) {
        self.engine = engine
    }

    public func detach() {
        workspace = nil
        peers = [:]
        readRevision = nil
        readMembers = []
        readLocal = []
        previousSelection = .init()
        pending = false
        didLoadPublication = false
        publication = nil
    }

    public func hasPendingPublication() -> Bool { pending }

    public func read(local: [DeviceSyncLocalQuota], enabled: Bool, now: Date = Date()) async throws -> DeviceSyncQuotaSelection {
        guard enabled, let group = await group(), let time = SyncQuota.seconds(now) else { return .init() }
        let revision = await engine.collectionRevision(SyncQuota.collection)
        let members = [group.local] + group.peers
        if readRevision == revision, readMembers == members, readLocal == local { return previousSelection }
        let heads = try await engine.store.visibleHeads(collection: SyncQuota.collection)
        let memberIDs = Set(group.peers.map(\.id))
        peers = peers.filter { memberIDs.contains($0.key) && heads[$0.key] != nil }
        for device in group.peers {
            try Task.checkCancellation()
            guard let head = heads[device.id], peers[device.id]?.head != head else { continue }
            // There is one record per owner. It is not possible to address its
            // encrypted record key from another device.
            let rows = try await engine.store.visible(owner: device.id, collection: SyncQuota.collection)
            let entries = rows.count == 1 ? SyncQuota.Record(rows[0], now: time)?.entries ?? [] : []
            peers[device.id] = Peer(head: head, entries: entries)
        }

        var winners: [SyncQuota.Key: DeviceSyncQuotaSnapshot] = [:]
        for device in group.peers.sorted(by: { $0.id < $1.id }) {
            for entry in peers[device.id]?.entries ?? [] {
                let snapshot = entry.snapshot(source: DeviceSyncOrigin(device))
                if let existing = winners[entry.key], existing.fetchedAt >= snapshot.fetchedAt { continue }
                winners[entry.key] = snapshot
            }
        }

        var matches: [String: DeviceSyncQuotaSnapshot] = [:]
        for account in local {
            let hash = SyncQuota.accountHash(account, scalar: group.scalar, device: group.local.id)
            guard let candidate = winners.removeValue(forKey: .init(tool: account.identity.tool, accountHash: hash)),
                  account.snapshot.map({ $0.queriedAt < candidate.fetchedAt || !$0.hasUsageData }) ?? true else { continue }
            matches[account.identity.id] = candidate
        }
        readRevision = revision
        readMembers = members
        readLocal = local
        previousSelection = .init(localDevice: DeviceSyncOrigin(group.local), preferredRemoteByLocalAccountID: matches,
            remoteOnly: winners.values.sorted { ($0.tool.rawValue, $0.accountHash) < ($1.tool.rawValue, $1.accountHash) })
        return previousSelection
    }

    public func publish(local: [DeviceSyncLocalQuota], enabled: Bool, now: Date = Date()) async throws {
        guard !publishing, let group = await group(), let time = SyncQuota.seconds(now), !publishing else { return }
        publishing = true
        defer { publishing = false }
        if !didLoadPublication {
            let rows = try await engine.publishedRecords(collection: SyncQuota.collection)
            publication = rows.compactMap { SyncQuota.Record($0, now: time) }.first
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
            if old.sameValues(as: new) || old.fetchedAt > new.fetchedAt {
                entries[old.key] = old
            } else {
                changed = true
            }
        }
        pending = changed || removed || entries.count > previous.count
        guard pending else { return }
        var deferred = false
        // Account removal has no throttle. For a mixed update, publish the
        // removals immediately and defer the retained/new values to the next tick.
        if let publication, time < publication.publishedAt + SyncQuota.minimumInterval {
            guard removed else { return }
            deferred = changed || entries.keys.contains { key in !previous.contains(where: { $0.key == key }) }
            entries = Dictionary(uniqueKeysWithValues: previous.filter { entries[$0.key] != nil }.map { ($0.key, $0) })
        }
        let sorted = entries.values.sorted { ($0.tool.rawValue, $0.accountHash) < ($1.tool.rawValue, $1.accountHash) }
        let next = SyncQuota.Record(publishedAt: time, entries: sorted)
        let payload = sorted.isEmpty ? nil : next.wire
        if let payload {
            try syncRequire(sorted.count <= SyncQuota.maximumAccounts && (try payload.encoded().count) <= SyncQuota.limit,
                            "quota_payload_size")
        }
        do {
            try await engine.submit(collection: SyncQuota.collection, changes: [
                .init(identifier: SyncQuota.identifier, payload: payload)
            ])
            publication = sorted.isEmpty ? nil : next
            pending = deferred
        } catch {
            // The Relay may have accepted this commit. Reconcile the outbox
            // and acknowledged writer state before reconsidering the payload.
            didLoadPublication = false
            throw error
        }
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

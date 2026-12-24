import Foundation

extension DeviceSyncEngine {
    struct LegacyForwardingControls: Sendable {
        let subjects: [String: UsageSummaryInput.SubjectRevision]
        let chains: [String: [UsageSummaryInput.SubjectRevision]]
        let paused: Set<String>
        let handoffs: [String: Int64]
    }

    func legacyForwardingWriter(now: Int64) async throws -> LegacyUsageForwarding.Writer {
        try await exclusive {
            let current = try await self.legacyForwardingMember()
            var refused = false
            do { try await self.flush("usage") }
            catch SyncRelayError.storagePressure { refused = true }
            let head = try await self.store.head(.init(workspace: current.workspace, collection: "usage", owner: current.device),
                                                 phase: .writer)
            return try await .init(binding: .init(workspace: current.workspace, owner: current.device, reset: head?.base ?? 0),
                                   head: head?.number, complete: head?.complete ?? false,
                                   receipts: self.store.publishedUsage(now: now), refused: refused)
        }
    }

    func submitLegacyUsage(_ changes: [SyncMutation], boundTo binding: LegacyUsageForwarding.Binding,
                           expectedHead: Int64, complete: Bool, shareEpoch: String? = nil) async throws {
        try await exclusive {
            let current = try await self.legacyForwardingMember()
            try syncRequire(current.workspace == binding.workspace && current.device == binding.owner, "legacy_scope")
            try await self.flush("usage")
            let head = try await self.store.head(.init(workspace: current.workspace, collection: "usage", owner: current.device),
                                                 phase: .writer)
            try syncRequire((head?.base ?? 0) == binding.reset && (head?.number ?? 0) == expectedHead, "legacy_scope")
            // Flush only replays an already-signed envelope. Everything
            // below this point would create a new signature.
            try await self.authorizeLegacyUsage(changes, current: current, complete: complete, shareEpoch: shareEpoch)
            let pending = try await self.makeCommit("usage", work: Self.plaintext(changes, reset: false, complete: complete))
            try await self.store.save(pending)
            try await self.send(pending)
        }
    }

    private func authorizeLegacyUsage(_ changes: [SyncMutation], current: Context, complete: Bool,
                                      shareEpoch: String?) async throws {
        let controls = try await legacyForwardingControls(now: timing.wallSeconds())
        let journal = try await store.legacyUsageJournal()
        let planned = journal?["coverage"]
        let cleanupPlan = planned.flatMap(UsageSummaryInput.coverage)
        var withdrawalChanges: [String: SyncJSON] = [:]
        if let cleanupPlan, cleanupPlan.state == "withdrawn", cleanupPlan.factCount == 0 {
            let coverageID = "v1cov/\(cleanupPlan.via)"
            for row in journal?["chunks"]?.items?.flatMap({ $0.items ?? [] }) ?? [] {
                guard let id = row["id"]?.text, Self.legacyUsageVia(id) == cleanupPlan.via,
                      withdrawalChanges[id] == nil else { throw SyncProtocolError("legacy_sharing_changed") }
                let allowed = id == coverageID
                    ? row["deleted"] == .bool(false) && row["payload"] == planned
                    : row["deleted"] == .bool(true)
                try syncRequire(allowed, "legacy_sharing_changed")
                withdrawalChanges[id] = row
            }
        }
        var closingVia: String?
        for change in changes {
            guard let via = Self.legacyUsageVia(change.identifier) else { throw SyncProtocolError("legacy_scope") }
            let coverageID = "v1cov/\(via)"
            if let payload = change.payload {
                let kind = change.identifier == coverageID ? "usage_legacy_coverage" : "usage_legacy_hour"
                try syncRequire(payload["id"] == .string(change.identifier) && payload["kind"] == .string(kind)
                                && payload["via"] == .string(via) && payload["subject"]?.text != nil,
                                "legacy_scope")
            }
            let archived: SyncJSON?
            if change.payload == nil {
                let key = try SyncCrypto.binary(.string(SyncCrypto.recordKey(current.identity.recordSecret, change.identifier)), 32)
                if let (record, _) = try await store.usageArchivePart(id: change.identifier, key: key, owner: current.device) {
                    archived = try current.identity.decrypt(record)
                } else {
                    archived = nil
                }
            } else {
                archived = nil
            }
            let candidates = controls.subjects.values.filter { $0.importer == current.device && $0.legacyProducer == via }
            let uniqueSubject = candidates.count == 1 ? candidates.first?.subject : nil
            guard let subject = change.payload?["subject"]?.text ?? archived?["subject"]?.text
                    ?? (cleanupPlan?.via == via ? cleanupPlan?.subject : nil) ?? uniqueSubject,
                  ((change.payload ?? archived)?["via"]?.text ?? via) == via else {
                throw SyncProtocolError("legacy_sharing_changed")
            }
            let selected = controls.subjects[subject]
            let chain = controls.chains[subject]
            let epoch = chain?.last { !$0.sharing }?.digest ?? chain?.first?.digest
            if selected?.importer == current.device, selected?.legacyProducer == via, selected?.sharing == true,
               !controls.paused.contains(subject), shareEpoch == nil || epoch == shareEpoch { continue }

            // A withdrawn publication can have staged tombstone batches.
            // Authorize only members of the persisted withdrawal plan, and
            // require the completed head to carry its withdrawn coverage.
            guard (selected?.importer == current.device && selected?.legacyProducer == via && selected?.sharing == false)
                    || (controls.paused.contains(subject) && (archived != nil || cleanupPlan?.subject == subject)),
                  let cleanupPlan, cleanupPlan.via == via, cleanupPlan.subject == subject,
                  withdrawalChanges[coverageID] != nil, let allowed = withdrawalChanges[change.identifier],
                  change.payload == nil ? allowed["deleted"] == .bool(true) : allowed["payload"] == change.payload,
                  !complete || changes.contains(where: { $0.identifier == coverageID && $0.payload == planned }) else {
                throw SyncProtocolError("legacy_sharing_changed")
            }
            closingVia = via
        }
        if complete, let via = closingVia {
            let deleting = Set(changes.filter { $0.payload == nil }.map(\.identifier))
            let receipts = try await store.publishedUsage(now: timing.wallSeconds())
            let remaining = receipts.contains { id, receipt in
                id.hasPrefix("v1/\(via)/") && !receipt.digest.isEmpty && !deleting.contains(id)
            }
            try syncRequire(!remaining, "legacy_sharing_changed")
        }
        if changes.isEmpty, try await store.hasLegacyUsageJournal() {
            // A rollback may seal with an empty final chunk only while its
            // originating subject still shares. An empty batch cannot withdraw.
            guard let cleanupPlan, let selected = controls.subjects[cleanupPlan.subject],
                  selected.importer == current.device, selected.legacyProducer == cleanupPlan.via,
                  selected.sharing, !controls.paused.contains(selected.subject) else {
                throw SyncProtocolError("legacy_sharing_changed")
            }
            let chain = controls.chains[selected.subject]
            let epoch = chain?.last { !$0.sharing }?.digest ?? chain?.first?.digest
            try syncRequire(shareEpoch == nil || epoch == shareEpoch, "legacy_sharing_changed")
        }
    }

    private func legacyForwardingMember(writing: Bool = true) async throws -> Context {
        let current = try await member(writing: writing)
        try syncRequire(legacyUsageEnabled && allowLoopback &&
            current.configuration.origin.url.host == "127.0.0.1", "legacy_forwarding_disabled")
        try Self.requireFull(current)
        return current
    }

    func legacyForwardingControls(now: Int64) async throws -> LegacyForwardingControls {
        let current = try await legacyForwardingMember(writing: false)
        let pin = current.pin!
        let roster = pin.latest!
        let full = roster.devices.values.filter { $0.kind == .full }
        let heads = try await store.visibleHeads(collection: SyncCollection.usageSummary)
        var owners: Set<String> = []
        var unavailable: Set<String> = []
        for owner in full {
            let head = try heads[owner.id].map { try SyncHead(SyncJSON.parse($0)) }
            if SyncUsageSummary.unavailable(owner, collection: SyncCollection.usageSummary, verified: head) {
                unavailable.insert(owner.id)
            } else if owner.active || (head != nil && head?.checkpoint == owner.last?[SyncCollection.usageSummary]) {
                owners.insert(owner.id)
            }
        }
        let index = try await store.legacyUsageIndex(usageOwners: [], summaryOwners: owners, readHistory: false)
        var claims: [SyncUsageSummary.Claim] = []
        var checkpoints: [String: [SyncUsageSummary.Checkpoint]] = [:]
        var manifests: [SyncUsageSummary.Manifest] = []
        for owner in owners {
            let rows = try await store.visible(owner: owner, collection: SyncCollection.usageSummary,
                                               maximumPayloadBytes: SyncCollection.usageDayPayloadLimit)
            for row in rows {
                switch row["kind"]?.text {
                case "usage_summary_authority":
                    if let claim = try? SyncUsageSummary.Claim(row, owner: owner) { claims.append(claim) }
                case "usage_summary_checkpoint":
                    if let checkpoint = try? SyncUsageSummary.Checkpoint(row) { checkpoints[owner, default: []].append(checkpoint) }
                case "usage_summary_manifest":
                    if let manifest = try? SyncUsageSummary.Manifest(row) { manifests.append(manifest) }
                default: break
                }
            }
        }
        let authority = SyncUsageSummary.authority(claims: claims, checkpoints: checkpoints, manifests: manifests,
                                                    roster: pin, unavailableOwners: unavailable, omittableInputs: [])
        let devices = try await legacyForwardingDevices(roster)
        let observed = try await store.legacyObservedWithdrawals(workspace: current.workspace, owner: current.device)
        let accepted = try await store.acceptedUsageSummary(workspace: current.workspace)
        let states = accepted?.states.compactMap { try? SyncUsageSummary.state($0) } ?? []
        let input = UsageSummaryInput(now: now, pricing: .init(revision: "", digest: ""),
            devices: devices, subjects: index.subjects, handoffs: index.handoffs, validClaims: authority.validClaims,
            reference: .init(states: states), unavailableSummaryOwners: unavailable, observedWithdrawals: observed)
        let selected = SyncUsageSummary.resolve(input)
        return .init(subjects: selected.subjects.selected, chains: selected.subjects.chains,
                     paused: selected.subjects.paused, handoffs: selected.vias.compactMapValues(\.bound))
    }

#if DEBUG
    func debugEnableLegacyUsage() async throws {
        let current = try await member()
        try syncRequire(allowLoopback && current.configuration.origin.url.host == "127.0.0.1",
                        "legacy_forwarding_requires_loopback")
        try Self.requireFull(current)
        legacyUsageDebugScope = (current.workspace, current.device)
        do { try await ensureCurrentCollections() }
        catch {
            legacyUsageDebugScope = nil
            throw error
        }
    }

    func debugShareLegacyHistory(workspace: UUID, producer: UUID, name: String, timeZone: String,
                                 enabled: Bool, now: Int64) async throws {
        let current = try await legacyForwardingMember()
        try await pull()
        let controls = try await legacyForwardingControls(now: now)
        let ws = workspace.uuidString.lowercased()
        let via = producer.uuidString.lowercased()
        let subject = UsageSummaryInput.subjectID(workspace: ws, producer: via)
        let previous = controls.subjects[subject]
        if previous?.sharing == enabled || (previous == nil && !enabled) { return }
        if enabled, let previous {
            try syncRequire(previous.importer == current.device && !controls.paused.contains(subject), "legacy_sharing_paused")
        }
        try syncRequire(previous != nil || !controls.paused.contains(subject), "legacy_sharing_paused")
        let revision = (previous?.revision ?? 0) + 1
        let id = "subject/\(subject)/\(revision)"
        let wire: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_subject"), "id": .string(id),
            "subject": .string(subject), "revision": .int(revision), "previous": previous.map { .string($0.digest) } ?? .null,
            "origin": .string("legacy"), "legacy": .object(["workspace": .string(ws), "producer": .string(via)]),
            "importer": .string(previous?.importer ?? current.device), "writer": .null,
            "name": .string(previous?.name ?? name), "time_zone": .string(previous?.timeZone ?? timeZone),
            "sharing": .bool(enabled), "created_at": .int(now)
        ])
        try syncRequire(UsageSummaryInput.subjectRevision(wire, owner: current.device) != nil, "legacy_subject")
        try await submit(collection: SyncCollection.usageSummary, changes: [.init(identifier: id, payload: wire)])
        try await pull()
    }
#endif

    private func legacyForwardingDevices(_ roster: SyncRoster) async throws -> [UsageSummaryInput.Device] {
        var result: [UsageSummaryInput.Device] = []
        for device in roster.devices.values where device.kind == .full || device.isWriter {
            let payload = try await store.visible(owner: device.id, collection: "device", limit: 1).first
            let marker = payload?["replaces"].flatMap { value -> UsageSummaryInput.Marker? in
                guard let via = value["via"]?.text, let hour = value["hour"]?.text.flatMap(UsageSummaryInput.hourValue) else { return nil }
                return .init(via: via, hour: hour)
            }
            result.append(.init(id: device.id, kind: device.kind == .full ? .full : .writer,
                                revoked: !device.active, deviceHeadVerified: payload != nil,
                                marker: marker, timeZone: payload?["time_zone"]?.text, name: payload?["name"]?.text))
        }
        return result
    }
}

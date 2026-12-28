import Foundation

extension DeviceSyncEngine {
    struct LegacyForwardingControls: Sendable {
        let subjects: [String: UsageSummaryInput.SubjectRevision]
        let chains: [String: [UsageSummaryInput.SubjectRevision]]
        let paused: Set<String>
        let grants: [String: SyncUsageSummary.Grant]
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
            let state = try await self.authorizeLegacyUsage(changes, current: current, complete: complete, shareEpoch: shareEpoch)
            let authorization = UsageAuthorityAuthorization.legacyConsent { isolatedStore, sign in
                let mark = try isolatedStore.usageSummaryReadMark(includeDevice: true)
                let accepted = try isolatedStore.acceptedUsageSummary(workspace: current.workspace)?.manifest.digest
                let closed = try isolatedStore.closedUsageGrants(workspace: current.workspace)
                try syncRequire(mark == state.mark && accepted == state.accepted &&
                    closed == state.input.closedGrants,
                                "legacy_sharing_changed")
                return try sign()
            }
            let pending = try await self.makeCommit("usage", work: Self.plaintext(changes, reset: false, complete: complete),
                                                    authorizeUsageAuthority: authorization)
            try await self.store.save(pending)
            try await self.send(pending)
        }
    }

    private func authorizeLegacyUsage(_ changes: [SyncMutation], current: Context, complete: Bool,
                                      shareEpoch: String?) async throws -> UsageDecisionState {
        let state = try await usageDecisionState(current, now: timing.wallSeconds(), allowMissingAccepted: Self.restoringLegacyHead)
        let selected = state.resolved
        let controls = LegacyForwardingControls(subjects: selected.subjects.selected, chains: selected.subjects.chains,
                                                paused: selected.subjects.paused, grants: selected.subjects.grants, handoffs: selected.vias.compactMapValues(\.bound))
        let journal = try await store.legacyUsageJournal()
        if Self.restoringLegacyHead, !usageAvailability.available {
            guard let subject = journal?["coverage"]?["subject"]?.text,
                  changes.allSatisfy({ $0.payload == nil && Self.legacyUsageSubject($0.identifier) == subject })
            else { throw SyncProtocolError("legacy_sharing_changed") }
            return state
        }
        let planned = journal?["coverage"]
        let cleanupPlan = planned.flatMap(UsageSummaryInput.coverage)
        var withdrawalChanges: [String: SyncJSON] = [:]
        if let cleanupPlan, cleanupPlan.state == "withdrawn", cleanupPlan.factCount == 0 {
            let coverageID = "v1cov/\(cleanupPlan.subject)"
            for row in journal?["chunks"]?.items?.flatMap({ $0.items ?? [] }) ?? [] {
                guard let id = row["id"]?.text, Self.legacyUsageSubject(id) == cleanupPlan.subject,
                      withdrawalChanges[id] == nil else { throw SyncProtocolError("legacy_sharing_changed") }
                let allowed = id == coverageID
                    ? row["deleted"] == .bool(false) && row["payload"] == planned
                    : row["deleted"] == .bool(true)
                try syncRequire(allowed, "legacy_sharing_changed")
                withdrawalChanges[id] = row
            }
        }
        var closingSubject: String?
        for change in changes {
            guard let subject = Self.legacyUsageSubject(change.identifier) else { throw SyncProtocolError("legacy_scope") }
            let coverageID = "v1cov/\(subject)"
            if let payload = change.payload {
                let kind = change.identifier == coverageID ? "usage_legacy_coverage" : "usage_legacy_hour"
                try syncRequire(payload["id"] == .string(change.identifier) && payload["kind"] == .string(kind)
                                && payload["subject"] == .string(subject),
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
            let selected = controls.subjects[subject]
            guard let via = selected?.legacyProducer ?? (cleanupPlan?.subject == subject ? cleanupPlan?.via : nil),
                  (change.payload ?? archived).map({ $0["subject"] == .string(subject) && $0["via"] == .string(via) }) ?? true else {
                throw SyncProtocolError("legacy_sharing_changed")
            }
            let epoch = controls.grants[subject]?.generation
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
            closingSubject = subject
        }
        if complete, let subject = closingSubject {
            let deleting = Set(changes.filter { $0.payload == nil }.map(\.identifier))
            let receipts = try await store.publishedUsage(now: timing.wallSeconds())
            let remaining = receipts.contains { id, receipt in
                id.hasPrefix("v1/\(subject)/") && !receipt.digest.isEmpty && !deleting.contains(id)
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
            let epoch = controls.grants[selected.subject]?.generation
            try syncRequire(shareEpoch == nil || epoch == shareEpoch, "legacy_sharing_changed")
        }
        return state
    }

    private func legacyForwardingMember(writing: Bool = true) async throws -> Context {
        let current = try await member(writing: writing)
        if Self.restoringLegacyHead {
            let stopped = try await summaryExplicitlyDisabled()
            try syncRequire(stopped, "legacy_forwarding_disabled")
        } else {
            try syncRequire(legacyUsageEnabled && !usageAuthorityReadsPaused, "legacy_forwarding_disabled")
        }
        try Self.requireFull(current)
        return current
    }

    func legacyForwardingControls(now: Int64) async throws -> LegacyForwardingControls {
        let current = try await legacyForwardingMember(writing: false)
        let selected = try await usageDecisionState(current, now: now, allowMissingAccepted: Self.restoringLegacyHead).resolved
        var handoffs: [String: Int64] = [:]
        let byProducer = Dictionary(grouping: selected.subjects.selected.values.filter { $0.legacyProducer != nil },
                                    by: \.legacyProducer)
        for (via, state) in selected.vias {
            guard let bound = state.bound else { continue }
            if let subject = state.evidence?.subject {
                handoffs[subject] = bound
            } else if let candidates = byProducer[via], candidates.count == 1, let subject = candidates.first {
                handoffs[subject.subject] = bound
            }
        }
        return .init(subjects: selected.subjects.selected, chains: selected.subjects.chains,
                     paused: selected.subjects.paused, grants: selected.subjects.grants, handoffs: handoffs)
    }

#if DEBUG
    func debugEnableLegacyUsage() async throws {
        usageAvailability = .testing
        let current = try await member()
        try syncRequire(allowLoopback && current.configuration.origin.url.host == "127.0.0.1",
                        "legacy_forwarding_requires_loopback")
        try Self.requireFull(current)
        usageSummaryScope = (current.workspace, current.device)
        usageAuthorityReadsPaused = false
        do { try await ensureCurrentCollections() }
        catch {
            usageSummaryScope = nil
            throw error
        }
    }

#endif
    func shareLegacyHistory(workspace: UUID, producer: UUID, name: String, timeZone: String,
                                 enabled: Bool, now: Int64, restoring withdrawal: String? = nil) async throws {
        _ = try await legacyForwardingMember()
        try await pull()
        let subject = UsageSummaryInput.subjectID(workspace: workspace.uuidString.lowercased(), producer: producer.uuidString.lowercased())
        let controls = try await legacyForwardingControls(now: now)
        let selected = controls.subjects[subject]
        if enabled && controls.paused.contains(subject) && withdrawal == nil {
            throw SyncProtocolError("usage_sharing_paused")
        }
        if enabled, let selected, selected.importer != context?.device { throw SyncProtocolError("usage_other_importer") }
        if !controls.paused.contains(subject) && selected?.sharing == enabled || (selected == nil && !enabled) { return }
        let operation: UsageDecisionOperation
        if let selected {
            if enabled {
                guard let withdrawal else { throw SyncProtocolError("usage_decision_withdrawal") }
                operation = .restore(subject: subject, withdrawal: withdrawal)
            } else {
                operation = .withdraw(subject: subject)
            }
        } else {
            operation = .legacyRoot(workspace: workspace, producer: producer, name: name, timeZone: timeZone)
        }
        let plan = try await prepareUsageDecision(operation, now: now)
        _ = try await commitUsageDecision(plan)
    }
}

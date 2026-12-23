import Foundation

/// Driven by the single usage publisher. The engine's writer head is the
/// acknowledgement boundary, and the v1 ledger is only read on this Mac.
struct LegacyUsageForwarding: Sendable {
    let ledger: RemoteUsageLedger
    let engine: DeviceSyncEngine
    let partBudget: Int
    let batchBudget: Int

    struct Binding: Equatable, Sendable {
        let workspace: String
        let owner: String
        let reset: Int64

        var wire: SyncJSON { .array([.string(workspace), .string(owner), .int(reset)]) }
    }

    struct Writer: Sendable {
        let binding: Binding
        let head: Int64?
        let complete: Bool
        let receipts: [String: SyncUsageReceipt]
        let refused: Bool
    }

    private static let stateKey = "usage_legacy_forwarding"
    private static let journalKey = "usage_legacy_journal"
    static let disableWarningKey = "settings.deviceSync.usage.disableClearsForwardedHistory"
    static let clearedHistoryReason = "coverage_missing"

    func recoverBeforeLocalPublication(now: Int64) async throws {
        guard let intent = try await engine.store.metadata(Self.journalKey) else { return }
        let writer = try await engine.legacyForwardingWriter(now: now)
        guard intent["binding"] == writer.binding.wire else {
            try await engine.store.setMetadata(Self.journalKey, nil)
            return
        }
        try await recover(intent, writer: writer, now: now)
    }

    func run(now: Int64) async throws {
        let views = try await engine.legacyForwardingControls(now: now)
        var writer = try await engine.legacyForwardingWriter(now: now)
        var state = try await engine.store.metadata(Self.stateKey) ?? .object([:])
        let sameMembership = state["workspace"] == .string(writer.binding.workspace)
            && state["owner"] == .string(writer.binding.owner)
        if !sameMembership {
            state = .object(["workspace": .string(writer.binding.workspace), "owner": .string(writer.binding.owner)])
        }
        if state["binding"] != writer.binding.wire {
            state = state.setting("binding", writer.binding.wire).setting("progress", .object([:]))
        }
        try await engine.store.setMetadata(Self.stateKey, state)
        if let intent = try await engine.store.metadata(Self.journalKey) {
            if intent["binding"] == writer.binding.wire {
                try await recover(intent, writer: writer, now: now)
                writer = try await engine.legacyForwardingWriter(now: now)
            } else {
                try await engine.store.setMetadata(Self.journalKey, nil)
            }
        }
        // Only our own journal may finish an incomplete usage head.
        guard writer.head == nil || writer.complete else { return }
        for subject in views.subjects.values.sorted(by: { $0.subject < $1.subject }) {
            guard subject.importer == writer.binding.owner, let server = subject.legacyWorkspace.flatMap(UUID.init),
                  let producer = subject.legacyProducer.flatMap(UUID.init), let via = subject.legacyProducer else { continue }
            try Task.checkCancellation()
            let binding = writer.binding
            state = try await engine.store.metadata(Self.stateKey) ?? state
            let saved = state["progress"]?[via]
            let withdrawal = state["withdrawals"]?[subject.subject]?.text
            let chain = views.chains[subject.subject] ?? []
            let restored = withdrawal.map { digest in
                chain.contains { $0.owner == binding.owner && $0.sharing && $0.previous == digest }
            } == true
            let paused = views.paused.contains(subject.subject) || (withdrawal != nil && !restored)
            if !subject.sharing || paused {
                if !subject.sharing {
                    try await saveWithdrawal(subject.digest, subject: subject.subject)
                }
                if saved?["withdrawn"] != .bool(true) {
                    try await withdraw(via: via, subject: subject.subject, writer: writer, now: now)
                    writer = try await engine.legacyForwardingWriter(now: now)
                }
                continue
            }
            if restored { try await saveWithdrawal(nil, subject: subject.subject) }
            if saved?["paused"] == .bool(true) { continue }
            let revision = try await ledger.forwardingRevision()
            let handoff = views.handoffs[via]
            if saved?["revision"] == .int(revision), saved?["withdrawn"] != .bool(true),
               (saved?["next_due"]?.number ?? .max) > now,
               saved?["handoff"] == (handoff.map(SyncJSON.int) ?? .null),
               writer.receipts["v1cov/\(via)"]?.digest.isEmpty == false { continue }

            let snap = try await ledger.forwardingSnapshot(workspace: server, producer: producer,
                                                           through: saved?["revision"]?.number ?? 0)
            let scan = Scan(snapshot: snap, now: now, handoff: handoff)
            let previous = try await engine.usageArchivedPart("v1cov/\(via)")?.payload.flatMap(UsageSummaryInput.coverage)
            let previousPass = previous.flatMap { $0.state == "withdrawn" ? nil : $0 }
            let snapshotSequence = previousPass?.snapshotSequence ?? snap.sequence
            var gaps: [Gap] = []
            if let first = snap.firstSequence, first > 1 {
                gaps.append(.init(from: nil, to: scan.oldest, reason: "before_first_sequence"))
            }
            if snap.stuck {
                gaps.append(.init(from: scan.newest.map { Self.hour($0) } ?? Self.hour(now), to: nil, reason: "v1_stuck"))
            }
            gaps += Self.ranges(Set(scan.excluded.keys), limit: 16 - gaps.count)
                .map { .init(from: $0.from, to: $0.to, reason: "out_of_bounds") }

            let frontier = max(previousPass?.forwardedThrough ?? 0, Self.hour(scan.newest ?? now) + 3600)
            let facts = scan.groups.values.flatMap { $0 }
            let existing = try await existingParts(via: via, writer: writer)
            var desired: [SyncMutation] = []
            for (group, facts) in scan.groups.sorted(by: { ($0.key.hour, $0.key.tool) < ($1.key.hour, $1.key.tool) }) {
                desired += try Self.parts(facts, group: group, via: via, subject: subject.subject, budget: partBudget)
            }
            let ids = Set(desired.map(\.identifier))
            let removed = existing.keys.filter { !ids.contains($0) }.sorted()
            let changed = try desired.filter { try SyncCrypto.sha($0.payload!.encoded()) != writer.receipts[$0.identifier]?.digest }
            let progress: SyncJSON = .object([
                "revision": .int(snap.revision), "next_due": scan.nextDue.map(SyncJSON.int) ?? .null,
                "handoff": handoff.map(SyncJSON.int) ?? .null,
                "difference": Self.encode(scan.difference)
            ])

            // During the first pass, give readers bounded, whole-hour batches.
            // A changed set that reaches back through the frontier is one
            // logical correction so the moving fact never appears twice.
            let priorCoverage = previousPass
            if previousPass == nil || previousPass?.state == "backfilling" {
                let firstHour = previousPass?.forwardedThrough ?? .min
                let touchesPast = changed.contains {
                    Self.partHour($0.identifier).map { $0 < firstHour } ?? true
                } || !removed.isEmpty || snap.dirty.contains { $0.hour < firstHour }
                if !touchesPast {
                    var prefixFacts = existing.values.flatMap(\.facts)
                    var prefixExcluded = previousPass?.outOfBounds ?? 0
                    let newGroups = Dictionary(grouping: changed) { Self.partHour($0.identifier) ?? .max }
                    let hours = Set(newGroups.keys).union(scan.excluded.keys.filter { $0 >= firstHour }).sorted()
                    if hours.count > 1 {
                        var chunk: [SyncMutation] = []
                        var size = 0
                        var limit: Int64?
                        for hour in hours.dropLast() {
                            let items = newGroups[hour] ?? []
                            let bytes = try items.reduce(0) { try $0 + Self.size($1) }
                            if limit != nil, size + bytes > batchBudget { break }
                            chunk += items
                            size += bytes
                            prefixFacts += try items.flatMap { try Self.decodedPart($0).facts }
                            prefixExcluded += scan.excluded[hour] ?? 0
                            limit = hour + 3600
                        }
                        if let limit, let body = Self.coverage(via: via, subject: subject.subject, state: "backfilling",
                            first: snap.firstSequence, snapshot: snapshotSequence, imported: priorCoverage?.importedThrough,
                            frontier: limit, facts: prefixFacts, excluded: prefixExcluded,
                            gaps: gaps.filter { $0.from.map { $0 < limit } ?? true }, now: now) {
                            let pass = try await execute(changes: chunk, coverage: body, writer: writer, progress: nil,
                                source: nil, from: firstHour == .min ? hours[0] : firstHour, previous: priorCoverage, now: now)
                            guard pass else { return }
                            // Leave the remaining snapshot work queued for the next
                            // publisher turn, giving local usage its normal turn.
                            return
                        }
                    }
                }
            }
            guard let coverage = Self.coverage(via: via, subject: subject.subject,
                state: gaps.isEmpty ? "complete" : "gap", first: snap.firstSequence,
                snapshot: snapshotSequence, imported: snap.sequence, frontier: frontier, facts: facts,
                excluded: scan.excluded.values.reduce(0, +), gaps: gaps, now: now) else {
                throw SyncProtocolError("legacy_coverage")
            }
            let dirtyStart = snap.dirty.map(\.hour).min()
            let from = (changed.compactMap { Self.partHour($0.identifier) } + removed.compactMap(Self.partHour)
                + [dirtyStart].compactMap { $0 }).min() ?? priorCoverage?.forwardedThrough ?? Self.hour(scan.oldest ?? now)
            let pass = try await execute(changes: changed + removed.map { .init(identifier: $0, payload: nil) },
                coverage: coverage, writer: writer, progress: progress,
                source: .array([.string(server.uuidString), .string(producer.uuidString), .int(snap.revision)]),
                from: from, previous: priorCoverage, now: now)
            if !pass { return }
            writer = try await engine.legacyForwardingWriter(now: now)
        }
    }

    private func withdraw(via: String, subject: String, writer: Writer, now: Int64) async throws {
        let deletions = writer.receipts.keys.filter { $0.hasPrefix("v1/\(via)/") && writer.receipts[$0]?.digest.isEmpty == false }
            .sorted().map { SyncMutation(identifier: $0, payload: nil) }
        guard let coverage = Self.coverage(via: via, subject: subject, state: "withdrawn", first: nil,
            snapshot: nil, imported: nil, frontier: nil, facts: [], excluded: 0, gaps: [], now: now) else {
            throw SyncProtocolError("legacy_coverage")
        }
        _ = try await execute(changes: deletions, coverage: coverage, writer: writer,
                              progress: .object(["withdrawn": .bool(true)]), source: nil,
                              from: Self.hour(now), previous: nil, now: now)
    }

    private func execute(changes: [SyncMutation], coverage: SyncJSON, writer: Writer, progress: SyncJSON?,
                         source: SyncJSON?, from: Int64, previous: UsageSummaryInput.Coverage?, now: Int64) async throws -> Bool {
        let via = coverage["via"]!.text!
        let id = "v1cov/\(via)"
        let mutations = changes + [.init(identifier: id, payload: coverage)]
        var chunks: [[SyncMutation]] = [[]]
        var size = 0
        for mutation in mutations {
            let bytes = try Self.size(mutation)
            if size + bytes > batchBudget, !chunks[chunks.count - 1].isEmpty {
                size = 0
                chunks.append([])
            }
            chunks[chunks.count - 1].append(mutation)
            size += bytes
        }
        let intent = SyncJSON.object([
            "binding": writer.binding.wire, "start": .int(writer.head ?? 0), "via": .string(via),
            "from": .int(from), "coverage": coverage, "previous": Self.checkpoint(previous),
            "chunks": .array(chunks.map { DeviceSyncEngine.plaintext($0, reset: false, complete: false)["changes"]! }),
            "progress": progress ?? .null, "source": source ?? .null
        ])
        try await engine.store.setMetadata(Self.journalKey, intent)
        return try await recover(intent, writer: writer, now: now)
    }

    @discardableResult
    private func recover(_ intent: SyncJSON, writer: Writer, now: Int64) async throws -> Bool {
        guard let chunks = intent["chunks"]?.items, let base = intent["start"]?.number,
              let via = intent["via"]?.text, let coverage = intent["coverage"], let from = intent["from"]?.number,
              writer.binding.wire == intent["binding"] else { throw SyncProtocolError("legacy_journal") }
        if intent["repair"] == .bool(true) {
            try await pause(intent, writer: writer, now: now)
            return false
        }
        var final = writer
        do {
            if writer.refused { throw SyncRelayError.storagePressure }
            let acknowledged = max(0, min(Int64(chunks.count), (writer.head ?? 0) - base))
            for (index, chunk) in chunks.enumerated() where Int64(index) >= acknowledged {
                guard let changes = chunk.items else { throw SyncProtocolError("legacy_journal") }
                let batch = try changes.map { change -> SyncMutation in
                    guard let id = change["id"]?.text else { throw SyncProtocolError("legacy_journal") }
                    return .init(identifier: id, payload: change["deleted"] == .bool(true) ? nil : change["payload"])
                }
                try await engine.submitLegacyUsage(batch, boundTo: writer.binding,
                    expectedHead: base + Int64(index), complete: index == chunks.count - 1)
            }
            final = try await engine.legacyForwardingWriter(now: now)
        } catch SyncRelayError.storagePressure {
            let repair = intent.setting("repair", .bool(true)).setting("from", .int(from))
            try await engine.store.setMetadata(Self.journalKey, repair)
            try await pause(repair, writer: engine.legacyForwardingWriter(now: now), now: now)
            return false
        }
        let expected = try SyncCrypto.sha(coverage.encoded())
        guard final.binding == writer.binding, final.complete, final.receipts["v1cov/\(via)"]?.digest == expected else {
            throw SyncProtocolError("legacy_unconfirmed_coverage")
        }
        if let progress = intent["progress"], progress != .null {
            try await saveProgress(progress, via: via)
        }
        if let source = intent["source"]?.items, source.count == 3,
           let workspace = source[0].text.flatMap(UUID.init), let producer = source[1].text.flatMap(UUID.init),
           let revision = source[2].number {
            try await ledger.confirmForwardingSnapshot(workspace: workspace, producer: producer, revision: revision)
        }
        try await engine.store.setMetadata(Self.journalKey, nil)
        return true
    }

    private func pause(_ intent: SyncJSON, writer: Writer, now: Int64) async throws {
        guard let via = intent["via"]?.text, let intended = intent["coverage"],
              let subject = intended["subject"]?.text, let from = intent["from"]?.number else {
            throw SyncProtocolError("legacy_journal")
        }
        let prior = intent["previous"]
        let actual = try await existingParts(via: via, writer: writer).values.flatMap(\.facts)
        // A mixed re-split can leave the same lid in two acknowledged parts.
        // Never complete such a head with any coverage over the duplicate set.
        let duplicates = Set(actual.map(\.lid)).count != actual.count
        let frontier = prior?["frontier"]?.number
        let phase = prior?["state"]?.text
        let state = phase == nil || phase == "backfilling" ? "backfilling" : "catching_up"
        let pending: [UsageSummaryInput.HourRange] = frontier.flatMap {
            from < $0 ? .init(from: from, to: $0) : nil
        }.map { [$0] } ?? []
        let imported = prior?["imported"]?.number
        let marker = Self.coverage(via: via, subject: subject, state: state,
            first: intended["first_sequence"]?.number, snapshot: intended["snapshot_sequence"]?.number,
            imported: imported, frontier: frontier, facts: actual, excluded: prior?["excluded"]?.number ?? 0,
            gaps: [.init(from: from, to: nil, reason: "storage_limit")], pending: pending, now: now)
        if !duplicates, let marker {
            do {
                try await engine.submitLegacyUsage([.init(identifier: "v1cov/\(via)", payload: marker)],
                    boundTo: writer.binding, expectedHead: writer.head ?? 0, complete: true)
            } catch SyncRelayError.storagePressure {
                try await hideUnverifiableCoverage(via: via, writer: writer)
            }
        } else {
            try await hideUnverifiableCoverage(via: via, writer: writer)
        }
        let progress = try await engine.store.metadata(Self.stateKey)?["progress"]?[via] ?? .object([:])
        try await saveProgress(progress.setting("paused", .bool(true)), via: via)
        try await engine.store.setMetadata(Self.journalKey, nil)
    }

    private func hideUnverifiableCoverage(via: String, writer: Writer) async throws {
        guard !writer.complete, writer.head != nil else { return }
        try await engine.submitLegacyUsage([.init(identifier: "v1cov/\(via)", payload: nil)],
            boundTo: writer.binding, expectedHead: writer.head ?? 0, complete: true)
    }

    private func existingParts(via: String, writer: Writer) async throws -> [String: UsageSummaryInput.LegacyHourPart] {
        var result: [String: UsageSummaryInput.LegacyHourPart] = [:]
        for (id, receipt) in writer.receipts where id.hasPrefix("v1/\(via)/") && !receipt.digest.isEmpty {
            guard let record = try await engine.usageArchivedPart(id) else { throw SyncProtocolError("legacy_receipt") }
            result[id] = try Self.decodedPart(record)
        }
        return result
    }

    private static func decodedPart(_ record: SyncMutation) throws -> UsageSummaryInput.LegacyHourPart {
        guard let payload = record.payload, let part = UsageSummaryInput.legacyHour(payload) else {
            throw SyncProtocolError("legacy_part")
        }
        return part
    }

    private static func partHour(_ id: String) -> Int64? {
        let segments = id.split(separator: "/")
        guard segments.count == 5 else { return nil }
        return UsageSummaryInput.hourValue("\(segments[3]):00:00Z")
    }

    private static func size(_ mutation: SyncMutation) throws -> Int {
        try (mutation.payload?.encoded().count ?? 0) + 512
    }

    private static func checkpoint(_ coverage: UsageSummaryInput.Coverage?) -> SyncJSON {
        guard let coverage else { return .null }
        return .object(["state": .string(coverage.state), "imported": coverage.importedThrough.map(SyncJSON.int) ?? .null,
                        "frontier": coverage.forwardedThrough.map(SyncJSON.int) ?? .null, "excluded": .int(coverage.outOfBounds)])
    }

    private static func encode(_ difference: Difference) -> SyncJSON {
        func row(_ count: Difference.Count) -> SyncJSON {
            .object(["facts": .int(count.facts), "tokens": .int(min(count.tokens, SyncJSON.limit))])
        }
        return .object(["ledger": row(difference.ledger), "after_handoff": row(difference.afterHandoff),
                        "out_of_bounds": row(difference.outOfBounds), "context_size": row(difference.contextSize),
                        "counted": row(difference.counted), "forwarded": .int(difference.forwarded)])
    }

    private func saveProgress(_ progress: SyncJSON, via: String) async throws {
        guard let state = try await engine.store.metadata(Self.stateKey) else { throw SyncProtocolError("legacy_scope") }
        let producers = state["progress"] ?? .object([:])
        try await engine.store.setMetadata(Self.stateKey, state.setting("progress", producers.setting(via, progress)))
    }

    private func saveWithdrawal(_ withdrawal: String?, subject: String) async throws {
        guard let state = try await engine.store.metadata(Self.stateKey) else { throw SyncProtocolError("legacy_scope") }
        let withdrawals = state["withdrawals"] ?? .object([:])
        try await engine.store.setMetadata(Self.stateKey, state.setting("withdrawals",
            withdrawals.setting(subject, withdrawal.map(SyncJSON.string))))
    }

    func resume() async throws {
        guard let state = try await engine.store.metadata(Self.stateKey),
              let producers = state["progress"]?.dictionary else { return }
        let next = producers.mapValues { $0.setting("paused", nil).setting("revision", nil) }
        try await engine.store.setMetadata(Self.stateKey, state.setting("progress", .object(next)))
    }

}

extension SyncStore {
    func legacyObservedWithdrawals(workspace: String, owner: String) throws -> [String: String] {
        guard let state = try metadata("usage_legacy_forwarding"),
              state["workspace"] == .string(workspace), state["owner"] == .string(owner) else { return [:] }
        return state["withdrawals"]?.dictionary?.reduce(into: [:]) { result, row in
            result[row.key.text] = row.value.text
        } ?? [:]
    }
}

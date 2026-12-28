import Foundation

/// Journal state table (design §13.3.18).
///
/// | State or flag | Meaning and legal combinations | Allowed next operation and head ownership |
/// | --- | --- | --- |
/// | planned | Intent persisted before signing, with no acknowledged chunk. Also the start of a withdrawal. | Plan can sign its first authorized batch. It cannot complete a native-owned head. |
/// | publishing | Derived from a signed outbox or one or more acknowledged plan chunks. | Replay signed bytes, then reconcile receipts. The plan owns its staged head and only its final authorized batch may complete it. |
/// | repair | Phase after definite storage refusal of a sharing plan. It may coexist with restoring_visible or paused_locally. | Resolve the writer's actual parts and publish truthful repair coverage, or transition to rollback. Keep the staged head with the journal until confirmed. |
/// | restoring_visible | Rollback phase of a sharing repair. | Restore the previously visible set under current consent, then complete and park. It can complete the forwarder's staged head only. |
/// | paused_locally | Hold attribute for repair/rollback or a parked plan. | Wait for resume or consent change. When the journal still owns staging, native completion remains blocked. |
/// | withdrawal | Plan purpose, encoded as withdrawn coverage. | Only tombstones and withdrawn coverage may be signed when sharing is off. Final acknowledged withdrawal releases staging. |
/// | deferred_withdrawal | Withdrawal was refused. It must never enter sharing repair/rollback. | Retry withdrawal while off. On restored sharing, discard the old intent; undo any partial withdrawal under current consent before releasing its staged head. |
/// | parked | No staged head is owned by the journal. parked_head proves the hand-off. Legal with paused_locally or deferred_withdrawal. | Native may stage and complete its own head. Replan at the current writer head on resume; a parked plan cannot complete native staging. |
/// | resume_after_repair | Request attribute on a previously paused repair. | Finish repair before clearing the local pause; this flag cannot authorize head completion by itself. |
/// | keep_coverage, drop_coverage | Historical plan attributes, accepted for old receipts. New withdrawal plans publish withdrawn coverage. | An obsolete withdrawn plan is rebuilt under current controls; these flags cannot authorize new history. |
///
/// On restart, drain the control feed and read applied consent, then replay the
/// exact signed outbox and obtain writer receipts. Validate the journal binding
/// before using those receipts. The signing gate re-checks applied consent for
/// every unsigned batch. Revocation replaces sharing work with withdrawal before
/// repair can sign. Confirmed chunks only become visible at a complete head.
/// Driven by the single usage publisher. The engine's writer head is the
/// acknowledgement boundary, and the v1 ledger is only read on this Mac.
struct LegacyUsageForwarding: Sendable {
    let ledger: RemoteUsageLedger?
    let reader: Reader?
    let engine: DeviceSyncEngine
    let partBudget: Int
    let batchBudget: Int
    actor Reader {
        private let url: URL
        private var identity: String?
        private var ledger: RemoteUsageLedger?

        init(url: URL) { self.url = url }

        func open() throws -> (RemoteUsageLedger, String) {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let device = attributes[.systemNumber] as? NSNumber,
                  let inode = attributes[.systemFileNumber] as? NSNumber else {
                throw RemoteSyncError.invalidConfiguration
            }
            let identity = "\(device):\(inode)"
            if let ledger, self.identity == identity { return (ledger, identity) }
            let opened = try RemoteUsageLedger(url: url, readOnly: true)
            self.identity = identity
            ledger = opened
            return (opened, identity)
        }
    }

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
    static let disableWarningKey = "settings.deviceSync.usage.disableClearsForwardedHistory"
    static let disableWarningFallback = "Turning off usage sync clears this Mac’s published usage, including forwarded Linux history. Shared statistics will show that history as unknown."
    static let clearedHistoryReason = "coverage_missing"

    // Recovery has no ledger or reader: it can only restore previously
    // visible rows or tombstone a withdrawn grant, never start an import.
    static func retire(engine: DeviceSyncEngine, now: Int64) async throws {
        guard try await engine.summaryExplicitlyDisabled(),
              let intent = try await engine.store.legacyUsageJournal(),
              intent["parked"] != .bool(true),
              let subject = intent["coverage"]?["subject"]?.text,
              let via = intent["via"]?.text else { return }
        let repair = Self(ledger: nil, reader: nil, engine: engine,
                          partBudget: SyncUsagePublisher.partBudget, batchBudget: SyncUsagePublisher.batchBudget)
        try await DeviceSyncEngine.$restoringLegacyHead.withValue(true) {
            let writer = try await engine.legacyForwardingWriter(now: now)
            guard intent["binding"] == writer.binding.wire else { return }
            try await engine.exclusive { try await engine.catchUp() }
            if await !engine.usageAvailability.available {
                // A rollback build cannot republish even previously visible facts.
                // Close staging with tombstones, then force a fresh backfill.
                if !writer.complete {
                    let ids = writer.receipts.keys.filter {
                        DeviceSyncEngine.legacyUsageSubject($0) == subject && writer.receipts[$0]?.digest.isEmpty == false
                    }.sorted()
                    var head = writer.head ?? 0
                    var batch: [SyncMutation] = []
                    var bytes = 0
                    for id in ids {
                        let change = SyncMutation(identifier: id, payload: nil)
                        let size = try Self.size(change)
                        if bytes + size > repair.batchBudget && !batch.isEmpty {
                            try await engine.submitLegacyUsage(batch, boundTo: writer.binding, expectedHead: head, complete: false)
                            head += 1
                            batch.removeAll()
                            bytes = 0
                        }
                        batch.append(change)
                        bytes += size
                    }
                    try await engine.submitLegacyUsage(batch, boundTo: writer.binding, expectedHead: head, complete: true)
                }
                if let state = try await engine.store.metadata(Self.stateKey) {
                    let progress = (state["progress"] ?? .object([:])).setting(SyncJSONKey(subject), nil)
                    try await engine.store.setMetadata(Self.stateKey, state.setting("progress", progress))
                }
                try await engine.store.clearLegacyUsageJournal()
                return
            }
            let controls = try await engine.legacyForwardingControls(now: now)
            let grant = controls.grants[subject]?.generation
            if controls.subjects[subject]?.sharing != true || controls.paused.contains(subject) {
                try await repair.withdraw(via: via, subject: subject, epoch: grant ?? subject, writer: writer, now: now)
            } else {
                let progress = (intent["progress"] ?? .object([:])).setting("share_epoch", grant.map(SyncJSON.string))
                try await repair.parkAtVisibleCoverage(intent.setting("progress", progress), writer: writer, now: now)
                try await engine.store.clearLegacyUsageJournal()
            }
        }
    }

    func run(now: Int64) async throws {
        guard let reader else { throw SyncProtocolError("legacy_forwarding_disabled") }
        if try await engine.store.hasLegacyUsageJournal() {
            try await engine.exclusive { try await engine.catchUp() }
        }
        let views = try await engine.legacyForwardingControls(now: now)
        var writer = try await engine.legacyForwardingWriter(now: now)
        try await engine.store.prepareLegacyForwardingIndex(binding: writer.binding.wire)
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
        if let intent = try await engine.store.legacyUsageJournal() {
            if intent["binding"] == writer.binding.wire {
                let intendedSubject = intent["coverage"]?["subject"]?.text ?? ""
                let control = views.subjects[intendedSubject]
                let grant = views.grants[intendedSubject]?.generation
                let oldEpoch = intent["progress"]?["share_epoch"]?.text
                let revoked = control?.sharing != true || views.paused.contains(intendedSubject)
                    || (oldEpoch != nil && grant != oldEpoch)
                let withdrawing = intent["coverage"]?["state"] == .string("withdrawn")
                let obsoletePlan = intent["drop_coverage"] == .bool(true) || intent["keep_coverage"] == .bool(true)
                    || intent["repair"] == .bool(true) || intent["restoring_visible"] == .bool(true)
                let needsWithdrawal = (revoked && (!withdrawing || obsoletePlan))
                    || (withdrawing && (obsoletePlan || intent["deferred_withdrawal"] == .bool(true)))
                let sharingAgain = control?.importer == writer.binding.owner && control?.sharing == true
                    && !views.paused.contains(intendedSubject)
                if sharingAgain, withdrawing, obsoletePlan || intent["deferred_withdrawal"] == .bool(true) {
                    // A refused withdrawal has no authority in the restored
                    // sharing epoch. A parked plan owns no staged head; a
                    // partially applied withdrawal must undo its staging
                    // under the current consent before we discard the plan.
                    if intent["parked"] != .bool(true), !writer.complete {
                        let epoch = grant
                        let progress = (intent["progress"] ?? .object([:])).setting("share_epoch", epoch.map(SyncJSON.string))
                        try await parkAtVisibleCoverage(intent.setting("progress", progress), writer: writer, now: now)
                        writer = try await engine.legacyForwardingWriter(now: now)
                    }
                    try await engine.store.clearLegacyUsageJournal()
                    state = state.setting("progress", (state["progress"] ?? .object([:])).setting(SyncJSONKey(intendedSubject), nil))
                    try await engine.store.setMetadata(Self.stateKey, state)
                } else {
                    if needsWithdrawal, let via = intent["via"]?.text {
                        // A parked plan no longer owns a staged head. If native
                        // usage is staging, leave its final commit to its writer.
                        if intent["parked"] == .bool(true), !writer.complete { return }
                        try await withdraw(via: via, subject: intendedSubject,
                            epoch: grant ?? control?.digest ?? intendedSubject, writer: writer, now: now)
                        return
                    }
                    guard intent["paused_locally"] != .bool(true), intent["parked"] != .bool(true) else { return }
                    try await recover(intent, writer: writer, now: now)
                    writer = try await engine.legacyForwardingWriter(now: now)
                }
            } else {
                try await engine.store.clearLegacyUsageJournal()
            }
        }
        // Only our own journal may finish an incomplete usage head.
        guard writer.head != nil, writer.complete else { return }
        // A pinned chain can be unavailable even before its root can be read.
        // In that case the existing coverage tells us which local records to withdraw.
        for id in writer.receipts.keys.sorted() where id.hasPrefix("v1cov/") {
            guard let payload = try await engine.usageArchivedPart(id)?.payload,
                  let previous = UsageSummaryInput.coverage(payload), previous.state != "withdrawn",
                  views.paused.contains(previous.subject), views.subjects[previous.subject] == nil else { continue }
            try await withdraw(via: previous.via, subject: previous.subject, epoch: previous.subject, writer: writer, now: now)
            writer = try await engine.legacyForwardingWriter(now: now)
        }
        let ownSubjects = views.subjects.values.filter { $0.importer == writer.binding.owner }
        for revision in ownSubjects.sorted(by: { $0.subject < $1.subject }) {
            guard let server = revision.legacyWorkspace.flatMap(UUID.init),
                  let producer = revision.legacyProducer.flatMap(UUID.init), let via = revision.legacyProducer else { continue }
            let subject = revision.subject
            try Task.checkCancellation()
            let binding = writer.binding
            state = try await engine.store.metadata(Self.stateKey) ?? state
            let persisted = state["progress"]?[subject]
            guard let grant = views.grants[subject] else { continue }
            let shareEpoch = grant.generation
            let freshShare = persisted?["share_epoch"] != .string(shareEpoch)
            let saved = freshShare ? nil : persisted
            let paused = views.paused.contains(subject) || grant.status != .open
            if !revision.sharing || paused {
                if saved?["withdrawn"] != .bool(true) {
                    try await withdraw(via: via, subject: subject, epoch: shareEpoch, writer: writer, now: now)
                    writer = try await engine.legacyForwardingWriter(now: now)
                }
                continue
            }
            if saved?["paused"] == .bool(true) { continue }
            let readLedger: RemoteUsageLedger
            let fileID: String
            let revision: Int64
            do {
                (readLedger, fileID) = try await reader.open()
                revision = try await readLedger.forwardingRevision(workspace: server, producer: producer)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await saveProgress((persisted ?? .object([:])).setting("diagnostic", .string("legacy_ledger")), subject: subject)
                continue
            }
            let resetLedger = (saved?["ledger_file"]?.text).map { $0 != fileID } == true
                || revision < (saved?["scanned_revision"]?.number ?? saved?["revision"]?.number ?? 0)
            let handoff = views.handoffs[subject]
            if !resetLedger, saved?["blocked_revision"] == .int(revision) { continue }
            if !resetLedger, saved?["revision"] == .int(revision), saved?["withdrawn"] != .bool(true),
               (saved?["next_due"]?.number ?? .max) > now,
               (saved?["read_time"]?.number ?? 0) <= now,
               saved?["handoff"] == (handoff.map(SyncJSON.int) ?? .null),
               writer.receipts["v1cov/\(subject)"]?.digest.isEmpty == false { continue }

            let previous = try await engine.usageArchivedPart("v1cov/\(subject)")?.payload.flatMap(UsageSummaryInput.coverage)
            let reset = resetLedger || saved?["paged"] != .bool(true) || previous?.state == "withdrawn"
                || (saved?["read_time"]?.number ?? 0) > now
                || saved?["handoff"] != (handoff.map(SyncJSON.int) ?? .null)
            let prior = reset ? nil : previous
            let frontier = prior?.forwardedThrough
            let scanningHistory = saved?["history_backfill"]?.boolean ?? (saved?["backfill_pending"] == .bool(true))
            let backfill = reset || scanningHistory || prior == nil
            let readRevision = reset ? revision : (saved?["scanned_revision"]?.number ?? saved?["revision"]?.number ?? 0)
            let snapshot: RemoteUsageLedger.ForwardingSnapshot
            do {
                snapshot = try await readLedger.forwardingSnapshot(workspace: server, producer: producer,
                    through: readRevision, now: now, frontier: frontier, backfill: backfill,
                    dueFrom: reset ? nil : saved?["next_due"]?.number,
                    limit: frontier == nil ? 1 : 4_000)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await saveProgress((persisted ?? .object([:])).setting("diagnostic", .string("legacy_ledger")), subject: subject)
                continue
            }
            let scan = Scan(snapshot: snapshot, now: now, handoff: handoff)
            // A correction during a backfill does not advance the chronological cursor.
            let continues = snapshot.more || (backfill && snapshot.isCorrection)
            let nextFrontier = snapshot.isCorrection && continues ? frontier
                : max(frontier ?? 0, snapshot.end ?? Self.hour(scan.newest ?? now) + 3600)

            let old = try await existingParts(subject: subject, writer: writer, hours: reset ? nil : snapshot.readHours,
                                              includeFacts: false)
            let groups = scan.groups.sorted { ($0.key.hour, $0.key.tool) < ($1.key.hour, $1.key.tool) }
            let budget = partBudget
            let next = try await engine.store.withUsageEvidence { isolatedStore in
                try isolatedStore.requireLegacyGrant(workspace: binding.workspace, generation: shareEpoch)
                return try groups.flatMap { group, facts in
                    try Self.parts(facts, group: group, via: via, subject: subject, budget: budget)
                }
            }
            let ids = Set(next.map(\.identifier))
            let changed = try next.filter { try SyncCrypto.sha($0.payload!.encoded()) != writer.receipts[$0.identifier]?.digest }
            let removed = old.keys.filter { !ids.contains($0) }.sorted().map { SyncMutation(identifier: $0, payload: nil) }
            let mutations = changed + removed
            let overlay = try Self.indexedChanges(mutations)
            let evidence: Evidence
            do {
                evidence = try await engine.store.projectedLegacyEvidence(subject: subject, changes: overlay)
            } catch let error as SyncProtocolError where error.code == "legacy_index_duplicate" {
                // An older ledger may already have lost a move edge. Keep
                // the last verified head and stop retrying this input revision.
                let progress = (saved ?? .object([:]))
                    .setting("ledger_file", .string(fileID))
                    .setting("share_epoch", .string(shareEpoch))
                    .setting("blocked_revision", .int(snapshot.revision))
                    .setting("backfill_pending", .bool(false))
                    .setting("diagnostic", .string(error.code))
                try await saveProgress(progress, subject: subject)
                continue
            }
            // Parts excluded from the delta have the exact expected payload
            // digest in the verified writer receipts. Changed parts are from
            // this page's ledger rows, and every surplus part is tombstoned.

            var reports = reset ? [:] : saved?["hour_reports"]?.dictionary ?? [:]
            let byHour = Dictionary(grouping: snapshot.facts) { Self.hour($0.time) }
            for hour in snapshot.readHours {
                var report = Difference()
                var excluded: Int64 = 0
                for raw in byHour[hour] ?? [] {
                    let fact = UsageSummaryInput.legacyFact(raw.wire, tool: raw.tool, hour: hour)
                    report.ledger.add(raw.tokens)
                    if let handoff, raw.time >= handoff { report.afterHandoff.add(raw.tokens) }
                    else if fact == nil { report.outOfBounds.add(raw.tokens) }
                    else if fact?.ex == "context_size" { report.contextSize.add(raw.tokens) }
                    else { report.counted.add(raw.tokens) }
                    if fact == nil { excluded += 1 } else { report.forwarded += 1 }
                }
                reports[SyncJSONKey(String(hour))] = .object([
                    "report": Self.encode(report), "excluded": .int(excluded)
                ])
            }
            let excluded = reports.values.reduce(0) { $0 + ($1["excluded"]?.number ?? 0) }
            var gaps: [Gap] = []
            if let first = snapshot.firstSequence, first > 1 {
                gaps.append(.init(from: nil, to: prior?.gaps.first { $0.reason == "before_first_sequence" }?.to ?? scan.oldest,
                                  reason: "before_first_sequence"))
            }
            if snapshot.stuck { gaps.append(.init(from: Self.hour(scan.newest ?? now), to: nil, reason: "v1_stuck")) }
            let excludedHours = Set(reports.compactMap { key, value in
                (value["excluded"]?.number ?? 0) > 0 ? Int64(key.text) : nil
            })
            gaps += Self.ranges(excludedHours, limit: 16 - gaps.count)
                .map { .init(from: $0.from, to: $0.to, reason: "out_of_bounds") }

            let nextDue = snapshot.more && (!backfill || snapshot.isCorrection) ? snapshot.end ?? snapshot.nextDue : snapshot.nextDue
            let progress: SyncJSON = .object([
                "paged": .bool(true), "ledger_file": .string(fileID), "read_time": .int(now),
                "scanned_revision": .int(snapshot.isCorrection && snapshot.more ? readRevision : snapshot.revision),
                "revision": continues ? .null : .int(snapshot.revision),
                "next_due": nextDue.map(SyncJSON.int) ?? .null,
                "handoff": handoff.map(SyncJSON.int) ?? .null, "share_epoch": .string(shareEpoch),
                "backfill_pending": .bool(continues), "history_backfill": .bool(backfill && continues), "hour_reports": .object(reports),
                "via": .string(via), "difference": Self.sumReports(reports)
            ])
            let coverageGaps = gaps
            let coverage = try await engine.store.withUsageEvidence { isolatedStore in
                try isolatedStore.requireLegacyGrant(workspace: binding.workspace, generation: shareEpoch)
                guard let coverage = Self.coverage(via: via, subject: subject,
                    state: continues ? "backfilling" : (coverageGaps.isEmpty ? "complete" : "gap"),
                    first: snapshot.firstSequence, snapshot: prior?.snapshotSequence ?? snapshot.sequence,
                    imported: continues ? prior?.importedThrough : snapshot.sequence, frontier: nextFrontier,
                    evidence: evidence, excluded: excluded, gaps: coverageGaps, now: now) else {
                    throw SyncProtocolError("legacy_coverage")
                }
                return coverage
            }
            let accepted = try await execute(changes: mutations, coverage: coverage, writer: writer, progress: progress,
                source: snapshot.isCorrection && continues
                    ? .array([.string(server.uuidString), .string(producer.uuidString), .int(snapshot.revision),
                              .array(snapshot.readHours.sorted().map(SyncJSON.int))])
                    : continues ? nil : .array([.string(server.uuidString), .string(producer.uuidString), .int(snapshot.revision)]),
                from: snapshot.readHours.min() ?? Self.hour(now), previous: prior, now: now, generation: shareEpoch)
            if !accepted || continues { return }
            writer = try await engine.legacyForwardingWriter(now: now)
        }
    }

    private func withdraw(via: String, subject: String, epoch: String, writer: Writer, now: Int64) async throws {
        let parts = try await existingParts(subject: subject, writer: writer, includeFacts: false)
        let deletions = parts.keys.sorted().map { SyncMutation(identifier: $0, payload: nil) }
        guard let coverage = Self.coverage(via: via, subject: subject, state: "withdrawn", first: nil,
            snapshot: nil, imported: nil, frontier: nil, facts: [], excluded: 0, gaps: [], now: now) else {
            throw SyncProtocolError("legacy_coverage")
        }
        _ = try await execute(changes: deletions, coverage: coverage, writer: writer,
                              progress: .object(["withdrawn": .bool(true), "share_epoch": .string(epoch)]), source: nil,
                              from: Self.hour(now), previous: nil, now: now)
    }

    private func execute(changes: [SyncMutation], coverage: SyncJSON, writer: Writer, progress: SyncJSON?,
                         source: SyncJSON?, from: Int64, previous: UsageSummaryInput.Coverage?, now: Int64,
                         generation: String? = nil) async throws -> Bool {
        let via = coverage["via"]!.text!
        let subject = coverage["subject"]!.text!
        let id = "v1cov/\(subject)"
        let mutations = changes + [SyncMutation(identifier: id, payload: coverage)]
        // Closing in one envelope lets a refusal leave the previous
        // complete head untouched. Reserve the full safe envelope budget
        // for tombstones, rather than the smaller ordinary fact-page budget.
        let budget = coverage["state"] == .string("withdrawn")
            ? max(batchBudget, SyncUsagePublisher.batchBudget) : batchBudget
        let intent = try await engine.store.withUsageEvidence { isolatedStore in
            if coverage["state"] != .string("withdrawn") {
                try isolatedStore.requireLegacyGrant(workspace: writer.binding.workspace, generation: generation)
            }
            var chunks: [[SyncMutation]] = [[]]
            var size = 0
            for mutation in mutations {
                let bytes = try Self.size(mutation)
                if size + bytes > budget, !chunks[chunks.count - 1].isEmpty {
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
            try isolatedStore.beginLegacyUsageJournal(intent)
            return intent
        }
        return try await recover(intent, writer: writer, now: now)
    }

    @discardableResult
    private func recover(_ intent: SyncJSON, writer: Writer, now: Int64,
                         withdrawalRetries: Int = 2) async throws -> Bool {
        guard let chunks = intent["chunks"]?.items, let base = intent["start"]?.number,
              let coverage = intent["coverage"], let subject = coverage["subject"]?.text, let from = intent["from"]?.number,
              writer.binding.wire == intent["binding"] else { throw SyncProtocolError("legacy_journal") }
        let withdrawing = coverage["state"] == .string("withdrawn")
        if !withdrawing, intent["restoring_visible"] == .bool(true) {
            try await parkAtVisibleCoverage(intent, writer: writer, now: now)
            return false
        }
        if !withdrawing, intent["repair"] == .bool(true) {
            try await pause(intent, writer: writer, now: now)
            return false
        }
        var final = writer
        do {
            if writer.refused && !withdrawing { throw SyncRelayError.storagePressure }
            let acknowledged = max(0, min(Int64(chunks.count), (writer.head ?? 0) - base))
            try Self.checkReceipts(chunks.prefix(Int(acknowledged)), against: writer.receipts)
            if acknowledged > 0 { try await engine.store.confirmLegacyUsageJournal(through: acknowledged - 1) }
            for (index, chunk) in chunks.enumerated() where Int64(index) >= acknowledged {
                guard let changes = chunk.items else { throw SyncProtocolError("legacy_journal") }
                let batch = try changes.map { change -> SyncMutation in
                    guard let id = change["id"]?.text else { throw SyncProtocolError("legacy_journal") }
                    return .init(identifier: id, payload: change["deleted"] == .bool(true) ? nil : change["payload"])
                }
                try await engine.submitLegacyUsage(batch, boundTo: writer.binding,
                    expectedHead: base + Int64(index), complete: index == chunks.count - 1,
                    shareEpoch: intent["progress"]?["share_epoch"]?.text)
                try await engine.store.confirmLegacyUsageJournal(through: Int64(index))
            }
            final = try await engine.legacyForwardingWriter(now: now)
        } catch SyncRelayError.storagePressure {
            if withdrawing {
                let current = try await engine.legacyForwardingWriter(now: now)
                var deferred = intent.setting("deferred_withdrawal", .bool(true))
                if current.complete, let head = current.head {
                    deferred = deferred.setting("parked", .bool(true)).setting("parked_head", .int(head))
                }
                try await engine.store.markLegacyUsageJournalForRepair(deferred)
                if !current.complete, withdrawalRetries > 0 {
                    // An incomplete head cannot be released to native usage.
                    // Retry the shrinking withdrawal itself, never a history repair.
                    return try await recover(deferred, writer: current, now: now,
                                             withdrawalRetries: withdrawalRetries - 1)
                }
                return false
            }
            let repair = intent.setting("repair", .bool(true)).setting("from", .int(from))
            try await engine.store.markLegacyUsageJournalForRepair(repair)
            try await pause(repair, writer: engine.legacyForwardingWriter(now: now), now: now)
            return false
        }
        let expected = try SyncCrypto.sha(coverage.encoded())
        let receipt = final.receipts["v1cov/\(subject)"]?.digest
        let coverageConfirmed = intent["keep_coverage"] == .bool(true) ||
            (intent["drop_coverage"] == .bool(true) ? receipt?.isEmpty != false : receipt == expected)
        guard final.binding == writer.binding, final.complete, coverageConfirmed else {
            throw SyncProtocolError("legacy_unconfirmed_coverage")
        }
        try Self.checkReceipts(chunks[...], against: final.receipts)
        if let progress = intent["progress"], progress != .null {
            try await saveProgress(progress, subject: subject)
        }
        if let source = intent["source"]?.items, source.count >= 3,
           let workspace = source[0].text.flatMap(UUID.init), let producer = source[1].text.flatMap(UUID.init),
           let revision = source[2].number {
            if let reader, let ledger, let (_, identity) = try? await reader.open(), intent["progress"]?["ledger_file"] == .string(identity),
               let writerLedger = try? RemoteUsageLedger(url: ledger.location) {
                try await writerLedger.confirmForwardingSnapshot(workspace: workspace, producer: producer, revision: revision,
                    hours: source.count > 3 ? source[3].items?.compactMap(\.number) : nil)
            }
        }
        let indexChanges = try chunks.flatMap { $0.items ?? [] }.map { change -> SyncMutation in
            guard let id = change["id"]?.text else { throw SyncProtocolError("legacy_journal") }
            return .init(identifier: id, payload: change["deleted"] == .bool(true) ? nil : change["payload"])
        }
        try await engine.store.finishIndexedLegacyJournal(subject: subject, changes: Self.indexedChanges(indexChanges))
        return true
    }

    private static func checkReceipts(_ chunks: ArraySlice<SyncJSON>, against receipts: [String: SyncUsageReceipt]) throws {
        for chunk in chunks {
            for change in chunk.items ?? [] {
                guard let id = change["id"]?.text else { throw SyncProtocolError("legacy_journal") }
                if change["deleted"] == .bool(true) {
                    try syncRequire(receipts[id]?.digest.isEmpty != false, "legacy_part_receipt")
                } else if let payload = change["payload"] {
                    try syncRequire(try receipts[id]?.digest == SyncCrypto.sha(payload.encoded()), "legacy_part_receipt")
                }
            }
        }
    }

    private func pause(_ intent: SyncJSON, writer: Writer, now: Int64) async throws {
        guard let via = intent["via"]?.text, let intended = intent["coverage"],
              let subject = intended["subject"]?.text, let attemptedFrom = intent["from"]?.number else {
            throw SyncProtocolError("legacy_journal")
        }
        let prior = intent["previous"]
        var writer = writer
        var parts = try await existingParts(subject: subject, writer: writer)
        // A mixed re-split may have two copies of a lid. Drop the affected
        // hours as a unit and cover the remaining confirmed parts with a gap.
        var seen: [String: Int64] = [:]
        var damaged: Set<Int64> = []
        for part in parts.values {
            for fact in part.facts {
                if let earlier = seen.updateValue(part.hour, forKey: fact.lid) {
                    damaged.insert(earlier)
                    damaged.insert(part.hour)
                }
            }
        }
        for id in parts.keys.sorted() where parts[id].map({ damaged.contains($0.hour) }) == true {
            try await engine.submitLegacyUsage([.init(identifier: id, payload: nil)], boundTo: writer.binding,
                expectedHead: writer.head ?? 0, complete: false,
                shareEpoch: intent["progress"]?["share_epoch"]?.text)
            parts[id] = nil
            writer = try await engine.legacyForwardingWriter(now: now)
        }
        let repairedWriter = try await engine.legacyForwardingWriter(now: now)
        _ = try await existingParts(subject: subject, writer: repairedWriter)
        let evidence = try await engine.store.projectedLegacyEvidence(subject: subject, changes: [])
        let from = min(attemptedFrom, damaged.min() ?? attemptedFrom)
        let frontier = prior?["frontier"]?.number
        let phase = prior?["state"]?.text
        let state = phase == nil || phase == "backfilling" ? "backfilling" : "catching_up"
        let pending: [UsageSummaryInput.HourRange]
        if let frontier, from < frontier {
            pending = [UsageSummaryInput.HourRange(from: from, to: frontier)]
        } else {
            pending = []
        }
        let imported = prior?["imported"]?.number
        let knownGaps = (prior?["gaps"]?.items ?? []).compactMap { value -> Gap? in
            guard let reason = value["reason"]?.text else { return nil }
            return .init(from: value["from"]?.number, to: value["to"]?.number, reason: reason)
        }
        let gaps = Self.gapsWhilePaused(knownGaps, from: from)
        let marker = try await engine.store.withUsageEvidence { locked in
            try locked.requireLegacyGrant(workspace: repairedWriter.binding.workspace, generation: intent["progress"]?["share_epoch"]?.text)
            return Self.coverage(via: via, subject: subject, state: state,
            first: intended["first_sequence"]?.number, snapshot: intended["snapshot_sequence"]?.number,
            imported: imported, frontier: frontier, evidence: evidence, excluded: prior?["excluded"]?.number ?? 0,
                gaps: gaps, pending: pending, now: now)
        }
        if let marker {
            do {
                try await engine.submitLegacyUsage([.init(identifier: "v1cov/\(subject)", payload: marker)],
                    boundTo: writer.binding, expectedHead: writer.head ?? 0, complete: true,
                    shareEpoch: intent["progress"]?["share_epoch"]?.text)
            } catch SyncRelayError.storagePressure {
                let rollback = intent.setting("restoring_visible", .bool(true))
                try await engine.store.markLegacyUsageJournalForRepair(rollback)
                try await parkAtVisibleCoverage(rollback, writer: writer, now: now)
                return
            }
        } else {
            try await engine.store.markLegacyUsageJournalForRepair(intent.setting("paused_locally", .bool(true)))
            return
        }
        let progress = try await engine.store.metadata(Self.stateKey)?["progress"]?[subject] ?? .object([:])
        let epoch = intent["progress"]?["share_epoch"] ?? progress["share_epoch"]
        let resume = intent["resume_after_repair"] == .bool(true)
        try await saveProgress(progress.setting("paused", resume ? nil : .bool(true)).setting("share_epoch", epoch)
            .setting("revision", resume ? nil : progress["revision"])
            .setting("snapshot_sequence", intended["snapshot_sequence"]), subject: subject)
        try await engine.store.clearLegacyUsageJournal()
    }

    private func parkAtVisibleCoverage(_ intent: SyncJSON, writer: Writer, now: Int64) async throws {
        // Make the last consistent visible set the actual writer set again.
        // Until the restoring head is acknowledged the journal still blocks
        // ordinary completion; a restart can recompute the same undo delta.
        guard let subject = intent["coverage"]?["subject"]?.text else { throw SyncProtocolError("legacy_journal") }
        let partPrefix = "v1/\(subject)/"
        let coverageID = "v1cov/\(subject)"
        if !writer.complete {
            try await engine.exclusive { try await engine.catchUp() }
            let rows = try await engine.store.visible(owner: writer.binding.owner, collection: "usage",
                                                     containing: Data(subject.utf8))
            let budget = batchBudget
            let batches = try await engine.store.withUsageEvidence { locked in
                try locked.requireLegacyGrant(workspace: writer.binding.workspace, generation: intent["progress"]?["share_epoch"]?.text)
                var desired: [String: SyncJSON] = [:]
                for row in rows {
                    guard let id = row["id"]?.text, id == coverageID || id.hasPrefix(partPrefix) else { continue }
                    desired[id] = row
                }
                var changes = writer.receipts.keys.sorted().filter {
                    ($0 == coverageID || $0.hasPrefix(partPrefix)) && desired[$0] == nil &&
                        writer.receipts[$0]?.digest.isEmpty == false
                }.map { SyncMutation(identifier: $0, payload: nil) }
                for id in desired.keys.sorted() {
                    guard let payload = desired[id], try SyncCrypto.sha(payload.encoded()) != writer.receipts[id]?.digest else { continue }
                    changes.append(.init(identifier: id, payload: payload))
                }
                var batches: [[SyncMutation]] = [[]]
                var bytes = 0
                for change in changes {
                    let size = try Self.size(change)
                    if bytes + size > budget && !batches[batches.count - 1].isEmpty {
                        batches.append([])
                        bytes = 0
                    }
                    batches[batches.count - 1].append(change)
                    bytes += size
                }
                return batches
            }
            for (index, batch) in batches.enumerated() {
                try await engine.submitLegacyUsage(batch, boundTo: writer.binding,
                    expectedHead: (writer.head ?? 0) + Int64(index), complete: index == batches.count - 1,
                    shareEpoch: intent["progress"]?["share_epoch"]?.text)
            }
        }
        let current = try await engine.legacyForwardingWriter(now: now)
        guard current.complete, let head = current.head else { throw SyncProtocolError("legacy_unconfirmed_coverage") }
        _ = try await existingParts(subject: subject, writer: current, includeFacts: false)
        try await engine.store.markLegacyUsageJournalForRepair(
            intent.setting("paused_locally", .bool(true)).setting("parked", .bool(true)).setting("parked_head", .int(head)))
    }

    private func existingParts(subject: String, writer: Writer, hours: Set<Int64>? = nil,
                               includeFacts: Bool = true) async throws -> [String: IndexedPart] {
        let expected = writer.receipts.filter { $0.key.hasPrefix("v1/\(subject)/") && !$0.value.digest.isEmpty }.mapValues(\.digest)
        let indexed = try await engine.store.legacyForwardingPartDigests(subject: subject)
        if expected != indexed {
            var replacement: [IndexedMutation] = []
            for (id, digest) in expected {
                try Task.checkCancellation()
                guard let record = try await engine.usageArchivedPart(id) else { throw SyncProtocolError("legacy_receipt") }
                replacement.append(.init(id: id, digest: digest, part: IndexedPart(try Self.decodedPart(record))))
            }
            try await engine.store.replaceLegacyForwardingIndex(subject: subject, parts: replacement)
        }
        return try await engine.store.legacyForwardingIndexedParts(subject: subject, hours: hours, includeFacts: includeFacts)
    }

    private static func indexedChanges(_ changes: [SyncMutation]) throws -> [IndexedMutation] {
        try changes.filter { $0.identifier.hasPrefix("v1/") }.map { change in
            guard let payload = change.payload else { return .init(id: change.identifier, digest: nil, part: nil) }
            return .init(id: change.identifier, digest: SyncCrypto.sha(try payload.encoded()),
                         part: IndexedPart(try decodedPart(change)))
        }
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
                        "frontier": coverage.forwardedThrough.map(SyncJSON.int) ?? .null, "excluded": .int(coverage.outOfBounds),
                        "gaps": .array(coverage.gaps.map {
                            .object(["from": $0.from.map(SyncJSON.int) ?? .null, "to": $0.to.map(SyncJSON.int) ?? .null,
                                     "reason": .string($0.reason)])
                        })])
    }

    private static func sumReports(_ hours: [SyncJSONKey: SyncJSON]) -> SyncJSON {
        let reports = hours.values.compactMap { $0["report"] }
        let keys = ["ledger", "after_handoff", "out_of_bounds", "context_size", "counted"]
        var totals: [SyncJSONKey: SyncJSON] = [:]
        for key in keys {
            let count = reports.reduce(Int64(0)) { $0 + ($1[key]?["facts"]?.number ?? 0) }
            let tokens = reports.reduce(Int128(0)) { total, row in
                let value = row[key]?["tokens"]
                return total + (value?.number.map { Int128($0) } ?? value?.text.flatMap { Int128($0) } ?? 0)
            }
            totals[SyncJSONKey(key)] = .object(["facts": .int(count), "tokens": tokens <= Int128(SyncJSON.limit)
                                               ? .int(Int64(tokens)) : .string(String(tokens))])
        }
        totals["forwarded"] = .int(reports.reduce(0) { $0 + ($1["forwarded"]?.number ?? 0) })
        return .object(totals)
    }

    private static func encode(_ difference: Difference) -> SyncJSON {
        func row(_ count: Difference.Count) -> SyncJSON {
            let tokens = count.tokens <= Int128(SyncJSON.limit) ? SyncJSON.int(Int64(count.tokens)) : .string(String(count.tokens))
            return .object(["facts": .int(count.facts), "tokens": tokens])
        }
        return .object(["ledger": row(difference.ledger), "after_handoff": row(difference.afterHandoff),
                        "out_of_bounds": row(difference.outOfBounds), "context_size": row(difference.contextSize),
                        "counted": row(difference.counted), "forwarded": .int(difference.forwarded)])
    }

    private func saveProgress(_ progress: SyncJSON, subject: String) async throws {
        guard let state = try await engine.store.metadata(Self.stateKey) else { throw SyncProtocolError("legacy_scope") }
        let producers = state["progress"] ?? .object([:])
        try await engine.store.setMetadata(Self.stateKey, state.setting("progress", producers.setting(SyncJSONKey(subject), progress)))
    }

    func hasPendingPublication() async -> Bool {
        guard let state = try? await engine.store.metadata(Self.stateKey),
              let progress = state["progress"]?.dictionary else { return false }
        return progress.values.contains { $0["backfill_pending"] == .bool(true) && $0["paused"] != .bool(true) }
    }

    func isolateDataError(_ code: String, now: Int64) async throws {
        let intent = try await engine.store.legacyUsageJournal()
        let writer = try await engine.legacyForwardingWriter(now: now)
        if let subject = intent?["coverage"]?["subject"]?.text, let state = try await engine.store.metadata(Self.stateKey) {
            let progress = state["progress"]?[subject] ?? .object([:])
            try await saveProgress(progress.setting("diagnostic", .string(code)).setting("revision", nil), subject: subject)
        }
        if writer.complete || writer.head == nil {
            try await engine.store.clearLegacyUsageJournal()
        } else if let intent {
            // Keep the previous visible head until a repair can account for
            // the acknowledged staged writes.
            try await engine.store.markLegacyUsageJournalForRepair(intent.setting("repair", .bool(true)))
        }
    }

    func differenceReport(producer: UUID) async throws -> SyncJSON? {
        let via = producer.uuidString.lowercased()
        let progress = try await engine.store.metadata(Self.stateKey)?["progress"]?.dictionary ?? [:]
        let reports = progress.values.compactMap { $0["via"] == .string(via) ? $0["difference"] : nil }
        return reports.count == 1 ? reports.first : nil
    }

    func resume() async throws {
        if let intent = try await engine.store.legacyUsageJournal(), intent["paused_locally"] == .bool(true) {
            if intent["parked"] == .bool(true) {
                try await engine.store.clearLegacyUsageJournal()
            } else {
                try await engine.store.markLegacyUsageJournalForRepair(
                    intent.setting("paused_locally", nil).setting("resume_after_repair", .bool(true)))
            }
        }
        guard let state = try await engine.store.metadata(Self.stateKey),
              let producers = state["progress"]?.dictionary else { return }
        let next = producers.mapValues { $0.setting("paused", nil).setting("revision", nil) }
        try await engine.store.setMetadata(Self.stateKey, state.setting("progress", .object(next)))
    }

}

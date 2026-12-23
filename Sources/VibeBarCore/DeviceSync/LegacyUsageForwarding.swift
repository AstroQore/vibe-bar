import Foundation

/// Driven by the single usage publisher. The engine's writer head is the
/// acknowledgement boundary, and the v1 ledger is only read on this Mac.
struct LegacyUsageForwarding: Sendable {
    let ledger: RemoteUsageLedger
    let reader: RemoteUsageLedger
    let engine: DeviceSyncEngine
    let partBudget: Int
    let batchBudget: Int
    private let backfills = Backfills()

    private actor Backfills {
        struct Read: Sendable {
            let binding: Binding
            let shareEpoch: String
            let snapshot: RemoteUsageLedger.ForwardingSnapshot
            let scan: Scan
            let handoff: Int64?
        }

        private var reads: [String: Read] = [:]

        func read(_ via: String, binding: Binding, shareEpoch: String) -> Read? {
            guard let read = reads[via], read.binding == binding, read.shareEpoch == shareEpoch else {
                reads[via] = nil
                return nil
            }
            return read
        }

        func set(_ via: String, _ read: Read?) { reads[via] = read }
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

    func run(now: Int64) async throws {
        if try await engine.store.hasLegacyUsageJournal() {
            try await engine.exclusive { try await engine.catchUp() }
        }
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
        if let intent = try await engine.store.legacyUsageJournal() {
            if intent["binding"] == writer.binding.wire {
                let intendedSubject = intent["coverage"]?["subject"]?.text ?? ""
                let control = views.subjects[intendedSubject]
                let latestWithdrawal = views.chains[intendedSubject]?.last { !$0.sharing }
                let oldEpoch = intent["progress"]?["share_epoch"]?.text
                let revoked = control?.sharing != true || views.paused.contains(intendedSubject)
                    || (latestWithdrawal != nil && latestWithdrawal?.digest != oldEpoch)
                if revoked, intent["coverage"]?["state"] != .string("withdrawn"),
                   let via = intent["via"]?.text {
                    if let latestWithdrawal { try await saveWithdrawal(latestWithdrawal.digest, subject: intendedSubject) }
                    try await withdraw(via: via, subject: intendedSubject,
                        epoch: latestWithdrawal?.digest ?? control?.digest ?? intendedSubject, writer: writer, now: now,
                        dropCoverage: control?.sharing == false
                            && views.subjects.values.filter { $0.legacyProducer == via && $0.importer == writer.binding.owner }.count > 1)
                    return
                }
                guard intent["paused_locally"] != .bool(true) else { return }
                try await recover(intent, writer: writer, now: now)
                writer = try await engine.legacyForwardingWriter(now: now)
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
            await backfills.set(previous.via, nil)
            try await withdraw(via: previous.via, subject: previous.subject, epoch: previous.subject, writer: writer, now: now)
            writer = try await engine.legacyForwardingWriter(now: now)
        }
        let ownSubjects = views.subjects.values.filter { $0.importer == writer.binding.owner }
        let subjectsByProducer = Dictionary(grouping: ownSubjects.compactMap { subject in
            subject.legacyProducer.map { ($0, subject) }
        }, by: { $0.0 })
        for subject in ownSubjects.sorted(by: { $0.subject < $1.subject }) {
            guard subject.importer == writer.binding.owner, let server = subject.legacyWorkspace.flatMap(UUID.init),
                  let producer = subject.legacyProducer.flatMap(UUID.init), let via = subject.legacyProducer else { continue }
            try Task.checkCancellation()
            let binding = writer.binding
            state = try await engine.store.metadata(Self.stateKey) ?? state
            let persisted = state["progress"]?[via]
            let withdrawal = state["withdrawals"]?[subject.subject]?.text
            let chain = views.chains[subject.subject] ?? []
            let restored = withdrawal.map { digest in
                chain.contains { $0.owner == binding.owner && $0.sharing && $0.previous == digest }
            } == true
            let shareEpoch = chain.last { !$0.sharing }?.digest ?? chain.first?.digest ?? subject.digest
            let freshShare = persisted?["share_epoch"] != .string(shareEpoch)
            let saved = freshShare ? nil : persisted
            let paused = views.paused.contains(subject.subject) || (withdrawal != nil && !restored)
            if !subject.sharing || paused {
                await backfills.set(via, nil)
                if !subject.sharing {
                    try await saveWithdrawal(subject.digest, subject: subject.subject)
                }
                if saved?["withdrawn"] != .bool(true) {
                    try await withdraw(via: via, subject: subject.subject, epoch: shareEpoch, writer: writer, now: now,
                        dropCoverage: !subject.sharing && (subjectsByProducer[via]?.count ?? 0) > 1)
                    writer = try await engine.legacyForwardingWriter(now: now)
                }
                continue
            }
            if subjectsByProducer[via]?.count != 1 {
                try await saveProgress((persisted ?? .object([:])).setting("diagnostic", .string("producer_collision")), via: via)
                continue
            }
            if restored { try await saveWithdrawal(nil, subject: subject.subject) }
            if saved?["paused"] == .bool(true) { continue }
            let revision = try await reader.forwardingRevision(workspace: server, producer: producer)
            let resetLedger = revision < (saved?["scanned_revision"]?.number ?? saved?["revision"]?.number ?? 0)
            if resetLedger { await backfills.set(via, nil) }
            let handoff = views.handoffs[via]
            if saved?["revision"] == .int(revision), saved?["withdrawn"] != .bool(true),
               (saved?["next_due"]?.number ?? .max) > now,
               (saved?["read_time"]?.number ?? 0) <= now,
               saved?["handoff"] == (handoff.map(SyncJSON.int) ?? .null),
               writer.receipts["v1cov/\(via)"]?.digest.isEmpty == false { continue }

            let previous = try await engine.usageArchivedPart("v1cov/\(via)")?.payload.flatMap(UsageSummaryInput.coverage)
            let previousPass = previous.flatMap { $0.state == "withdrawn" || resetLedger || (persisted != nil && freshShare) ? nil : $0 }
            let cached = await backfills.read(via, binding: binding, shareEpoch: shareEpoch)
            let pass: Backfills.Read
            if let cached {
                pass = cached
            } else {
                let snap = try await reader.forwardingSnapshot(workspace: server, producer: producer,
                    through: resetLedger ? 0 : (saved?["scanned_revision"]?.number ?? saved?["revision"]?.number ?? 0))
                pass = .init(binding: binding, shareEpoch: shareEpoch, snapshot: snap,
                             scan: Scan(snapshot: snap, now: now, handoff: handoff), handoff: handoff)
            }
            let snap = pass.snapshot
            let scan = pass.scan
            let snapshotSequence = previousPass?.snapshotSequence ?? (resetLedger ? nil : saved?["snapshot_sequence"]?.number) ?? snap.sequence
            if previous?.state == "withdrawn",
               let started = Self.coverage(via: via, subject: subject.subject, state: "backfilling",
                   first: snap.firstSequence, snapshot: snapshotSequence, imported: nil,
                   frontier: nil, facts: [], excluded: 0, gaps: [], now: now) {
                await backfills.set(via, pass)
                let accepted = try await execute(changes: [], coverage: started, writer: writer,
                    progress: .object(["scanned_revision": .int(snap.revision), "share_epoch": .string(shareEpoch)]),
                    source: nil, from: Self.hour(scan.oldest ?? now), previous: nil, now: now)
                if !accepted { return }
                writer = try await engine.legacyForwardingWriter(now: now)
            }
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
            var groups = Set(scan.groups.keys)
            let existingByGroup = Dictionary(grouping: existing.values) { Hour(tool: $0.tool, hour: $0.hour) }
            groups.formUnion(existingByGroup.keys)
            if saved?["revision"]?.number != nil, previousPass?.state == "complete" || previousPass?.state == "gap" {
                let dueHour = saved?["next_due"]?.number.map(Self.hour) ?? .max
                let candidates = groups.filter { snap.dirty.contains($0) || $0.hour >= dueHour }
                // A restored ledger or a backward clock can change the expected
                // set without leaving a dirty row for every affected group.
                let unchangedMatches = groups.subtracting(candidates).allSatisfy { group in
                    let old = (existingByGroup[group] ?? []).flatMap(\.facts)
                    let expected = scan.groups[group] ?? []
                    return Self.identities(old) == Self.identities(expected)
                }
                if unchangedMatches { groups = candidates }
            }
            var desired: [SyncMutation] = []
            for group in groups.sorted(by: { ($0.hour, $0.tool) < ($1.hour, $1.tool) }) {
                desired += try Self.parts(scan.groups[group] ?? [], group: group, via: via,
                                          subject: subject.subject, budget: partBudget)
            }
            let ids = Set(desired.map(\.identifier))
            let removed = existing.filter { id, part in
                groups.contains(Hour(tool: part.tool, hour: part.hour)) && !ids.contains(id)
            }.keys.sorted()
            let changed = try desired.filter { try SyncCrypto.sha($0.payload!.encoded()) != writer.receipts[$0.identifier]?.digest }
            let progress: SyncJSON = .object([
                "revision": .int(snap.revision), "read_time": .int(now), "next_due": scan.nextDue.map(SyncJSON.int) ?? .null,
                "handoff": pass.handoff.map(SyncJSON.int) ?? .null,
                "difference": Self.encode(scan.difference), "share_epoch": .string(shareEpoch)
            ])

            // During the first pass, give readers bounded, whole-hour batches.
            // A changed set that reaches back through the frontier is one
            // logical correction so the moving fact never appears twice.
            let priorCoverage = previousPass
            if (previousPass == nil && existing.isEmpty) || previousPass?.state == "backfilling" {
                let firstHour = previousPass?.forwardedThrough ?? .min
                let touchesPast = changed.contains {
                    Self.partHour($0.identifier).map { $0 < firstHour } ?? true
                } || !removed.isEmpty || (cached == nil && snap.dirty.contains { $0.hour < firstHour })
                if touchesPast, let previousPass, let limit = previousPass.forwardedThrough {
                    let oldLIDs = Set(existing.values.filter { $0.hour < limit }.flatMap(\.facts).map(\.lid))
                    let destinations = Set(scan.groups.compactMap { group, facts in
                        facts.contains { oldLIDs.contains($0.lid) } ? group.hour : nil
                    })
                    let correction = try changed.filter { item in
                        let part = try Self.decodedPart(item)
                        return part.hour < limit || destinations.contains(part.hour)
                    }
                    let deletions = removed.filter { (existing[$0]?.hour ?? .max) < limit }
                    if !correction.isEmpty || !deletions.isEmpty {
                        var prefix = existing
                        for id in deletions { prefix[id] = nil }
                        for item in correction { prefix[item.identifier] = try Self.decodedPart(item) }
                        guard let coverage = Self.coverage(via: via, subject: subject.subject, state: "backfilling",
                            first: snap.firstSequence, snapshot: snapshotSequence, imported: previousPass.importedThrough,
                            frontier: limit, facts: prefix.values.flatMap(\.facts),
                            excluded: scan.excluded.filter { $0.key < limit }.values.reduce(0, +),
                            gaps: gaps.filter { $0.from.map { $0 < limit } ?? true }, now: now) else {
                            throw SyncProtocolError("legacy_coverage")
                        }
                        _ = try await execute(changes: correction + deletions.map { .init(identifier: $0, payload: nil) },
                            coverage: coverage, writer: writer,
                            progress: .object(["scanned_revision": .int(snap.revision), "share_epoch": .string(shareEpoch),
                                               "backfill_pending": .bool(true)]),
                            source: nil, from: correction.compactMap { Self.partHour($0.identifier) }.min() ?? limit,
                            previous: previousPass, now: now)
                        return
                    }
                }
                do {
                    var prefixParts = existing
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
                            for item in items { prefixParts[item.identifier] = try Self.decodedPart(item) }
                            prefixExcluded += scan.excluded[hour] ?? 0
                            limit = hour + 3600
                        }
                        if let limit, let body = Self.coverage(via: via, subject: subject.subject, state: "backfilling",
                            first: snap.firstSequence, snapshot: snapshotSequence, imported: priorCoverage?.importedThrough,
                            frontier: limit, facts: prefixParts.values.flatMap(\.facts), excluded: prefixExcluded,
                            gaps: gaps.filter { $0.from.map { $0 < limit } ?? true }, now: now) {
                            await backfills.set(via, pass)
                            let accepted = try await execute(changes: chunk, coverage: body, writer: writer,
                                progress: .object(["scanned_revision": .int(snap.revision), "share_epoch": .string(shareEpoch),
                                                   "backfill_pending": .bool(true)]),
                                source: nil, from: firstHour == .min ? hours[0] : firstHour, previous: priorCoverage, now: now)
                            guard accepted else { return }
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
            let accepted = try await execute(changes: changed + removed.map { .init(identifier: $0, payload: nil) },
                coverage: coverage, writer: writer, progress: progress,
                source: .array([.string(server.uuidString), .string(producer.uuidString), .int(snap.revision)]),
                from: from, previous: priorCoverage, now: now)
            if !accepted { return }
            await backfills.set(via, nil)
            writer = try await engine.legacyForwardingWriter(now: now)
        }
    }

    private func withdraw(via: String, subject: String, epoch: String, writer: Writer, now: Int64,
                          dropCoverage: Bool = false) async throws {
        let parts = try await existingParts(via: via, writer: writer)
        let deletions = parts.filter { $0.value.subject == subject }.keys.sorted()
            .map { SyncMutation(identifier: $0, payload: nil) }
        let visibleCoverage = try await engine.usageArchivedPart("v1cov/\(via)")?.payload
        let ownsCoverage = visibleCoverage?["subject"]?.text.map { $0 == subject } ?? true
        if !ownsCoverage, deletions.isEmpty { return }
        guard let coverage = Self.coverage(via: via, subject: subject, state: "withdrawn", first: nil,
            snapshot: nil, imported: nil, frontier: nil, facts: [], excluded: 0, gaps: [], now: now) else {
            throw SyncProtocolError("legacy_coverage")
        }
        _ = try await execute(changes: deletions, coverage: coverage, writer: writer,
                              progress: .object(["withdrawn": .bool(true), "share_epoch": .string(epoch)]), source: nil,
                              from: Self.hour(now), previous: nil, now: now,
                              dropCoverage: dropCoverage && ownsCoverage, keepCoverage: !ownsCoverage)
    }

    private func execute(changes: [SyncMutation], coverage: SyncJSON, writer: Writer, progress: SyncJSON?,
                         source: SyncJSON?, from: Int64, previous: UsageSummaryInput.Coverage?, now: Int64,
                         dropCoverage: Bool = false, keepCoverage: Bool = false) async throws -> Bool {
        let via = coverage["via"]!.text!
        let id = "v1cov/\(via)"
        let mutations = keepCoverage ? changes : changes + [.init(identifier: id, payload: dropCoverage ? nil : coverage)]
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
            "progress": progress ?? .null, "source": source ?? .null,
            "drop_coverage": .bool(dropCoverage), "keep_coverage": .bool(keepCoverage)
        ])
        try await engine.store.beginLegacyUsageJournal(intent)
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
            try Self.checkReceipts(chunks.prefix(Int(acknowledged)), against: writer.receipts)
            if acknowledged > 0 { try await engine.store.confirmLegacyUsageJournal(through: acknowledged - 1) }
            for (index, chunk) in chunks.enumerated() where Int64(index) >= acknowledged {
                guard let changes = chunk.items else { throw SyncProtocolError("legacy_journal") }
                let batch = try changes.map { change -> SyncMutation in
                    guard let id = change["id"]?.text else { throw SyncProtocolError("legacy_journal") }
                    return .init(identifier: id, payload: change["deleted"] == .bool(true) ? nil : change["payload"])
                }
                try await engine.submitLegacyUsage(batch, boundTo: writer.binding,
                    expectedHead: base + Int64(index), complete: index == chunks.count - 1)
                try await engine.store.confirmLegacyUsageJournal(through: Int64(index))
            }
            final = try await engine.legacyForwardingWriter(now: now)
        } catch SyncRelayError.storagePressure {
            let repair = intent.setting("repair", .bool(true)).setting("from", .int(from))
            try await engine.store.markLegacyUsageJournalForRepair(repair)
            try await pause(repair, writer: engine.legacyForwardingWriter(now: now), now: now)
            return false
        }
        let expected = try SyncCrypto.sha(coverage.encoded())
        let receipt = final.receipts["v1cov/\(via)"]?.digest
        let coverageConfirmed = intent["keep_coverage"] == .bool(true) ||
            (intent["drop_coverage"] == .bool(true) ? receipt?.isEmpty != false : receipt == expected)
        guard final.binding == writer.binding, final.complete, coverageConfirmed else {
            throw SyncProtocolError("legacy_unconfirmed_coverage")
        }
        try Self.checkReceipts(chunks[...], against: final.receipts)
        if let progress = intent["progress"], progress != .null {
            try await saveProgress(progress, via: via)
        }
        if let source = intent["source"]?.items, source.count == 3,
           let workspace = source[0].text.flatMap(UUID.init), let producer = source[1].text.flatMap(UUID.init),
           let revision = source[2].number {
            try await ledger.confirmForwardingSnapshot(workspace: workspace, producer: producer, revision: revision)
            await backfills.set(via, nil)
        }
        try await engine.store.clearLegacyUsageJournal()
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
        var parts = try await existingParts(via: via, writer: writer)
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
                expectedHead: writer.head ?? 0, complete: false)
            parts[id] = nil
            writer = try await engine.legacyForwardingWriter(now: now)
        }
        let actual = parts.values.flatMap(\.facts)
        let from = min(attemptedFrom, damaged.min() ?? attemptedFrom)
        let frontier = prior?["frontier"]?.number
        let phase = prior?["state"]?.text
        let state = phase == nil || phase == "backfilling" ? "backfilling" : "catching_up"
        let pending: [UsageSummaryInput.HourRange] = frontier.flatMap {
            from < $0 ? .init(from: from, to: $0) : nil
        }.map { [$0] } ?? []
        let imported = prior?["imported"]?.number
        let knownGaps = (prior?["gaps"]?.items ?? []).compactMap { value -> Gap? in
            guard let reason = value["reason"]?.text else { return nil }
            return .init(from: value["from"]?.number, to: value["to"]?.number, reason: reason)
        }
        let gaps = Self.gapsWhilePaused(knownGaps, from: from)
        let marker = Self.coverage(via: via, subject: subject, state: state,
            first: intended["first_sequence"]?.number, snapshot: intended["snapshot_sequence"]?.number,
            imported: imported, frontier: frontier, facts: actual, excluded: prior?["excluded"]?.number ?? 0,
            gaps: gaps, pending: pending, now: now)
        if let marker {
            do {
                try await engine.submitLegacyUsage([.init(identifier: "v1cov/\(via)", payload: marker)],
                    boundTo: writer.binding, expectedHead: writer.head ?? 0, complete: true)
            } catch SyncRelayError.storagePressure {
                try await engine.store.markLegacyUsageJournalForRepair(intent.setting("paused_locally", .bool(true)))
                return
            }
        } else {
            try await engine.store.markLegacyUsageJournalForRepair(intent.setting("paused_locally", .bool(true)))
            return
        }
        let progress = try await engine.store.metadata(Self.stateKey)?["progress"]?[via] ?? .object([:])
        let epoch = intent["progress"]?["share_epoch"] ?? progress["share_epoch"]
        let resume = intent["resume_after_repair"] == .bool(true)
        try await saveProgress(progress.setting("paused", resume ? nil : .bool(true)).setting("share_epoch", epoch)
            .setting("revision", resume ? nil : progress["revision"])
            .setting("snapshot_sequence", intended["snapshot_sequence"]), via: via)
        try await engine.store.clearLegacyUsageJournal()
    }

    private func existingParts(via: String, writer: Writer) async throws -> [String: UsageSummaryInput.LegacyHourPart] {
        var result: [String: UsageSummaryInput.LegacyHourPart] = [:]
        for (id, receipt) in writer.receipts where id.hasPrefix("v1/\(via)/") && !receipt.digest.isEmpty {
            guard let record = try await engine.usageArchivedPart(id) else { throw SyncProtocolError("legacy_receipt") }
            result[id] = try Self.decodedPart(record)
        }
        return result
    }

    private static func identities(_ facts: [Fact]) -> [String] {
        facts.map { "\($0.tool):\($0.lid):\($0.hash)" }.sorted()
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

    private static func encode(_ difference: Difference) -> SyncJSON {
        func row(_ count: Difference.Count) -> SyncJSON {
            let tokens = count.tokens <= Int128(SyncJSON.limit) ? SyncJSON.int(Int64(count.tokens)) : .string(String(count.tokens))
            return .object(["facts": .int(count.facts), "tokens": tokens])
        }
        return .object(["ledger": row(difference.ledger), "after_handoff": row(difference.afterHandoff),
                        "out_of_bounds": row(difference.outOfBounds), "context_size": row(difference.contextSize),
                        "counted": row(difference.counted), "forwarded": .int(difference.forwarded)])
    }

    private func saveProgress(_ progress: SyncJSON, via: String) async throws {
        guard let state = try await engine.store.metadata(Self.stateKey) else { throw SyncProtocolError("legacy_scope") }
        let producers = state["progress"] ?? .object([:])
        try await engine.store.setMetadata(Self.stateKey, state.setting("progress", producers.setting(SyncJSONKey(via), progress)))
    }

    private func saveWithdrawal(_ withdrawal: String?, subject: String) async throws {
        guard let state = try await engine.store.metadata(Self.stateKey) else { throw SyncProtocolError("legacy_scope") }
        let withdrawals = state["withdrawals"] ?? .object([:])
        try await engine.store.setMetadata(Self.stateKey, state.setting("withdrawals",
            withdrawals.setting(SyncJSONKey(subject), withdrawal.map(SyncJSON.string))))
    }

    func hasPendingPublication() async -> Bool {
        guard let state = try? await engine.store.metadata(Self.stateKey),
              let progress = state["progress"]?.dictionary else { return false }
        return progress.values.contains { $0["backfill_pending"] == .bool(true) && $0["paused"] != .bool(true) }
    }

    func isolateDataError(_ code: String, now: Int64) async throws {
        let intent = try await engine.store.legacyUsageJournal()
        let writer = try await engine.legacyForwardingWriter(now: now)
        if let via = intent?["via"]?.text, let state = try await engine.store.metadata(Self.stateKey) {
            let progress = state["progress"]?[via] ?? .object([:])
            try await saveProgress(progress.setting("diagnostic", .string(code)).setting("revision", nil), via: via)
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
        try await engine.store.metadata(Self.stateKey)?["progress"]?[producer.uuidString.lowercased()]?["difference"]
    }

    func resume() async throws {
        if let intent = try await engine.store.legacyUsageJournal(), intent["paused_locally"] == .bool(true) {
            try await engine.store.markLegacyUsageJournalForRepair(
                intent.setting("paused_locally", nil).setting("resume_after_repair", .bool(true)))
        }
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

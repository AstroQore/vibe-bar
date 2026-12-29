import Foundation

extension SyncUsageSummary {
    public struct SubjectSelection: Sendable {
        public let selected: [String: UsageSummaryInput.SubjectRevision]
        public let paused: Set<String>
        public let chains: [String: [UsageSummaryInput.SubjectRevision]]
        public let valid: [String: UsageSummaryInput.SubjectRevision]
        public let conflicts: Set<String>
        public let diagnostics: [String]
        public let grants: [String: SyncUsageSummary.Grant]
    }

    public struct WriterPlan: Sendable {
        public fileprivate(set) var id: String
        public fileprivate(set) var link: String
        public fileprivate(set) var held: Bool
        /// Events count only when `t >= lower`.
        public fileprivate(set) var lower: Int64?
        /// The subject the writer's counted events belong to.
        public fileprivate(set) var subject: String
        public fileprivate(set) var zone: String
        public fileprivate(set) var handoffs: [String] = []
        public fileprivate(set) var heldFrom: Int64?
        public fileprivate(set) var via: String?
    }
    public struct ViaState: Sendable {
        public fileprivate(set) var evidence: SyncUsageSummary.BindingEvidence?
        public fileprivate(set) var awaitingEvidence = false
        public fileprivate(set) var contractWriter: String?
        public fileprivate(set) var contractStart: Int64?
        /// Legacy facts of the via count only for `t < bound`.
        public fileprivate(set) var bound: Int64?
        public fileprivate(set) var applied: [String] = []
        public fileprivate(set) var tips: [String] = []
        public fileprivate(set) var conflict = false
        public fileprivate(set) var conflictFrom: Int64?
        public fileprivate(set) var involved: Set<String> = []
        public fileprivate(set) var rejected: Set<String> = []
        /// The hour of each rejected writer's decision, for a writer whose
        /// marker no longer names this `via`.
        public fileprivate(set) var rejectHours: [String: Int64] = [:]
    }
    public struct ResolvedInput: Sendable {
        public let subjects: SubjectSelection
        public let writers: [String: WriterPlan]
        public let vias: [String: ViaState]
        public let handoffDiagnostics: [String]
        public let validHandoffs: Set<String>
        public let movedWriters: [String: Set<String>]
        public let suspendedVias: [String: String]
    }

    package static func bindingBoundaries(subject: String, via: String, state: ViaState,
                                          valid: [String: UsageSummaryInput.HandoffRecord],
                                          prior: [BindingEvidence]) -> [BindingEvidence] {
        var result = state.evidence.flatMap { $0.subject == subject ? [$0] : nil } ?? []
        var writers = Set(result.map(\.writer))
        for writer in state.rejected.sorted() where writers.contains(writer) || writers.count < 8 {
            if result.contains(where: { $0.writer == writer && $0.binding == "reject" }) { continue }
            let candidates = valid.values.filter {
                $0.subject == subject && $0.via == via && $0.writer == writer &&
                    $0.binding == "reject" && $0.hour == state.rejectHours[writer]
            }
            let preferred = candidates.min {
                (state.applied.contains($0.digest) ? 0 : 1, $0.digest) <
                    (state.applied.contains($1.digest) ? 0 : 1, $1.digest)
            }
            let previous = prior.first { $0.writer == writer && $0.binding == "reject" && $0.hour == state.rejectHours[writer] }
            if let evidence = preferred.map(BindingEvidence.init) ?? previous {
                writers.insert(writer)
                result.append(evidence)
            }
        }
        return result.sorted { ($0.writer, $0.binding) < ($1.writer, $1.binding) }
    }

    public static func selectSubjects(_ input: UsageSummaryInput) -> SubjectSelection {
        UsageSummaryDecisions(input).selectSubjects()
    }

    static func resolves(_ record: UsageSummaryInput.HandoffRecord, ancestor: String,
                         in valid: [String: UsageSummaryInput.HandoffRecord]) -> Bool {
        var pending = record.resolves
        var visited = Set<String>()
        while let digest = pending.popLast() {
            if digest == ancestor { return true }
            if visited.insert(digest).inserted { pending.append(contentsOf: valid[digest]?.resolves ?? []) }
        }
        return false
    }

    public static func validHandoffs(_ input: UsageSummaryInput) -> [String: UsageSummaryInput.HandoffRecord] {
        UsageSummaryDecisions(input).validHandoffs()
    }

    /// Resolve the handoffs after the caller knows whether coverage paused
    /// sharing for any selected subject.
    public static func resolveHandoffs(_ input: UsageSummaryInput, subjects: SubjectSelection,
                                       coveragePaused: Set<String> = []) -> ResolvedInput {
        let rules = UsageSummaryDecisions(input)
        rules.classifyWriters(subjects, coveragePaused: coveragePaused)
        return ResolvedInput(subjects: subjects, writers: rules.writers, vias: rules.vias,
                             handoffDiagnostics: rules.diagnostics, validHandoffs: rules.readableHandoffs,
                             movedWriters: rules.movedWriters, suspendedVias: rules.suspendedVias)
    }

    public static func resolve(_ input: UsageSummaryInput) -> ResolvedInput {
        resolveHandoffs(input, subjects: selectSubjects(input))
    }

}

private final class UsageSummaryDecisions {
    typealias Input = UsageSummaryInput
    typealias ViaState = SyncUsageSummary.ViaState
    typealias WriterPlan = SyncUsageSummary.WriterPlan

    struct Subject {
        let revision: Input.SubjectRevision
        let paused: Bool
        var id: String { revision.subject }
        var via: String? { revision.legacyProducer }
        var zone: String? { revision.timeZone }
        var sharing: Bool { revision.sharing && !paused }
    }

    let input: Input
    let devices: [String: Input.Device]
    var diagnostics: [String] = []
    var readableHandoffs = Set<String>()
    var vias: [String: ViaState] = [:]
    var writers: [String: WriterPlan] = [:]
    var movedWriters: [String: Set<String>] = [:]
    var suspendedVias: [String: String] = [:]

    init(_ input: Input) {
        self.input = input
        devices = Dictionary(input.devices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    static func less(_ a: String, _ b: String) -> Bool { SyncUsageSummary.less(a, b) }

    private func ownerIsFull(_ owner: String) -> Bool { devices[owner]?.kind == .full && !input.unavailableSummaryOwners.contains(owner) }

    /// § 4.6 chain rules, applied in revision order so a parent is judged first.
    private func validateRevisions() -> (valid: [String: Input.SubjectRevision], orphaned: Set<String>) {
        var valid: [String: Input.SubjectRevision] = [:]
        var orphaned: Set<String> = []
        let ordered = input.subjects.sorted {
            ($0.revision, $0.subject, $0.owner, $0.digest) < ($1.revision, $1.subject, $1.owner, $1.digest)
        }
        // The same record (one digest) published by several owners takes
        // its lowest valid owner, so a verbatim replay by another Mac never
        // changes which child § 4.6 selects. `ordered` visits the owners of
        // one digest in ascending order.
        for revision in ordered {
            // Records that fail § 4 (here: not written by a full Mac) are
            // ignored before anything else, an orphaned parent included.
            guard ownerIsFull(revision.owner) else { continue }
            guard valid[revision.digest] == nil else { continue }
            if revision.revision == 1 {
                if revision.origin == "legacy", revision.importer != revision.owner { continue }
                if revision.origin == "writer",
                   revision.authorityClaim.flatMap({ input.validClaims[revision.owner]?.contains($0) }) != true { continue }
                valid[revision.digest] = revision
                continue
            }
            guard let previous = revision.previous else { continue }
            guard let parent = valid[previous], parent.subject == revision.subject,
                  parent.revision == revision.revision - 1, parent.origin == revision.origin,
                  parent.legacyWorkspace == revision.legacyWorkspace, parent.legacyProducer == revision.legacyProducer,
                  parent.importer == revision.importer, parent.writer == revision.writer,
                  parent.timeZone == revision.timeZone else { continue }
            guard parent.name != revision.name else { continue }
            if revision.origin == "legacy" {
                var root = parent
                while let digest = root.previous, let earlier = valid[digest] { root = earlier }
                guard SyncUsageSummary.legacyRevisionOrdered(revision, root: root, records: input.consents) else { continue }
            }
            valid[revision.digest] = revision
        }
        // L4: a parent is known only through a valid copy a full Mac
        // published; a full Mac's child of anything else is an orphan.
        for revision in input.subjects where ownerIsFull(revision.owner) {
            guard let previous = revision.previous, valid[previous]?.subject != revision.subject else { continue }
            orphaned.insert(revision.subject)
        }
        return (valid, orphaned)
    }

    /// § 6 step 2 and § 4.6 selection, with revision 1 pinned by the
    /// reference result's state records.
    func selectSubjects() -> SyncUsageSummary.SubjectSelection {
        let (valid, orphaned) = validateRevisions()
        var selectedBySubject: [String: Input.SubjectRevision] = [:]
        var paused = orphaned
        var chains: [String: [Input.SubjectRevision]] = [:]
        var conflicts = Set<String>()
        var grants: [String: SyncUsageSummary.Grant] = [:]
        var pinned: [String: [Input.SubjectRevision]] = [:]
        var missingPinned = Set<String>()
        for state in input.reference.states {
            guard let digest = state.revision?.digest else { continue }
            var path: [Input.SubjectRevision] = []
            var current = valid[digest]
            while let revision = current, revision.subject == state.subject {
                path.append(revision)
                current = revision.previous.flatMap { valid[$0] }
            }
            if path.last?.revision == 1 {
                pinned[state.subject] = path.reversed()
            } else {
                missingPinned.insert(state.subject)
            }
        }
        paused.formUnion(missingPinned)
        let bySubject = Dictionary(grouping: valid.values, by: \.subject)
        for subject in bySubject.keys.sorted(by: Self.less) where !missingPinned.contains(subject) {
            let revisions = bySubject[subject] ?? []
            let roots = revisions.filter { $0.revision == 1 }.sorted {
                ($0.owner, $0.digest) < ($1.owner, $1.digest)
            }
            guard let root = pinned[subject]?.first ?? roots.first else { continue }
            var chain = pinned[subject] ?? [root]
            var selected = chain.last ?? root
            paused.remove(subject)
            if root.origin == "legacy" {
                let full = Set(input.devices.filter { ownerIsFull($0.id) }.map(\.id))
                grants[subject] = SyncUsageSummary.resolveGrant(root: root, records: input.consents,
                                                               fullOwners: full, closed: input.closedGrants)
            }
            if roots.count > 1 || chain.dropLast().contains(where: { parent in
                revisions.filter { $0.previous == parent.digest }.count > 1
            }) {
                conflicts.insert(subject)
                diagnostics.append("subject_conflict subject=\(subject)")
            }
            while true {
                let children = revisions.filter { $0.previous == selected.digest }
                guard let next = children.min(by: { ($0.owner, $0.digest) < ($1.owner, $1.digest) }) else { break }
                if children.count > 1 { conflicts.insert(subject); diagnostics.append("subject_conflict subject=\(subject)") }
                selected = next
                chain.append(next)
            }
            if let grant = grants[subject], grant.status != .open {
                selected.sharing = false
                if grant.status == .waiting || grant.status == .conflict || grant.verifiedWithdrawals.isEmpty { paused.insert(subject) }
            }
            // A verified final Mac snapshot remains readable, but its
            // authority to contribute imported history ends at removal.
            if let importer = selected.importer, let device = devices[importer],
               device.revoked && !device.unavailable {
                selected.sharing = false
            }
            selectedBySubject[subject] = selected
            chains[subject] = chain
        }
        return .init(selected: selectedBySubject, paused: paused, chains: chains, valid: valid,
                     conflicts: conflicts, diagnostics: diagnostics, grants: grants)
    }

    /// § 4.7 validation, in decision order so every record a resolution
    /// names has been judged first.
    func validHandoffs() -> [String: Input.HandoffRecord] {
        var valid: [String: Input.HandoffRecord] = [:]
        let readable = input.handoffs.filter {
            !input.unavailableSummaryOwners.contains($0.owner) && input.validClaims[$0.owner]?.contains($0.authorityClaim) == true
        }
        let present = Set(input.handoffs.map(\.digest))
        let byDigest = Dictionary(readable.map { ($0.digest, $0) }, uniquingKeysWith: { first, _ in first })
        let fixed = Dictionary(grouping: input.reference.states.flatMap(\.bindings), by: \.subject)
        let receipts = input.bindingReceipts.filter { receipt in
            guard !input.unavailableSummaryOwners.contains(receipt.owner),
                  input.validClaims[receipt.owner]?.contains(receipt.attestedClaim) == true,
                  input.validClaims.values.contains(where: { $0.contains(receipt.evidence.authorityClaim) }) else { return false }
            if let raw = byDigest[receipt.evidence.decisionDigest] {
                return SyncUsageSummary.BindingEvidence(raw) == receipt.evidence &&
                    raw.decision == receipt.decision && raw.resolves == receipt.resolves
            }
            if let prior = fixed[receipt.evidence.subject]?.first(where: { $0.decisionDigest == receipt.evidence.decisionDigest }) {
                return prior == receipt.evidence
            }
            return true
        }
        var aliases: [String: String] = [:]
        var operations = readable.map { (receipt: false, record: $0) }
        for group in Dictionary(grouping: receipts, by: { $0.evidence.decisionDigest }).values {
            guard let first = group.first, group.allSatisfy({ $0.evidence == first.evidence &&
                       $0.decision == first.decision && $0.resolves == first.resolves }) else { continue }
            // A receipt can stand in for a missing original, not repair an
            // original that fails validation. Aliases still require a valid target.
            if !present.contains(first.evidence.decisionDigest) {
                operations.append((receipt: true, record: first.proxy))
            }
            for item in group { aliases[item.digest] = first.evidence.decisionDigest }
        }
        operations.sort {
            ($0.record.decision, $0.receipt ? 0 : 1, $0.record.digest) <
                ($1.record.decision, $1.receipt ? 0 : 1, $1.record.digest)
        }
        var verifiedDecisions = Set<String>()
        for operation in operations {
            var record = operation.record
            let rawNames = record.resolves
            record.resolves = rawNames.map { aliases[$0] ?? $0 }
            if operation.receipt || record.decision == 1 {
                valid[record.digest] = record
                if !operation.receipt { verifiedDecisions.insert(record.digest) }
                continue
            }
            let named = record.resolves.compactMap { valid[$0] }
            let cited = Set(record.resolves)
            var visited = Set<String>()
            var parents = named.flatMap(\.resolves)
            var citesAncestor = false
            while let parent = parents.popLast() {
                if cited.contains(parent) { citesAncestor = true; break }
                if visited.insert(parent).inserted { parents.append(contentsOf: valid[parent]?.resolves ?? []) }
            }
            guard rawNames.allSatisfy({ aliases[$0] != nil || verifiedDecisions.contains($0) }),
                  named.count == record.resolves.count, cited.count == record.resolves.count,
                  record.sequence == 1, named.allSatisfy({ $0.via == record.via && $0.subject == record.subject && $0.sequence == 1 }),
                  SyncUsageSummary.handoffConflict(named),
                  zip(rawNames, named).contains(where: { raw, choice in
                      let readable = raw == choice.digest && verifiedDecisions.contains(raw)
                      return choice.writer == record.writer && choice.binding == record.binding &&
                          choice.hour == record.hour && choice.start == record.start &&
                          (record.markerHead == 0 || (readable && record.markerHead == choice.markerHead)) &&
                          (record.markerHash.isEmpty || (readable && record.markerHash == choice.markerHash))
                  }),
                  record.decision == (named.map(\.decision).max() ?? 0) + 1, !citesAncestor else { continue }
            if (fixed[record.subject] ?? []).contains(where: { prior in
                (record.writer == prior.writer || (record.binding == "bind" && prior.binding == "bind")) &&
                    !SyncUsageSummary.resolves(record, ancestor: prior.decisionDigest, in: valid)
            }) { continue }
            verifiedDecisions.insert(record.digest)
            valid[record.digest] = record
        }
        return valid
    }

    /// § 9.2 effective decisions and § 9.3's applied set, per `via`.
    private func decideVias(_ valid: [String: Input.HandoffRecord]) {
        let applied = Set(input.reference.states.flatMap(\.handoffs))
        let byVia = Dictionary(grouping: valid.values.filter { $0.sequence == 1 }, by: \.via)
        for via in byVia.keys.sorted(by: Self.less) {
            let records = byVia[via] ?? []
            let superseded = Set(records.filter { $0.decision >= 2 }.flatMap(\.resolves))
            let tips = records.filter { !superseded.contains($0.digest) }.sorted { Self.less($0.digest, $1.digest) }
            let byWriter = Dictionary(grouping: tips, by: \.writer)
            let disagree = byWriter.values.contains { Set($0.map { "\($0.binding)|\($0.hour)" }).count > 1 }
            let binders = byWriter.filter { $0.value.contains { $0.binding == "bind" } }.count
            var state = ViaState()
            state.involved = Set(tips.map(\.writer))
            state.tips = tips.map(\.digest)
            // § 9.2: every writer whose records a resolution names, all now
            // superseded, has an effective reject — in conflict or not.
            for record in records where superseded.contains(record.digest) && byWriter[record.writer] == nil {
                state.rejected.insert(record.writer)
                state.rejectHours[record.writer] = min(state.rejectHours[record.writer] ?? record.hour, record.hour)
            }
            if !disagree && binders <= 1 {
                for writer in byWriter.keys.sorted(by: Self.less) {
                    guard let first = byWriter[writer]?.first else { continue }
                    if first.binding == "bind" {
                        state.evidence = SyncUsageSummary.BindingEvidence(first)
                        state.contractWriter = writer
                        state.contractStart = first.start
                        state.bound = first.hour
                    } else {
                        state.rejected.insert(writer)
                        state.rejectHours[writer] = first.hour
                    }
                }
                state.applied = tips.map(\.digest)
            } else {
                state.conflict = true
                state.conflictFrom = tips.map(\.hour).min()
                // Every applied record still among the tips stays applied,
                // as long as those records still agree with one another;
                // otherwise no decision is applied.
                let kept = tips.filter { applied.contains($0.digest) }
                let keptByWriter = Dictionary(grouping: kept, by: \.writer)
                let keptDisagree = keptByWriter.values.contains { Set($0.map { "\($0.binding)|\($0.hour)" }).count > 1 }
                let keptBinders = keptByWriter.filter { $0.value.contains { $0.binding == "bind" } }.count
                if !kept.isEmpty && !keptDisagree && keptBinders <= 1 {
                    state.applied = kept.map(\.digest)
                    for writer in keptByWriter.keys.sorted(by: Self.less) {
                        guard let first = keptByWriter[writer]?.first else { continue }
                        if first.binding == "bind" {
                            state.evidence = SyncUsageSummary.BindingEvidence(first)
                            state.contractWriter = writer
                            state.contractStart = first.start
                            state.bound = first.hour
                        } else {
                            state.rejected.insert(writer)
                            state.rejectHours[writer] = first.hour
                        }
                    }
                } else {
                    state.bound = tips.filter { $0.binding == "bind" }.map(\.hour).min()
                }
                for (writer, choices) in byWriter where !state.rejected.contains(writer) {
                    guard let reject = choices.first, reject.binding == "reject",
                          choices.allSatisfy({ $0.binding == "reject" && $0.hour == reject.hour }) else { continue }
                    state.rejected.insert(writer)
                    state.rejectHours[writer] = reject.hour
                }
                diagnostics.append("handoff_conflict via=\(via)")
            }
            vias[via] = state
        }
    }

    private func preserveContracts(_ valid: [String: Input.HandoffRecord]) {
        let receipts = input.bindingReceipts.filter { receipt in
            guard input.validClaims[receipt.owner]?.contains(receipt.attestedClaim) == true,
                  input.validClaims.values.contains(where: { $0.contains(receipt.evidence.authorityClaim) }),
                  !input.unavailableSummaryOwners.contains(receipt.owner) else { return false }
            return valid[receipt.evidence.decisionDigest].map { SyncUsageSummary.BindingEvidence($0) == receipt.evidence } ?? true
        }
        let confirmed = Dictionary(grouping: input.reference.states.flatMap(\.bindings).filter { $0.binding == "bind" }, by: \.via)
        let candidates = Dictionary(grouping: receipts.filter { receipt in
            receipt.evidence.binding == "bind" &&
                vias[receipt.evidence.via]?.tips.contains(receipt.evidence.decisionDigest) == true
        }.map(\.evidence), by: \.via)
        let bindTips = vias.values.flatMap(\.tips).compactMap { valid[$0] }.filter { $0.binding == "bind" }
        let pinnedBinds = confirmed.values.flatMap { $0 }
        func crossesSubject(_ evidence: SyncUsageSummary.BindingEvidence) -> Bool {
            guard evidence.binding == "bind" else { return false }
            return bindTips.contains { $0.writer == evidence.writer && $0.subject != evidence.subject } ||
                pinnedBinds.contains { $0.writer == evidence.writer && $0.subject != evidence.subject }
        }
        for (via, tips) in Dictionary(grouping: bindTips, by: \.via) where confirmed[via] == nil {
            guard let cross = tips.first(where: { crossesSubject(.init($0)) }), var current = vias[via] else { continue }
            current.conflict = true
            current.conflictFrom = min(current.conflictFrom ?? cross.hour, cross.hour)
            current.contractWriter = nil
            current.contractStart = nil
            current.bound = nil
            current.evidence = nil
            current.applied = current.applied.filter { valid[$0]?.binding == "reject" }
            vias[via] = current
        }
        for via in Set(confirmed.keys).union(candidates.keys) {
            let evidence = confirmed[via] ?? candidates[via] ?? []
            guard let first = evidence.first else { continue }
            var current = vias[via] ?? ViaState()
            if !evidence.allSatisfy({ $0 == first }) {
                // Conflicting evidence cannot authorize the remaining tip
                // to silently take over the contract on a cold reader.
                current.conflict = true
                current.awaitingEvidence = true
                current.contractWriter = nil
                current.contractStart = nil
                current.bound = nil
                current.evidence = nil
                current.applied = []
                current.involved.formUnion(evidence.map(\.writer))
                vias[via] = current
                continue
            }
            let replacement = current.tips.compactMap { valid[$0] }.first {
                SyncUsageSummary.resolves($0, ancestor: first.decisionDigest, in: valid)
            }
            if let replacement, !current.conflict {
                let evidence = SyncUsageSummary.BindingEvidence(replacement)
                if !crossesSubject(evidence) {
                    current.evidence = evidence
                    vias[via] = current
                    continue
                }
                current.conflict = true
            }
            if crossesSubject(first) {
                current.conflict = true
                if confirmed[via] == nil { continue }
            }
            let competing = current.tips.compactMap { valid[$0] }.filter { $0.decision != 0 && $0.digest != first.decisionDigest }
            if competing.contains(where: { record in
                (record.writer == first.writer && (record.binding != first.binding || record.hour != first.hour)) ||
                    (record.writer != first.writer && record.binding == "bind" && first.binding == "bind")
            }) { current.conflict = true }
            current.evidence = first
            current.awaitingEvidence = valid[first.decisionDigest].map(SyncUsageSummary.BindingEvidence.init) != first
            current.contractWriter = first.writer
            current.contractStart = first.start
            current.bound = first.hour
            let independent = current.applied.filter { valid[$0]?.binding == "reject" && valid[$0]?.writer != first.writer }
            current.applied = Array(Set(independent + [first.decisionDigest])).sorted()
            vias[via] = current
        }
    }

    static func validZone(_ zone: String?) -> String? {
        guard let zone, !zone.isEmpty, zone.utf8.count <= 64, TimeZone(identifier: zone) != nil else { return nil }
        return zone
    }

    /// § 6 step 3 with § 9.2 and § 9.3.
    func classifyWriters(_ selection: SyncUsageSummary.SubjectSelection, coveragePaused: Set<String>) {
        let paused = selection.paused.union(coveragePaused)
        let subjects = selection.selected.mapValues { Subject(revision: $0, paused: paused.contains($0.subject)) }
        let suspended = input.reference.states.filter {
            $0.revision != nil && paused.contains($0.subject) && selection.selected[$0.subject] == nil
        }.sorted { Self.less($0.subject, $1.subject) }
        for state in suspended where state.subject.hasPrefix("s-") {
            if let via = state.legacyVia {
                suspendedVias[state.subject] = via
            } else {
                // Use all readable evidence, including revisions from a
                // chain other than the unreadable adopted root.
                let revisions = input.subjects.filter {
                    $0.subject == state.subject && !input.unavailableSummaryOwners.contains($0.owner)
                }
                let handoffs = input.handoffs.filter {
                    $0.subject == state.subject && state.handoffs.contains($0.digest)
                        && !input.unavailableSummaryOwners.contains($0.owner)
                }
                let coverage = input.legacyFeeds.compactMap { feed -> Input.Coverage? in
                    guard feed.subject == state.subject, devices[feed.importer]?.unavailable != true,
                          let record = feed.coverage, record.subject == state.subject, record.via == feed.via else { return nil }
                    return record
                }
                let trusted = input.trusted.filter { $0.subject == state.subject && $0.coverage.subject == state.subject }
                let candidates = Set(revisions.compactMap(\.legacyProducer) + handoffs.map(\.via)
                    + coverage.map(\.via) + trusted.map(\.coverage.via))
                if candidates.count == 1 { suspendedVias[state.subject] = candidates.first }
            }
        }
        let valid = validHandoffs()
        readableHandoffs = Set(valid.keys)
        decideVias(valid)
        preserveContracts(valid)
        for state in input.reference.states {
            for evidence in state.bindings where evidence.binding == "reject" {
                var via = vias[evidence.via] ?? ViaState()
                let replacement = via.tips.compactMap { valid[$0] }.contains { SyncUsageSummary.resolves($0, ancestor: evidence.decisionDigest, in: valid) }
                if !replacement {
                    via.rejected.insert(evidence.writer)
                    via.rejectHours[evidence.writer] = evidence.hour
                    vias[evidence.via] = via
                }
            }
        }
        for state in input.reference.states where !state.bindings.contains(where: { $0.binding == "bind" }) &&
            (state.link == "bound" || state.link == "confirm_again") &&
            !state.handoffs.isEmpty && state.handoffs.contains(where: { valid[$0] == nil }) {
            guard let via = state.legacyVia ?? selection.selected[state.subject]?.legacyProducer,
                  !(vias[via]?.evidence.map { state.handoffs.contains($0.decisionDigest) } ?? false) else { continue }
            vias[via]?.bound = nil
            vias[via]?.contractWriter = nil
            vias[via]?.contractStart = nil
            vias[via]?.evidence = nil
            vias[via]?.applied.removeAll(where: { valid[$0]?.binding == "bind" })
            vias[via]?.awaitingEvidence = true
        }
        let identities = Dictionary(grouping: selection.selected.values.filter { $0.legacyProducer != nil },
                                    by: { $0.legacyProducer ?? "" })
        for (via, subjects) in identities where subjects.count > 1 {
            vias[via]?.bound = nil
        }
        var sharedByVia: [String: Subject] = [:]
        var anyByVia: [String: Subject] = [:]
        for id in subjects.keys.sorted(by: Self.less) {
            guard let subject = subjects[id], let via = subject.via else { continue }
            if anyByVia[via] == nil { anyByVia[via] = subject }
            if subject.sharing, sharedByVia[via] == nil { sharedByVia[via] = subject }
        }
        var contracts: [String: String] = [:]
        let bindings = vias.compactMap { via, state in state.contractWriter.map { (writer: $0, via: via) } }
        for (writer, covered) in Dictionary(grouping: bindings, by: \.writer) where covered.count == 1 {
            contracts[writer] = covered[0].via
        }
        // § 9.2 lost decisions: a writer the reference result named for a
        // subject whose applied record is no longer readable, or that it
        // already held as `confirm_again`, stays held until the user
        // confirms again. Keyed by writer, the `via` of that subject.
        var lost: [String: String] = [:]
        for state in input.reference.states.sorted(by: { Self.less($0.subject, $1.subject) }) {
            guard let subject = subjects[state.subject], subject.sharing, let via = subject.via,
                  state.link == "confirm_again" || state.handoffs.contains(where: { valid[$0] == nil }) else { continue }
            for writer in state.writers where lost[writer].map({ Self.less(via, $0) }) ?? true { lost[writer] = via }
        }
        // § 9.3: a writer that takes part in a conflicted `via` is classified
        // by the conflict whatever its marker says now.
        var participant: [String: String] = [:]
        for via in vias.keys.sorted(by: Self.less).reversed() {
            guard let state = vias[via], state.conflict, sharedByVia[via] != nil else { continue }
            for writer in state.involved { participant[writer] = via }
        }
        func firstEvent(_ id: String) -> Int64? {
            (input.writerEvents[id] ?? []).filter { $0.via == nil && $0.tool.supportsTokenCost }.map(\.t).min()
        }
        for device in input.devices.sorted(by: { Self.less($0.id, $1.id) })
        where device.kind == .writer && !device.unavailable {
            let id = device.id
            let previousWriter = suspended.first { $0.subject == id }
            let ownZone = subjects[id]?.zone ?? Self.validZone(previousWriter?.timeZone)
                ?? Self.validZone(device.timeZone) ?? "UTC"
            var plan = WriterPlan(id: id, link: "none", held: false, lower: nil, subject: id, zone: ownZone)
            defer { writers[id] = plan }
            guard device.deviceHeadVerified else {
                plan.held = true
                diagnostics.append("writer_device_head_missing writer=\(id)")
                // A contract already names this writer: v1 stays bounded at
                // H, so the legacy subject's days from the contract start are
                // unknown until the writer's events can be read.
                if let via = contracts[id], let state = vias[via] {
                    plan.via = via
                    plan.heldFrom = state.contractStart
                }
                continue
            }
            if let via = contracts[id], let state = vias[via] {
                plan.link = state.awaitingEvidence ? "confirm_again" : "bound"
                plan.lower = state.contractStart
                plan.via = via
                plan.handoffs = state.applied
                if let subject = sharedByVia[via], let zone = subject.zone {
                    plan.subject = subject.id
                    plan.zone = zone
                } else if let zone = anyByVia[via]?.zone {
                    plan.zone = zone
                } else if let pinned = suspended.first(where: { previous in
                    previous.writers.contains(id) && valid.values.contains { $0.subject == previous.subject && $0.via == via }
                }), let zone = Self.validZone(pinned.timeZone) {
                    plan.zone = zone
                }
                if let marker = device.marker, marker.via != via || marker.hour != state.bound {
                    diagnostics.append("bound_marker_differs writer=\(id)")
                }
                continue
            }
            // L3: a rejected writer counts as its own device from the reject
            // record's hour, marker or not, conflict or not.
            func reject(_ state: ViaState) {
                plan.link = "rejected"
                plan.lower = state.rejectHours[id]
                plan.handoffs = state.applied
            }
            if let via = participant[id], let state = vias[via] {
                plan.via = via
                if state.rejected.contains(id) {
                    reject(state)
                } else {
                    plan.link = "conflict"
                    plan.held = true
                    plan.heldFrom = state.conflictFrom ?? device.marker?.hour
                }
                continue
            }
            let markerVia = device.marker.flatMap { Input.isUUID($0.via) ? $0.via : nil }
            var lostPin = false
            for previous in suspended where previous.writers.contains(id) &&
                (previous.link == "confirm_again" ||
                 (previous.link == "bound" && previous.handoffs.contains { valid[$0] == nil })) {
                if let markerVia, let oldVia = suspendedVias[previous.subject], markerVia != oldVia {
                    movedWriters[previous.subject, default: []].insert(id)
                } else {
                    lostPin = true
                }
            }
            if lostPin {
                if let via = vias.keys.sorted(by: Self.less).first(where: { vias[$0]?.rejected.contains(id) == true }),
                   let decision = vias[via] {
                    plan.via = via
                    reject(decision)
                } else {
                    plan.link = "confirm_again"
                    plan.held = true
                    plan.heldFrom = device.marker?.hour ?? firstEvent(id)
                }
                continue
            }
            // L1: a lost decision holds the writer only while its marker
            // still names that `via` or it has none; a marker naming another
            // `via` decides below like any other.
            if markerVia == nil, let via = lost[id], sharedByVia[via] != nil {
                // The lost decision's writer no longer carries a marker (a
                // bound writer may drop it): still held, from its first
                // event, the earliest hour it could have counted — unless a
                // readable reject for it on that `via` decides (L2).
                let state = vias[via] ?? ViaState()
                plan.via = via
                if state.rejected.contains(id) {
                    reject(state)
                } else {
                    plan.link = "confirm_again"
                    plan.held = true
                    plan.heldFrom = firstEvent(id)
                }
                continue
            }
            guard let marker = device.marker, let via = markerVia else {
                // L3: no marker, but an effective reject on some `via`,
                // shared or not — a reject does not lapse with the legacy
                // subject's sharing (the smallest, when there are several).
                if let via = vias.keys.sorted(by: Self.less).first(where: { vias[$0]?.rejected.contains(id) == true }),
                   let state = vias[via] {
                    plan.via = via
                    reject(state)
                }
                continue
            }
            plan.via = via
            let state = vias[via] ?? ViaState()
            if state.rejected.contains(id) {
                reject(state)
            } else if sharedByVia[via] == nil {
                plan.link = "own"
                plan.lower = marker.hour
            } else if lost[id] == via {
                // L1: the lost decision still holds a writer whose marker
                // names its `via`, ahead of the table's general rows.
                plan.link = "confirm_again"
                plan.held = true
                plan.heldFrom = marker.hour
            } else if state.conflict {
                plan.link = "conflict"
                plan.held = true
                plan.heldFrom = state.conflictFrom ?? marker.hour
            } else if let other = state.contractWriter {
                plan.link = devices[other]?.revoked == true ? "needs_recovery" : "conflict"
                plan.held = true
                plan.heldFrom = marker.hour
            } else {
                plan.link = "waiting"
                plan.held = true
                plan.heldFrom = marker.hour
            }
        }
    }
}

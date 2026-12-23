import Foundation

extension UsageProjectionContext {
    static func key(_ importer: String, _ subject: String) -> String { importer + "|" + subject }

    /// § 6 step 1, the pure half: recount and redigest each feed against its
    /// coverage; a match becomes the subject's trusted set.
    func verifyCoverage() {
        // Facts are kept in `lid` order (UTF-8) so a trusted set never
        // depends on the order its parts arrived in.
        // Two rows for one importer and subject: the later head wins, by a
        // rule that does not depend on the order the rows arrived in.
        for var set in input.trusted {
            set.facts.sort { Self.less($0.lid, $1.lid) }
            let key = Self.key(set.importer, set.subject)
            if let current = trusted[key], !Self.trustedPrecedes(current, set) { continue }
            trusted[key] = set
        }
        let ordered = input.legacyFeeds.sorted {
            ($0.importer, $0.subject, $0.via) < ($1.importer, $1.subject, $1.via)
        }
        for feed in ordered {
            // A6: an unavailable owner's `usage` records do not exist for
            // this run; its feed neither refreshes a trusted set nor names a
            // subject.
            guard devices[feed.importer]?.unavailable != true else { continue }
            let key = Self.key(feed.importer, feed.subject)
            guard let coverage = feed.coverage, coverage.subject == feed.subject, coverage.via == feed.via else {
                continue
            }
            feeds[key] = feed
            let facts = feed.facts.sorted { Self.less($0.lid, $1.lid) }
            let lids = Set(facts.map(\.lid))
            if lids.count == facts.count, Int64(facts.count) == coverage.factCount,
               Input.factsDigest(facts) == coverage.factsDigest {
                verified.insert(key)
                trusted[key] = Input.TrustedLegacySet(importer: feed.importer, subject: feed.subject, head: feed.head,
                                                      headHash: feed.headHash, coverage: coverage, facts: facts)
            } else {
                failed.insert(key)
                diagnostics.append("coverage_check_failed owner=\(feed.importer) kind=usage_legacy_hour"
                    + " facts=\(facts.count) expected=\(coverage.factCount)")
            }
        }
    }

    /// The order in which a trusted row replaces another for the same key:
    /// head, then head hash, coverage digest and facts digest, by bytes.
    static func trustedPrecedes(_ a: Input.TrustedLegacySet, _ b: Input.TrustedLegacySet) -> Bool {
        if a.head != b.head { return a.head < b.head }
        if a.headHash != b.headHash { return less(a.headHash, b.headHash) }
        if a.coverage.factsDigest != b.coverage.factsDigest { return less(a.coverage.factsDigest, b.coverage.factsDigest) }
        if a.coverage.factCount != b.coverage.factCount { return a.coverage.factCount < b.coverage.factCount }
        return less(Input.factsDigest(a.facts), Input.factsDigest(b.facts))
    }

    private func ownerIsFull(_ owner: String) -> Bool { devices[owner]?.kind == .full }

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
                valid[revision.digest] = revision
                continue
            }
            guard let previous = revision.previous else { continue }
            guard let parent = valid[previous], parent.subject == revision.subject,
                  parent.revision == revision.revision - 1, parent.origin == revision.origin,
                  parent.legacyWorkspace == revision.legacyWorkspace, parent.legacyProducer == revision.legacyProducer,
                  parent.importer == revision.importer, parent.writer == revision.writer,
                  parent.timeZone == revision.timeZone else { continue }
            let renamed = parent.name != revision.name
            let shared = parent.sharing != revision.sharing
            guard renamed != shared else { continue }
            if renamed {
                if revision.origin == "legacy" ? revision.owner != revision.importer : !ownerIsFull(revision.owner) {
                    continue
                }
            } else if parent.sharing {
                // Withdrawal: any full Mac.
            } else {
                // Restore: the importer only, undoing the withdrawal it names.
                guard revision.owner == revision.importer, let grand = parent.previous,
                      valid[grand]?.sharing == true else { continue }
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
    func selectSubjects() {
        let (valid, orphaned) = validateRevisions()
        validRevisions = valid
        var pinned: [String: String] = [:]
        for state in input.reference.states {
            guard let digest = state.revision?.digest else { continue }
            var current = valid[digest]
            while let revision = current, revision.revision > 1 { current = revision.previous.flatMap { valid[$0] } }
            if let root = current, root.subject == state.subject { pinned[state.subject] = root.digest }
        }
        let bySubject = Dictionary(grouping: valid.values, by: \.subject)
        for subject in bySubject.keys.sorted(by: Self.less) {
            let revisions = bySubject[subject] ?? []
            let roots = revisions.filter { $0.revision == 1 }.sorted {
                ($0.owner, $0.digest) < ($1.owner, $1.digest)
            }
            guard var selected = pinned[subject].flatMap({ valid[$0] }) ?? roots.first else { continue }
            if roots.count > 1 { diagnostics.append("subject_conflict subject=\(subject)") }
            while true {
                let children = revisions.filter { $0.previous == selected.digest }
                let withdrawals = children.filter { selected.sharing && !$0.sharing }
                let pool = withdrawals.isEmpty ? children : withdrawals
                guard let next = pool.min(by: { ($0.owner, $0.digest) < ($1.owner, $1.digest) }) else { break }
                if children.count > 1 { diagnostics.append("subject_conflict subject=\(subject)") }
                selected = next
            }
            if selected.origin == "writer" {
                writerRevisions[subject] = selected
            } else {
                var entry = LegacySubject(id: subject, revision: selected)
                entry.paused = orphaned.contains(subject)
                legacy[subject] = entry
            }
        }
        for feed in feeds.values.sorted(by: { Self.less($0.subject, $1.subject) })
        where legacy[feed.subject] == nil && !feed.subject.isEmpty {
            legacy[feed.subject] = LegacySubject(id: feed.subject, revision: nil)
        }
    }

    /// § 8.7: each legacy subject's history state from the selected
    /// importer's trusted coverage, and the days it leaves unknown.
    func resolveHistory() {
        for id in legacy.keys.sorted(by: Self.less) {
            guard var subject = legacy[id] else { continue }
            defer { legacy[id] = subject }
            guard let revision = subject.revision, let importer = revision.importer else {
                subject.history = "unknown"
                subject.historyReason = "revision_missing"
                continue
            }
            let key = Self.key(importer, id)
            if !revision.sharing || subject.paused {
                subject.history = "withdrawn"
                subject.historyReason = subject.paused ? "sharing_paused" : nil
                continue
            }
            if devices[importer]?.unavailable == true {
                subject.history = "unknown"
                subject.historyReason = "importer_unavailable"
                continue
            }
            var coverage: Input.Coverage
            var checkFailed = false
            if feeds[key] != nil {
                if verified.contains(key), let set = trusted[key] {
                    coverage = set.coverage
                } else if let set = trusted[key] {
                    coverage = set.coverage
                    checkFailed = true
                } else {
                    subject.history = "unknown"
                    subject.historyReason = "coverage_missing"
                    continue
                }
            } else {
                subject.history = "unknown"
                subject.historyReason = trusted[key] == nil ? "not_started" : "coverage_missing"
                continue
            }
            if coverage.state == "withdrawn" {
                subject.paused = true
                subject.history = "withdrawn"
                subject.historyReason = "sharing_paused"
                continue
            }
            if !checkFailed, coverage.state == "backfilling", coverage.firstT == nil, coverage.forwardedThrough == nil {
                subject.history = "unknown"
                subject.historyReason = "not_started"
                continue
            }
            subject.facts = trusted[key]?.facts ?? []
            subject.forwardedThrough = coverage.forwardedThrough
            subject.earlierMissing = coverage.gaps.contains { $0.reason == "before_first_sequence" }
            let openFrom = coverage.forwardedThrough ?? coverage.firstT
            for gap in coverage.gaps {
                guard let from = gap.from else { continue }
                subject.unknown.append((from, gap.to))
            }
            let revoked = devices[importer]?.revoked == true
            if checkFailed {
                subject.history = "check_failed"
                for range in coverage.pending { subject.unknown.append((range.from, range.to)) }
                if let openFrom { subject.unknown.append((openFrom, nil)) }
                continue
            }
            switch coverage.state {
            case "backfilling", "catching_up":
                if revoked {
                    subject.history = "gap"
                    subject.historyReason = "importer_revoked"
                } else {
                    subject.history = "importing"
                    if coverage.gaps.contains(where: { $0.reason == "storage_limit" && $0.to == nil }) {
                        subject.historyReason = "storage_limit"
                    }
                }
                if coverage.state == "catching_up" {
                    for range in coverage.pending { subject.unknown.append((range.from, range.to)) }
                }
                if let openFrom { subject.unknown.append((openFrom, nil)) }
            case "complete":
                subject.history = "complete"
            default:
                subject.history = "gap"
                if coverage.gaps.contains(where: { $0.reason == "v1_stuck" }) {
                    subject.historyReason = "v1_stuck"
                } else if coverage.gaps.contains(where: { $0.reason == "out_of_bounds" }) {
                    subject.historyReason = "out_of_bounds"
                }
            }
        }
    }
}

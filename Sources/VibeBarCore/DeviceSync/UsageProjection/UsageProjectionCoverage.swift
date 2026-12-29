import Foundation

extension UsageProjectionContext {
    static func key(_ importer: String, _ subject: String) -> String { importer + "|" + subject }

    /// § 6 step 1, the pure half: recount and redigest each feed against its
    /// coverage; a match becomes the subject's trusted set.
    func verifyCoverage(streamed: Bool) {
        streamedRead = streamed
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
            // In a snapshot read, classification validates the ordered
            // feed before any provisional totals leave this context.
            if streamed ? !coverage.hasRejectedPart : SyncUsageSummary.coverageMatches(coverage, facts: facts) {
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

    func applySubjects(_ selection: SyncUsageSummary.SubjectSelection) {
        diagnostics.append(contentsOf: selection.diagnostics)
        for (subject, selected) in selection.selected {
            if selected.origin == "writer" {
                writerRevisions[subject] = selected
            } else {
                var entry = LegacySubject(id: subject, revision: selected)
                entry.paused = selection.paused.contains(subject)
                legacy[subject] = entry
            }
        }
        for subject in selection.paused where subject.hasPrefix("s-") && legacy[subject] == nil {
            legacy[subject] = LegacySubject(id: subject, revision: nil, paused: true)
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
            if subject.paused {
                subject.history = "withdrawn"
                subject.historyReason = "sharing_paused"
                continue
            }
            guard let revision = subject.revision, let importer = revision.importer else {
                subject.history = "unknown"
                subject.historyReason = "revision_missing"
                continue
            }
            let key = Self.key(importer, id)
            if !revision.sharing {
                subject.history = "withdrawn"
                continue
            }
            var coverage: Input.Coverage
            var checkFailed = false
            let terminal = devices[importer]?.unavailable == true
            if terminal {
                guard devices[importer]?.revoked == true, let prior = trusted[key],
                      prior.coverage.via == revision.legacyProducer, prior.coverage.factCount > 0,
                      !prior.coverage.hasRejectedPart, prior.coverage.state != "withdrawn" else {
                    subject.history = "unknown"
                    subject.historyReason = "importer_unavailable"
                    continue
                }
                coverage = prior.coverage
            } else if feeds[key] != nil {
                if verified.contains(key), let set = trusted[key] {
                    coverage = set.coverage
                } else if let set = trusted[key] {
                    coverage = set.coverage
                    checkFailed = true
                } else {
                    // Only unknown can carry coverage_missing on the wire.
                    // Custom selections also expose a local verification failure.
                    subject.history = !isGroup && streamedRead && failed.contains(key) ? "check_failed" : "unknown"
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
            if terminal {
                subject.history = "gap"
                subject.historyReason = "importer_revoked"
                if coverage.state == "catching_up" {
                    for range in coverage.pending { subject.unknown.append((range.from, range.to)) }
                }
                if let openFrom { subject.unknown.append((openFrom, nil)) }
                continue
            }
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

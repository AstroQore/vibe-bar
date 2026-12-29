import Foundation

/// The reference reconciler of `docs/device-sync-usage-summary.md` § 12.1:
/// a deliberately naive second implementation of § 6 steps 2–13. It loads
/// every input, decides each event and fact on its own by pairwise
/// comparison, and keeps its own calendar arithmetic. It shares only the
/// input and output containers, the wire DTO decoders, the `SyncCrypto`
/// digests and the per-model price functions with the calculator; its
/// independence test forbids the calculator's names in this directory.
///
/// Where § 12.1 asks for a route that is not a restatement of the
/// calculator's, it takes one:
/// - handoffs: every writer's standing on a `via` is read from all of its
///   records at once (set aside by a resolution, or the positions its live
///   records take), and the `via` verdict is built from those standings;
/// - history: one ordered rule table decides state and reason, and the
///   coverage effects follow from the verdict;
/// - freezing walks day labels, deciding each day's finality and withdrawn
///   tools once, then the records of that day;
/// - the regenerate reason compares contributor sets in both directions at
///   once and asks, for every contributor that left, whether it departed.
///
/// Internal: tests reach it through `@testable import`, and production code
/// has one entry point, the calculator.
enum UsageReconciler {
    struct Output: Sendable, Equatable {
        var days: [UsageSummaryDay]
        var states: [UsageSummaryState]
        var unrecoverableThrough: String?
        /// What each final record was frozen from, as the calculator keeps it.
        var fingerprints: [String: UsageSummaryFingerprint]
        /// Digest → sorted members, for every snapshot `fingerprints` names.
        var scopeSnapshots: [String: [String]]
        /// Custom selections only: final day labels it cannot compute.
        var expiredDays: [String]
    }

    static func reconcile(_ input: UsageSummaryInput) -> Output {
        Pass(input).run()
    }
}

// MARK: - Calendar (proleptic Gregorian, from day numbers)

private enum Civil {
    static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 { a % b < 0 ? a / b - 1 : a / b }

    /// Day number (days since 1970-01-01) → year, month, day.
    static func date(_ z0: Int64) -> (Int64, Int64, Int64) {
        let z = z0 + 719_468
        let era = floorDiv(z, 146_097)
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        return (yoe + era * 400 + (m <= 2 ? 1 : 0), m, d)
    }

    static func number(_ y0: Int64, _ m: Int64, _ d: Int64) -> Int64 {
        let y = m <= 2 ? y0 - 1 : y0
        let era = floorDiv(y, 400)
        let yoe = y - era * 400
        let mp = m > 2 ? m - 3 : m + 9
        let doy = (153 * mp + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    static func text(_ n: Int64) -> String {
        let (y, m, d) = date(n)
        return String(format: "%04lld-%02lld-%02lld", y, m, d)
    }

    static func parse(_ text: String) -> Int64? {
        let parts = text.split(separator: "-")
        guard parts.count == 3, let y = Int64(parts[0]), let m = Int64(parts[1]), let d = Int64(parts[2]) else {
            return nil
        }
        return number(y, m, d)
    }

    static func local(_ t: Int64, _ zone: String) -> String { text(localNumber(t, zone)) }

    /// The day number `t` falls on in `zone`.
    static func localNumber(_ t: Int64, _ zone: String) -> Int64 {
        let offset = Int64((TimeZone(identifier: zone) ?? TimeZone(secondsFromGMT: 0)!)
            .secondsFromGMT(for: Date(timeIntervalSince1970: Double(t))))
        return floorDiv(plus(t, offset), 86_400)
    }

    static func utc(_ t: Int64) -> String { text(floorDiv(t, 86_400)) }
}

private func before(_ a: String, _ b: String) -> Bool { a.utf8.lexicographicallyPrecedes(b.utf8) }

/// Addition and subtraction that saturate instead of trapping. Value inputs
/// bypass the wire bounds; the calculator reports the overflow, and the
/// reconciler only has to stay alive and exact below the bound.
private func plus(_ a: Int64, _ b: Int64) -> Int64 {
    let (value, overflow) = a.addingReportingOverflow(b)
    return overflow ? (b < 0 ? .min : .max) : value
}

private func minus(_ a: Int64, _ b: Int64) -> Int64 {
    let (value, overflow) = a.subtractingReportingOverflow(b)
    return overflow ? (b > 0 ? .min : .max) : value
}

private func total<S: Sequence>(_ values: S) -> Int64 where S.Element == Int64 { values.reduce(0, plus) }

/// A model's identity is its UTF-8 byte sequence, never Swift's canonical
/// string equality.
private typealias ModelKey = [UInt8]

private func modelKey(_ name: String) -> ModelKey { Array(name.utf8) }

private func modelName(_ key: ModelKey) -> String { String(decoding: key, as: UTF8.self) }

// MARK: - One pass

private final class Pass {
    typealias In = UsageSummaryInput
    typealias Row = UsageSummaryInput.ModelRow

    let input: In
    let custom: Set<String>?
    var roster: [String: In.Device] = [:]

    init(_ input: In) {
        self.input = input
        if case let .custom(set) = input.scope { custom = set } else { custom = nil }
        for device in input.devices where roster[device.id] == nil { roster[device.id] = device }
    }

    func selected(_ subject: String) -> Bool { custom.map { $0.contains(subject) } ?? true }

    func usable(_ owner: String) -> Bool { roster[owner]?.unavailable != true }

    // MARK: Subjects

    struct Legacy {
        var id: String
        var revision: In.SubjectRevision?
        var paused = false
        var history: String?
        var reason: String?
        var earlier = false
        var forwarded: Int64?
        var facts: [In.LegacyFact] = []
        var unknown: [(Int64, Int64?)] = []
        var on: Bool { revision?.sharing == true && !paused }
    }

    var legacies: [String: Legacy] = [:]
    var writerRevision: [String: In.SubjectRevision] = [:]
    var trustedRows: [String: In.TrustedLegacySet] = [:]
    var feedPresent: Set<String> = []
    var feedMatched: Set<String> = []

    /// Two stored rows for one importer and subject: the higher head is the
    /// later verification; the rest only makes the choice order-free.
    static func later(_ a: In.TrustedLegacySet, than b: In.TrustedLegacySet) -> Bool {
        if a.head != b.head { return a.head > b.head }
        if a.headHash != b.headHash { return before(b.headHash, a.headHash) }
        if a.coverage.factsDigest != b.coverage.factsDigest { return before(b.coverage.factsDigest, a.coverage.factsDigest) }
        return a.facts.count > b.facts.count
    }

    func checkFeeds() {
        for row in input.trusted {
            let key = row.importer + "|" + row.subject
            if let held = trustedRows[key], !Self.later(row, than: held) { continue }
            trustedRows[key] = row
        }
        // A6: an unavailable importer's `usage` records do not exist.
        for feed in input.legacyFeeds where usable(feed.importer) {
            guard let coverage = feed.coverage, coverage.subject == feed.subject, coverage.via == feed.via else {
                continue
            }
            let key = feed.importer + "|" + feed.subject
            feedPresent.insert(key)
            var data = Data()
            for fact in feed.facts.sorted(by: { before($0.lid, $1.lid) }) {
                data.append(SyncCrypto.fields([.text(fact.lid), .text(fact.hash)]))
            }
            let digest = SyncCrypto.b64(SyncCrypto.sha(data))
            let distinct = Set(feed.facts.map(\.lid)).count == feed.facts.count
            if distinct, Int64(feed.facts.count) == coverage.factCount, digest == coverage.factsDigest {
                feedMatched.insert(key)
                trustedRows[key] = In.TrustedLegacySet(importer: feed.importer, subject: feed.subject, head: feed.head,
                                                      headHash: feed.headHash, coverage: coverage, facts: feed.facts)
            }
        }
    }

    var revisionMemo: [String: Bool] = [:]

    /// Validity depends on who published the copy, so the memo is keyed by
    /// owner as well as payload: a replayed copy never decides for the
    /// original.
    func revisionValid(_ rev: In.SubjectRevision) -> Bool {
        let key = rev.owner + "|" + rev.subject + "|" + rev.digest
        if let known = revisionMemo[key] { return known }
        let result = judgeRevision(rev)
        revisionMemo[key] = result
        return result
    }

    func judgeRevision(_ rev: In.SubjectRevision) -> Bool {
        guard roster[rev.owner]?.kind == .full, !input.unavailableSummaryOwners.contains(rev.owner) else { return false }
        if rev.revision == 1 {
            if rev.origin == "legacy" { return rev.importer == rev.owner }
            return rev.authorityClaim.map { input.validClaims[rev.owner]?.contains($0) == true } == true
        }
        guard let parent = input.subjects.first(where: {
            $0.digest == rev.previous && $0.subject == rev.subject && revisionValid($0)
        }) else { return false }
        guard parent.revision + 1 == rev.revision, parent.origin == rev.origin, parent.importer == rev.importer,
              parent.writer == rev.writer, parent.legacyWorkspace == rev.legacyWorkspace,
              parent.legacyProducer == rev.legacyProducer, parent.timeZone == rev.timeZone else { return false }
        guard parent.name != rev.name else { return false }
        guard rev.origin == "legacy" else { return true }
        guard rev.owner == rev.importer else { return false }
        var root = parent
        while let digest = root.previous, let prior = input.subjects.first(where: { $0.digest == digest && revisionValid($0) }) {
            root = prior
        }
        guard let head = rev.streamHead else { return true }
        return !input.consents.contains { $0.root == root.digest && $0.subject == rev.subject &&
            $0.owner == rev.owner && $0.grant == rev.grant && $0.action == "withdraw" &&
            ($0.streamHead.map { $0 > 0 && $0 < head } ?? false) }
    }

    var consentGenerations: [String: String] = [:]

    func consent(_ root: In.SubjectRevision) -> (grant: String, open: Bool, pending: Bool) {
        let evidence = input.consents.filter {
            $0.root == root.digest && $0.subject == root.subject &&
                roster[$0.owner]?.kind == .full && !input.unavailableSummaryOwners.contains($0.owner)
        }
        var grant = root.digest
        var seen = Set<String>()
        while seen.insert(grant).inserted {
            let withdrawals = evidence.filter { $0.grant == grant && $0.action == "withdraw" }
            let recoveries = evidence.filter { $0.grant == grant && $0.action == "restore" && $0.owner == root.importer }
            let unique = Set(recoveries.map(\.digest))
            if unique.count > 1 { return (grant, false, true) }
            if let next = recoveries.first {
                guard withdrawals.contains(where: { $0.digest == next.withdrawal }) else { return (grant, false, true) }
                grant = next.digest
            } else if !withdrawals.isEmpty {
                return (grant, false, false)
            } else {
                let pending = input.closedGrants.contains(grant)
                return (grant, !pending, pending)
            }
        }
        return (grant, false, true)
    }

    var missingSubjectPins = Set<String>()

    func chooseSubjects() {
        let valid = input.subjects.filter(revisionValid)
        func byDigest(_ digest: String?) -> In.SubjectRevision? { valid.first { $0.digest == digest } }
        func rootOf(_ rev: In.SubjectRevision) -> In.SubjectRevision? {
            rev.revision == 1 ? rev : byDigest(rev.previous).flatMap(rootOf)
        }
        let orphaned = Set(input.subjects.filter { rev in
            rev.previous != nil && roster[rev.owner]?.kind == .full &&
                !input.unavailableSummaryOwners.contains(rev.owner) &&
                !valid.contains { $0.subject == rev.subject && $0.digest == rev.previous }
        }.map(\.subject))
        let statedSubjects = input.reference.states.filter { $0.revision != nil }
        let subjects = Set(valid.map(\.subject)).union(orphaned).union(statedSubjects.map(\.subject)).sorted(by: before)
        for subject in subjects {
            let mine = valid.filter { $0.subject == subject }
            var root: In.SubjectRevision?
            var pinned: In.SubjectRevision?
            if let stated = input.reference.states.first(where: { $0.subject == subject })?.revision {
                if let rev = byDigest(stated.digest), let found = rootOf(rev), found.subject == subject {
                    root = found
                    pinned = rev
                } else {
                    missingSubjectPins.insert(subject)
                    if subject.hasPrefix("s-") { legacies[subject] = Legacy(id: subject, revision: nil, paused: true) }
                    continue
                }
            }
            if root == nil {
                for candidate in mine where candidate.revision == 1 {
                    if let current = root {
                        if before(candidate.owner, current.owner)
                            || (candidate.owner == current.owner && before(candidate.digest, current.digest)) {
                            root = candidate
                        }
                    } else {
                        root = candidate
                    }
                }
            }
            guard let root else {
                if orphaned.contains(subject), subject.hasPrefix("s-") {
                    legacies[subject] = Legacy(id: subject, revision: nil, paused: true)
                }
                continue
            }
            var at = pinned ?? root
            while let next = mine.filter({ $0.previous == at.digest }).min(by: {
                ($0.owner, $0.digest) < ($1.owner, $1.digest)
            }) {
                at = next
            }
            if at.origin == "writer" {
                writerRevision[subject] = at
            } else {
                let evidence = consent(root)
                at.sharing = evidence.open
                consentGenerations[subject] = evidence.grant
                legacies[subject] = Legacy(id: subject, revision: at, paused: evidence.pending)
            }
        }
        for feed in input.legacyFeeds where feed.coverage != nil && legacies[feed.subject] == nil && usable(feed.importer) {
            guard feed.coverage?.subject == feed.subject, feed.coverage?.via == feed.via else { continue }
            legacies[feed.subject] = Legacy(id: feed.subject, revision: nil)
        }
    }

    // MARK: History (§ 8.7), one ordered rule table

    /// What the coverage evidence says about one subject.
    struct Evidence {
        var importer: String?
        var present = false
        var row: In.TrustedLegacySet?
        var verified = false
        var coverage: In.Coverage? { row?.coverage }
    }

    typealias HistoryRule = (Legacy, Evidence) -> (history: String, reason: String?)?

    lazy var historyRules: [HistoryRule] = [
        { s, _ in s.paused ? ("withdrawn", "sharing_paused") : nil },
        { s, _ in s.revision == nil ? ("unknown", "revision_missing") : nil },
        { s, _ in s.revision?.sharing == false ? ("withdrawn", nil) : nil },
        { [unowned self] subject, e in
            guard let owner = e.importer, !self.usable(owner), self.roster[owner]?.revoked == true,
                  let last = e.coverage, last.factCount > 0, last.state != "withdrawn",
                  !last.hasRejectedPart, last.via == subject.revision?.legacyProducer else { return nil }
            return ("gap", "importer_revoked")
        },
        { [unowned self] _, e in
            e.importer.map { !self.usable($0) } == true ? ("unknown", "importer_unavailable") : nil
        },
        { _, e in e.present ? nil : ("unknown", e.row == nil ? "not_started" : "coverage_missing") },
        { _, e in e.row == nil ? ("unknown", "coverage_missing") : nil },
        { _, e in e.coverage?.state == "withdrawn" ? ("withdrawn", "sharing_paused") : nil },
        { _, e in
            e.verified && e.coverage?.state == "backfilling" && e.coverage?.firstT == nil
                && e.coverage?.forwardedThrough == nil ? ("unknown", "not_started") : nil
        },
        { _, e in e.verified ? nil : ("check_failed", nil) },
        { _, e in e.coverage?.state == "complete" ? ("complete", nil) : nil },
        { _, e in
            guard e.coverage?.state == "gap", let gaps = e.coverage?.gaps else { return nil }
            if gaps.contains(where: { $0.reason == "v1_stuck" }) { return ("gap", "v1_stuck") }
            return ("gap", gaps.contains(where: { $0.reason == "out_of_bounds" }) ? "out_of_bounds" : nil)
        },
        { [unowned self] _, e in
            e.importer.flatMap { self.roster[$0]?.revoked } == true ? ("gap", "importer_revoked") : nil
        },
        { _, e in
            let paused = e.coverage?.gaps.contains { $0.reason == "storage_limit" && $0.to == nil } == true
            return ("importing", paused ? "storage_limit" : nil)
        }
    ]

    func historyStates() {
        for id in legacies.keys.sorted(by: before) {
            var s = legacies[id]!
            var evidence = Evidence(importer: s.revision?.importer)
            if let importer = evidence.importer {
                let key = importer + "|" + id
                evidence.present = feedPresent.contains(key)
                evidence.row = trustedRows[key]
                evidence.verified = feedMatched.contains(key)
            }
            guard let verdict = historyRules.lazy.compactMap({ $0(s, evidence) }).first else { continue }
            s.history = verdict.history
            s.reason = verdict.reason
            // The coverage's effects follow from the verdict alone.
            if verdict.history == "withdrawn" && evidence.coverage?.state == "withdrawn" && s.revision?.sharing == true {
                s.paused = true
            }
            if ["check_failed", "complete", "gap", "importing"].contains(verdict.history), let row = evidence.row {
                let cov = row.coverage
                s.facts = row.facts
                s.forwarded = cov.forwardedThrough
                s.earlier = cov.gaps.contains { $0.reason == "before_first_sequence" }
                s.unknown = cov.gaps.compactMap { gap in gap.from.map { ($0, gap.to) } }
                let tail = cov.forwardedThrough ?? cov.firstT
                let open = verdict.history == "check_failed" || verdict.history == "importing"
                    || verdict.reason == "importer_revoked"
                if verdict.history == "check_failed" || (open && cov.state == "catching_up") {
                    s.unknown += cov.pending.map { ($0.from, $0.to) }
                }
                if open, let tail { s.unknown.append((tail, nil)) }
            }
            legacies[id] = s
        }
    }

    // MARK: Handoffs (§ 9.2, § 9.3), writer by writer

    struct Via {
        var contract: (writer: String, start: Int64, hour: Int64)?
        var evidence: UsageSummaryState.BindingEvidence?
        var needsConfirmation = false
        var legacyBound: Int64?
        var applied: [String] = []
        var conflict = false
        var conflictFrom: Int64?
        var involved: Set<String> = []
        var rejected: Set<String> = []
        /// L3: the hour a rejected writer counts from — its reject record's,
        /// or for a writer a resolution set aside, its earliest record's.
        var rejectHour: [String: Int64] = [:]
    }

    var viaStates: [String: Via] = [:]
    var readable: Set<String> = []

    var handoffMemo: [String: Bool] = [:]

    func handoffValid(_ r: In.HandoffRecord) -> Bool {
        let key = r.owner + "|" + r.digest
        if let known = handoffMemo[key] { return known }
        var ok = !input.unavailableSummaryOwners.contains(r.owner) && input.validClaims[r.owner]?.contains(r.authorityClaim) == true
        if ok && r.decision > 1 {
            var named: [In.HandoffRecord] = []
            for digest in r.resolves {
                if let found = input.handoffs.first(where: { $0.digest == digest && $0.decision < r.decision && handoffValid($0) }) {
                    named.append(found)
                }
            }
            let conflicting = Dictionary(grouping: named, by: \.writer).values.contains {
                Set($0.map { "\($0.binding)|\($0.hour)" }).count > 1
            } || Set(named.filter { $0.binding == "bind" }.map(\.writer)).count > 1
            let keeps = named.contains {
                $0.writer == r.writer && $0.binding == r.binding && $0.hour == r.hour && $0.start == r.start
                    && (r.markerHead == 0 || $0.markerHead == r.markerHead)
                    && (r.markerHash.isEmpty || $0.markerHash == r.markerHash)
            }
            let cited = Set(r.resolves)
            let byDigest = Dictionary(input.handoffs.map { ($0.digest, $0.resolves) }, uniquingKeysWith: { lhs, _ in lhs })
            func hasCitedAncestor(_ roots: [String]) -> Bool {
                var remaining = roots
                var visited = Set<String>()
                while let digest = remaining.popLast() {
                    if cited.contains(digest) { return true }
                    if visited.insert(digest).inserted { remaining += byDigest[digest] ?? [] }
                }
                return false
            }
            let reused = named.contains { hasCitedAncestor($0.resolves) }
            let top = named.reduce(Int64(0)) { max($0, $1.decision) }
            ok = named.count == r.resolves.count && Set(r.resolves).count == r.resolves.count && r.sequence == 1
                && named.allSatisfy { $0.via == r.via && $0.sequence == 1 } && conflicting && keeps
                && r.decision == top + 1 && !reused
        }
        handoffMemo[key] = ok
        return ok
    }

    /// One writer's standing on one `via`, read from every record naming it.
    struct Standing {
        /// Records no valid resolution names.
        var live: [In.HandoffRecord]
        /// True when the writer has records and a resolution set every one
        /// of them aside: § 9.2's effective reject for the other writers.
        var setAside: Bool { live.isEmpty }
        /// The distinct (binding, hour) positions its live records take.
        var positions: Set<String> { Set(live.map { "\($0.binding)|\($0.hour)" }) }
        var agreed: In.HandoffRecord? { positions.count == 1 ? live.first : nil }
        var binds: Bool { agreed?.binding == "bind" }
        var rejects: Bool { agreed?.binding == "reject" }
    }

    /// Standings over a set of records: coherent when every writer takes
    /// one position and at most one of them binds.
    static func standings(_ records: [In.HandoffRecord], setAside: Set<String>) -> [String: Standing] {
        var out: [String: Standing] = [:]
        for record in records {
            var standing = out[record.writer] ?? Standing(live: [])
            if !setAside.contains(record.digest) { standing.live.append(record) }
            out[record.writer] = standing
        }
        return out
    }

    static func coherent(_ standings: [String: Standing]) -> Bool {
        standings.values.allSatisfy { $0.positions.count <= 1 } && standings.values.filter(\.binds).count <= 1
    }

    static func contract(_ standings: [String: Standing]) -> (writer: String, start: Int64, hour: Int64)? {
        guard let (writer, standing) = standings.first(where: { $0.value.binds }) else { return nil }
        // The lowest-digest live record states the start.
        let first = standing.live.filter { $0.binding == "bind" }.min { before($0.digest, $1.digest) }!
        return (writer, first.start, first.hour)
    }

    func incorporates(_ record: In.HandoffRecord, _ ancestor: String) -> Bool {
        var remaining = record.resolves
        var visited = Set<String>()
        while let digest = remaining.popLast() {
            if digest == ancestor { return true }
            if visited.insert(digest).inserted, let parent = input.handoffs.first(where: { $0.digest == digest }) {
                remaining += parent.resolves
            }
        }
        return false
    }

    func decide() {
        let records = input.handoffs.filter { $0.sequence == 1 && handoffValid($0) }
        readable = Set(input.handoffs.filter(handoffValid).map(\.digest))
        let appliedBefore = Set(input.reference.states.flatMap(\.handoffs))
        let setAside = Set(records.filter { $0.decision > 1 }.flatMap(\.resolves))
        for via in Set(records.map(\.via)) {
            let mine = records.filter { $0.via == via }
            let all = Self.standings(mine, setAside: setAside)
            var state = Via()
            let cleared = Set(all.filter { $0.value.setAside }.keys)
            for writer in cleared {
                state.rejectHour[writer] = mine.filter { $0.writer == writer }.map(\.hour).min()
            }
            func noteRejects(_ standings: [String: Standing]) {
                for (writer, standing) in standings where standing.rejects { state.rejectHour[writer] = standing.agreed?.hour }
            }
            if Self.coherent(all) {
                state.contract = Self.contract(all)
                state.legacyBound = state.contract?.hour
                noteRejects(all)
                state.rejected = cleared.union(all.filter { $0.value.rejects }.keys)
                state.applied = all.values.flatMap { $0.live.map(\.digest) }.sorted(by: before)
            } else {
                let live = all.values.flatMap(\.live)
                state.conflict = true
                state.conflictFrom = live.map(\.hour).min()
                state.involved = Set(all.filter { !$0.value.live.isEmpty }.keys)
                // § 9.3: what the reference applied, among the live records.
                let survivors = live.filter { appliedBefore.contains($0.digest) }
                let standing = Self.standings(survivors, setAside: [])
                if !survivors.isEmpty && Self.coherent(standing) {
                    state.contract = Self.contract(standing)
                    state.legacyBound = state.contract?.hour
                    noteRejects(all)
                    noteRejects(standing)
                    state.rejected = cleared.union(all.filter { $0.value.rejects }.keys)
                        .union(standing.filter { $0.value.rejects }.keys)
                    state.applied = survivors.map(\.digest).sorted(by: before)
                } else {
                    noteRejects(all)
                    state.rejected = cleared.union(all.filter { $0.value.rejects }.keys)
                    state.legacyBound = live.filter { $0.binding == "bind" }.map(\.hour).min()
                }
            }
            if !state.conflict { state.involved = Set(all.filter { !$0.value.live.isEmpty }.keys) }
            viaStates[via] = state
        }
        let pinned = input.reference.states.flatMap(\.bindings)
        for evidence in pinned {
            var state = viaStates[evidence.via] ?? Via()
            let tips = records.filter { $0.via == evidence.via && !setAside.contains($0.digest) }
            let change = tips.first { incorporates($0, evidence.decisionDigest) }
            if evidence.binding == "reject" {
                if change == nil {
                    state.rejected.insert(evidence.writer)
                    state.rejectHour[evidence.writer] = evidence.hour
                }
            } else if let change, !state.conflict {
                state.evidence = .init(change)
            } else {
                let proved = records.contains { UsageSummaryState.BindingEvidence($0) == evidence } ||
                    input.bindingReceipts.contains {
                        $0.evidence == evidence && !input.unavailableSummaryOwners.contains($0.owner) &&
                            input.validClaims[$0.owner]?.contains($0.attestedClaim) == true
                    }
                state.conflict = state.conflict || tips.contains {
                    $0.digest != evidence.decisionDigest &&
                        ($0.writer == evidence.writer ? $0.binding != evidence.binding || $0.hour != evidence.hour : $0.binding == "bind")
                }
                state.needsConfirmation = !proved
                state.contract = (evidence.writer, evidence.start, evidence.hour)
                state.legacyBound = evidence.hour
                state.evidence = evidence
                let peerRejects = tips.filter { state.applied.contains($0.digest) && $0.binding == "reject" && $0.writer != evidence.writer }
                state.applied = (peerRejects.map(\.digest) + [evidence.decisionDigest]).sorted(by: before)
            }
            viaStates[evidence.via] = state
        }

    }

    struct Writer {
        var link = "none"
        var held = false
        var from: Int64?
        var subject: String
        var zone: String
        var handoffs: [String] = []
        var via: String?
        var heldFrom: Int64?
    }

    var writerPlans: [String: Writer] = [:]
    var departedWriters: [String: Set<String>] = [:]
    var pausedProducers: [String: String] = [:]

    static func zoneOK(_ zone: String?) -> String? {
        guard let zone, !zone.isEmpty, zone.utf8.count <= 64, TimeZone(identifier: zone) != nil else { return nil }
        return zone
    }

    func legacyOf(_ via: String, shared: Bool) -> Legacy? {
        legacies.values.filter { $0.revision?.legacyProducer == via && (!shared || $0.on) }
            .min { before($0.id, $1.id) }
    }

    /// The `via` of the shared legacy subject whose reference state names
    /// `writer` with a decision that is gone: `confirm_again` already, or an
    /// applied record no longer readable (§ 9.2, lost decisions). Lost in
    /// several, the smallest `via` (L5).
    func lostVia(_ writer: String) -> String? {
        var found: String?
        for state in input.reference.states where state.subject.hasPrefix("s-") && state.writers.contains(writer) {
            guard state.link == "confirm_again" || state.handoffs.contains(where: { !readable.contains($0) }),
                  let legacy = legacies[state.subject], legacy.on, let via = legacy.revision?.legacyProducer else { continue }
            if found.map({ before(via, $0) }) ?? true { found = via }
        }
        return found
    }

    func classify() {
        decide()
        for prior in input.reference.states where !prior.bindings.contains(where: { $0.binding == "bind" }) &&
            (prior.link == "bound" || prior.link == "confirm_again") && !prior.handoffs.isEmpty &&
            prior.handoffs.contains(where: { !readable.contains($0) }) {
            guard let via = prior.legacyVia ?? legacies[prior.subject]?.revision?.legacyProducer,
                  var choices = viaStates[via] else { continue }
            let readableOriginal: Bool
            if let contract = choices.contract {
                readableOriginal = input.handoffs.contains {
                    $0.writer == contract.writer && $0.hour == contract.hour && $0.binding == "bind" &&
                        choices.applied.contains($0.digest) && prior.handoffs.contains($0.digest)
                }
            } else {
                readableOriginal = false
            }
            if !readableOriginal {
                choices.contract = nil
                choices.legacyBound = nil
                choices.applied.removeAll { digest in
                    input.handoffs.contains { $0.digest == digest && $0.binding == "bind" }
                }
                viaStates[via] = choices
            }
        }
        let vias = viaStates.keys.sorted(by: before)
        let suspended = input.reference.states.filter { missingSubjectPins.contains($0.subject) }
            .sorted { before($0.subject, $1.subject) }
        for previous in suspended where previous.subject.hasPrefix("s-") {
            if let via = previous.legacyVia {
                pausedProducers[previous.subject] = via
                continue
            }
            var producers = Set<String>()
            for rev in input.subjects where rev.subject == previous.subject &&
                !input.unavailableSummaryOwners.contains(rev.owner) {
                if let via = rev.legacyProducer { producers.insert(via) }
            }
            for record in input.handoffs where record.subject == previous.subject &&
                previous.handoffs.contains(record.digest) && !input.unavailableSummaryOwners.contains(record.owner) {
                producers.insert(record.via)
            }
            for feed in input.legacyFeeds where feed.subject == previous.subject && usable(feed.importer) {
                if let coverage = feed.coverage, coverage.subject == previous.subject, coverage.via == feed.via {
                    producers.insert(coverage.via)
                }
            }
            for copy in input.trusted where copy.subject == previous.subject && copy.coverage.subject == previous.subject {
                producers.insert(copy.coverage.via)
            }
            if producers.count == 1 { pausedProducers[previous.subject] = producers.first }
        }
        for device in input.devices where device.kind == .writer && usable(device.id) && writerPlans[device.id] == nil {
            let id = device.id
            let prior = suspended.first { $0.subject == id }
            let ownZone = writerRevision[id]?.timeZone ?? Self.zoneOK(prior?.timeZone) ?? Self.zoneOK(device.timeZone) ?? "UTC"
            var plan = Writer(subject: id, zone: ownZone)
            let bound = vias.first { viaStates[$0]?.contract?.writer == id }
            // A conflict holds its participants only where someone shares the
            // producer: a writer naming a producer nobody shares is never held
            // (§ 9.2, first row of the table).
            let contested = vias.first { via in
                guard let state = viaStates[via], legacyOf(via, shared: true) != nil else { return false }
                return state.conflict && state.involved.contains(id)
            }
            let marker = device.marker.flatMap { In.isUUID($0.via) ? $0 : nil }
            var lostPin = false
            if device.deviceHeadVerified && bound == nil && contested == nil {
                for previous in suspended where previous.writers.contains(id) {
                    let lost = previous.link == "confirm_again" ||
                        (previous.link == "bound" && previous.handoffs.contains { !readable.contains($0) })
                    guard lost else { continue }
                    if let marker, let producer = pausedProducers[previous.subject], marker.via != producer {
                        departedWriters[previous.subject, default: []].insert(id)
                    } else {
                        lostPin = true
                    }
                }
            }
            if !device.deviceHeadVerified {
                plan.held = true
                if let via = bound, let contract = viaStates[via]?.contract {
                    // Bound already: the subject's days from `start` wait.
                    plan.via = via
                    plan.heldFrom = contract.start
                }
            } else if let via = bound, let state = viaStates[via], let contract = state.contract {
                plan.link = state.needsConfirmation ? "confirm_again" : "bound"
                plan.from = contract.start
                plan.via = via
                plan.handoffs = state.applied
                if let shared = legacyOf(via, shared: true), let zone = shared.revision?.timeZone {
                    plan.subject = shared.id
                    plan.zone = zone
                } else if let zone = legacyOf(via, shared: false)?.revision?.timeZone {
                    plan.zone = zone
                } else if let prior = suspended.first(where: { previous in
                    previous.writers.contains(id) && input.handoffs.contains {
                        readable.contains($0.digest) && $0.subject == previous.subject && $0.via == via
                    }
                }), let zone = Self.zoneOK(prior.timeZone) {
                    plan.zone = zone
                }
            } else if let via = contested, let state = viaStates[via] {
                // A participant of a conflict is classified by it, marker or
                // not: rejected by the kept set (L3), otherwise held.
                plan.via = via
                if state.rejected.contains(id) {
                    plan.link = "rejected"
                    plan.from = state.rejectHour[id]
                    plan.handoffs = state.applied
                } else {
                    plan.link = "conflict"
                    plan.held = true
                    plan.heldFrom = state.conflictFrom
                }
            } else if lostPin {
                if let via = vias.first(where: { viaStates[$0]?.rejected.contains(id) == true }), let decision = viaStates[via] {
                    plan.link = "rejected"
                    plan.via = via
                    plan.from = decision.rejectHour[id]
                    plan.handoffs = decision.applied
                } else {
                    plan.link = "confirm_again"
                    plan.held = true
                    plan.heldFrom = marker?.hour ?? (input.writerEvents[id] ?? [])
                        .filter { $0.via == nil && $0.tool.supportsTokenCost }.map(\.t).min()
                }
            } else if let via = lostVia(id), marker == nil || marker?.via == via {
                // L1: held only while the marker names the lost `via` or there
                // is none.
                plan.via = via
                if let state = viaStates[via], state.rejected.contains(id) {
                    // L2: a readable reject on the lost decision's own `via`
                    // decides, whatever another `via` holds for the writer.
                    plan.link = "rejected"
                    plan.from = state.rejectHour[id]
                    plan.handoffs = state.applied
                } else {
                    plan.link = "confirm_again"
                    plan.held = true
                    // Without a marker H is unknown: the earliest hour it could
                    // have counted is its first event the calculation counts —
                    // one of its own, on a tool with a token cost.
                    let countable = (input.writerEvents[id] ?? []).filter { $0.via == nil && $0.tool.supportsTokenCost }
                    plan.heldFrom = marker?.via == via ? marker?.hour : countable.map(\.t).min()
                }
            } else if marker == nil, let via = vias.first(where: { viaStates[$0]?.rejected.contains(id) == true }),
                      let state = viaStates[via] {
                // L3: rejected without a marker still counts from the reject,
                // on whichever `via` holds it, shared or not.
                plan.link = "rejected"
                plan.via = via
                plan.from = state.rejectHour[id]
                plan.handoffs = state.applied
            } else if let marker {
                plan.via = marker.via
                let state = viaStates[marker.via] ?? Via()
                if state.rejected.contains(id) {
                    plan.link = "rejected"
                    plan.from = state.rejectHour[id]
                    plan.handoffs = state.applied
                } else if legacyOf(marker.via, shared: true) == nil {
                    plan.link = "own"
                    plan.from = marker.hour
                } else {
                    plan.held = true
                    plan.heldFrom = marker.hour
                    if state.conflict {
                        plan.link = "conflict"
                        plan.heldFrom = state.conflictFrom ?? marker.hour
                    } else if let other = state.contract?.writer {
                        plan.link = roster[other]?.revoked == true ? "needs_recovery" : "conflict"
                    } else {
                        plan.link = "waiting"
                    }
                }
            }
            writerPlans[id] = plan
        }
        for (_, plan) in writerPlans where plan.held {
            guard let via = plan.via, let from = plan.heldFrom, let shared = legacyOf(via, shared: true) else { continue }
            legacies[shared.id]?.unknown.append((from, nil))
        }
        for (via, state) in viaStates where state.conflict {
            guard let from = state.conflictFrom, let shared = legacyOf(via, shared: true) else { continue }
            legacies[shared.id]?.unknown.append((from, nil))
        }
    }

    // MARK: Pricing

    static func tokensOf(_ f: In.LegacyFact) -> Int64 {
        if let whole = f.total { return whole }
        if f.tool == "antigravity" {
            return total([f.input, f.output > 0 ? f.output : plus(f.reasoning, f.toolTokens), f.cacheRead, f.cacheWrite])
        }
        return total([f.input, f.output, f.cacheRead, f.cacheWrite, f.reasoning, f.toolTokens])
    }

    static func price(_ f: In.LegacyFact) -> Int64? {
        guard f.total == nil, let model = f.m else { return nil }
        var usd: Double?
        if f.tool == "codex" {
            usd = CostUsagePricing.codexCostUSD(model: model, inputTokens: Int(plus(f.input, f.cacheRead)),
                                                cachedInputTokens: Int(f.cacheRead), outputTokens: Int(f.output),
                                                serviceTier: f.tier)
        } else if f.tool == "claude" {
            usd = CostUsagePricing.claudeCostUSD(model: model, inputTokens: Int(f.input),
                                                 cacheReadInputTokens: Int(f.cacheRead),
                                                 cacheCreationInputTokens: Int(f.cacheWrite),
                                                 outputTokens: Int(f.output),
                                                 isFast: f.tier == "fast" || f.tier == "priority")
        } else if f.tool == "antigravity" {
            usd = CostUsagePricing.antigravityCostUSD(model: model, inputTokens: Int(f.input),
                                                      cacheReadInputTokens: Int(f.cacheRead),
                                                      cacheCreationInputTokens: Int(f.cacheWrite),
                                                      outputTokens: Int(f.output > 0 ? f.output : plus(f.reasoning, f.toolTokens)))
        } else if f.tool == "grok" {
            usd = CostUsagePricing.grokCostUSD(model: model, inputTokens: Int(plus(f.input, f.cacheRead)),
                                               cachedInputTokens: Int(f.cacheRead), outputTokens: Int(f.output))
        }
        return usd.flatMap(SyncCostAuthority.micros)
    }

    static func price(_ e: In.Event) -> Int64? {
        if let cost = e.reportedCost { return cost }
        // Saturating sums, so a value input past the wire bounds prices as
        // unknown instead of trapping.
        func add(_ values: Int...) -> Int { values.reduce(0) { let (v, o) = $0.addingReportingOverflow($1); return o ? .max : v } }
        let fresh = Int(e.freshInput), out = Int(e.output), read = Int(e.cacheRead), write = Int(e.cacheCreation)
        let fast = e.tier == "fast" || e.tier == "priority"
        var usd: Double?
        switch e.tool {
        case .codex:
            usd = CostUsagePricing.codexCostUSD(model: e.model, inputTokens: add(fresh, read), cachedInputTokens: read,
                                                outputTokens: out, serviceTier: e.tier)
        case .claude:
            usd = CostUsagePricing.claudeCostUSD(model: e.model, inputTokens: fresh, cacheReadInputTokens: read,
                                                 cacheCreationInputTokens: write, outputTokens: out, isFast: fast,
                                                 cacheCreation1hInputTokens: Int(clamping: e.cache1h))
        case .gemini:
            usd = CostUsagePricing.geminiCostUSD(model: e.model, inputTokens: add(fresh, read), cacheReadInputTokens: read,
                                                 outputTokens: out)
        case .grok:
            usd = CostUsagePricing.grokCostUSD(model: e.model, inputTokens: add(fresh, read, write),
                                               cachedInputTokens: read, outputTokens: out,
                                               aggregate: e.tier == "turn-aggregate")
        case .antigravity:
            usd = CostUsagePricing.antigravityCostUSD(model: e.model, inputTokens: fresh, cacheReadInputTokens: read,
                                                      cacheCreationInputTokens: write, outputTokens: out)
        case .muse:
            usd = CostUsagePricing.museCostUSD(model: e.model, inputTokens: add(fresh, read), cachedInputTokens: read,
                                               outputTokens: out)
        case .mistralVibe:
            usd = CostUsagePricing.mistralCostUSD(model: e.model, inputTokens: add(fresh, read), cachedInputTokens: read,
                                                  outputTokens: out)
        case .devin:
            usd = CostUsagePricing.devinCostUSD(model: e.model, inputTokens: fresh, cacheTokens: add(read, write),
                                                cacheCreationTokens: write, outputTokens: out)
        case .noQuotaHarness:
            usd = CostUsagePricing.noQuotaHarnessCostUSD(model: e.model, inputTokens: fresh, cacheReadTokens: read,
                                                         cacheWriteTokens: write, outputTokens: out)
        default:
            usd = nil
        }
        return usd.flatMap { value in Int64(exactly: (value * 1_000_000).rounded()) }
    }


    // MARK: Requests

    struct Req {
        var e: In.Event
        var full: Bool
        var subject: String
        var day: String
        var amount: Int64
        var cost: Int64?
        var bad: Bool { e.status == "failed" }
    }

    /// True when `a` ranks above `b` under V2 § 12.
    static func outranks(_ a: Req, _ b: Req, sameDevice: Bool) -> Bool {
        let ra = a.full ? 0 : 1, rb = b.full ? 0 : 1
        if ra != rb { return ra < rb }
        if a.e.parser != b.e.parser { return a.e.parser > b.e.parser }
        if !sameDevice && a.e.owner != b.e.owner { return before(a.e.owner, b.e.owner) }
        if a.e.wireID != b.e.wireID { return before(b.e.wireID, a.e.wireID) }
        if a.e.position != b.e.position { return a.e.position > b.e.position }
        return before(a.e.recordKey, b.e.recordKey)
    }

    static func same(_ a: Req, _ b: Req) -> Bool {
        a.e.owner == b.e.owner && a.e.recordKey == b.e.recordKey && a.e.position == b.e.position && a.e.wireID == b.e.wireID
    }

    /// § 6 step 5: a full copy is a candidate on an axis only when its own
    /// requests are in that baseline. A `gx-*` dashboard row is not the
    /// device's own requests, so it never puts a copy in the cost baseline.
    func inBaseline(_ r: Req, ledger: Bool) -> Bool {
        guard !r.bad, r.e.nativeID != nil else { return false }
        guard r.full else { return true }
        guard let data = input.full[r.e.owner] else { return false }
        if ledger { return data.tokenCoverage && data.tokenDays.contains { $0.tool == r.e.tool && $0.day == r.day } }
        return data.costCoverage && data.costDays.contains {
            $0.tool == r.e.tool && $0.day == r.day && !$0.account.hasPrefix("gx-")
        }
    }

    /// The best candidate for this request's id on one axis, by checking
    /// every other candidate.
    func top(_ r: Req, among all: [Req], ledger: Bool) -> Req? {
        var best: Req?
        for other in all where other.e.nativeID == r.e.nativeID && inBaseline(other, ledger: ledger) {
            if best == nil || Self.outranks(other, best!, sameDevice: false) { best = other }
        }
        return best
    }

    func counts(_ r: Req, among all: [Req], ledger: Bool) -> Bool {
        guard !r.bad else { return false }
        guard r.e.nativeID != nil else { return true }
        guard let best = top(r, among: all, ledger: ledger) else { return false }
        return Self.same(best, r)
    }

    struct Deduction { var tokens: Int64 = 0; var micros: Int64 = 0; var byModel: [ModelKey: (Int64, Int64)] = [:] }

    func deductions(_ all: [Req], ledger: Bool) -> [String: Deduction] {
        var out: [String: Deduction] = [:]
        for r in all where r.full && inBaseline(r, ledger: ledger) {
            guard let best = top(r, among: all, ledger: ledger), best.e.owner != r.e.owner else { continue }
            // One copy per device: only the device's own first copy is removed.
            let firstOnDevice = !all.contains { other in
                other.full && other.e.owner == r.e.owner && other.e.nativeID == r.e.nativeID
                    && inBaseline(other, ledger: ledger) && !Self.same(other, r)
                    && Self.outranks(other, r, sameDevice: true)
            }
            guard firstOnDevice else { continue }
            let key = r.e.owner + "|" + r.e.tool.rawValue + "|" + r.day
            var d = out[key] ?? Deduction()
            d.tokens = plus(d.tokens, r.amount)
            d.micros = plus(d.micros, r.cost ?? 0)
            let m = d.byModel[modelKey(r.e.model)] ?? (0, 0)
            d.byModel[modelKey(r.e.model)] = (plus(m.0, r.amount), plus(m.1, r.cost ?? 0))
            out[key] = d
        }
        return out
    }

    // MARK: Account rules

    struct Line {
        var device: String
        var tool: ToolType
        var day: String
        var account: String
        var tokens: Int64
        var micros: Int64
        var models: [Row]
        var capped: Bool
    }

    static func shrink(_ models: [Row], _ lost: [ModelKey: (Int64, Int64)], _ tokens: Int64, _ micros: Int64) -> [Row] {
        var leftT = tokens, leftM = micros
        var out: [Row] = []
        for row in models {
            let t = min(leftT, max(0, minus(row.tokens, lost[modelKey(row.name)]?.0 ?? 0)))
            let m = min(leftM, max(0, minus(row.micros, lost[modelKey(row.name)]?.1 ?? 0)))
            leftT = minus(leftT, t)
            leftM = minus(leftM, m)
            out.append(Row(name: row.name, tokens: t, micros: m))
        }
        return out
    }

    func cursorPick(_ lines: [Line]) -> [Line] {
        let unknown = lines.filter { $0.tool == .cursor && $0.account.isEmpty && $0.tokens > 0 }
        var dropped: Set<String> = []
        let owners = Set(unknown.map(\.device))
        for a in owners {
            for b in owners where a != b {
                let mineA = unknown.filter { $0.device == a }
                let mineB = unknown.filter { $0.device == b }
                var pairs = 0
                var ok = true
                var bTokens: Set<Int64> = []
                var minB = Int64.max
                for x in mineA {
                    for y in mineB where y.day == x.day {
                        pairs += 1
                        bTokens.insert(y.tokens)
                        minB = min(minB, y.micros)
                        let gap = minus(x.micros, plus(y.micros, y.micros))
                        if !(x.tokens == plus(y.tokens, y.tokens) && gap >= -2 && gap <= 2) { ok = false }
                    }
                }
                if pairs >= 7 && bTokens.count >= 3 && minB > 0 && pairs == mineA.count && pairs == mineB.count && ok {
                    dropped.insert(a)
                }
            }
        }
        let cursor = lines.filter { $0.tool == .cursor && (!$0.account.isEmpty || !dropped.contains($0.device)) }
        func firstFor(_ day: String, _ account: String) -> Line? {
            var pick: Line?
            for line in cursor where line.day == day && line.account == account {
                guard let current = pick else { pick = line; continue }
                if line.micros > current.micros || (line.micros == current.micros && line.tokens > current.tokens)
                    || (line.micros == current.micros && line.tokens == current.tokens && before(line.device, current.device)) {
                    pick = line
                }
            }
            return pick
        }
        var out = lines.filter { $0.tool != .cursor }
        var seen: Set<String> = []
        for line in cursor {
            let key = line.day + "|" + line.account
            guard !seen.contains(key), let first = firstFor(line.day, line.account) else { continue }
            seen.insert(key)
            var namedM: Int64 = 0, namedT: Int64 = 0, anyNamed = false
            var accounts: Set<String> = []
            for other in cursor where other.day == line.day && !other.account.isEmpty { accounts.insert(other.account) }
            for account in accounts {
                if let f = firstFor(line.day, account) {
                    namedM = plus(namedM, f.micros); namedT = plus(namedT, f.tokens); anyNamed = true
                }
            }
            let bigger: (Line) -> Bool = { $0.micros > namedM || ($0.micros == namedM && $0.tokens > namedT) }
            if first.account.isEmpty {
                if !anyNamed || bigger(first) { out.append(first) }
            } else {
                let unknownFirst = firstFor(line.day, "")
                if !(unknownFirst.map(bigger) ?? false) { out.append(first) }
            }
        }
        return out
    }

    func accounts(_ observed: [Line], pick: Bool, native override: [Line]?, requests: [Req],
                  extra: [String: Int64]) -> [Line] {
        let plain = observed.filter { !$0.account.hasPrefix("gx-") }
        let native = override ?? (pick ? cursorPick(plain) : plain)
        var cloud: [Line] = []
        for line in observed where line.account.hasPrefix("gx-") {
            let rivals = observed.filter { $0.account == line.account && $0.day == line.day && $0.tool == line.tool }
            let beaten = rivals.contains { $0.tokens > line.tokens || ($0.tokens == line.tokens && before($0.device, line.device)) }
            if !beaten && !cloud.contains(where: { $0.account == line.account && $0.day == line.day && $0.tool == line.tool }) {
                cloud.append(line)
            }
        }
        if cloud.isEmpty { return native }
        let tools = Set(cloud.map(\.tool))
        func sumOf(_ device: String, _ day: String, _ tool: ToolType) -> Int64? {
            let lines = native.filter { $0.device == device && $0.day == day && $0.tool == tool }
            return lines.isEmpty ? nil : total(lines.map(\.tokens))
        }
        var counted: [String: Int64] = [:]
        var places: Set<String> = []
        for line in native where tools.contains(line.tool) { places.insert(line.device + "|" + line.day + "|" + line.tool.rawValue) }
        for place in places {
            let p = place.split(separator: "|").map(String.init)
            let tool = ToolType(rawValue: p[2])!
            let all = sumOf(p[0], p[1], tool) ?? 0
            counted[p[1] + "|" + p[2]] = plus(counted[p[1] + "|" + p[2]] ?? 0, all)
            var moves: [(String, Int64)] = []
            if tool == .grok {
                var byDay: [String: Int64] = [:]
                for r in requests where r.full && r.e.owner == p[0] && r.e.tool == .grok && r.day == p[1] && !r.bad {
                    let utc = Civil.utc(r.e.t)
                    if utc != p[1] { byDay[utc] = plus(byDay[utc] ?? 0, r.amount) }
                }
                moves = byDay.map { ($0.key, $0.value) }
            }
            if tool == .cursor, let n = Civil.parse(p[1]) {
                for row in input.full[p[0]]?.tokenDays ?? [] where row.tool == .cursor && row.day == p[1] {
                    if row.previousUTC > 0 { moves.append((Civil.text(n - 1), row.previousUTC)) }
                    if row.nextUTC > 0 { moves.append((Civil.text(n + 1), row.nextUTC)) }
                }
                var merged: [String: Int64] = [:]
                for (day, amount) in moves { merged[day] = plus(merged[day] ?? 0, amount) }
                moves = merged.map { ($0.key, $0.value) }
            }
            moves.sort { before($0.0, $1.0) }
            var prior: Int64 = 0
            for (utc, amount) in moves {
                let moved = min(max(0, minus(all, prior)), amount)
                prior = plus(prior, amount)
                counted[p[1] + "|" + p[2]] = minus(counted[p[1] + "|" + p[2]] ?? 0, moved)
                counted[utc + "|" + p[2]] = plus(counted[utc + "|" + p[2]] ?? 0, moved)
            }
        }
        for (key, value) in extra { counted[key] = plus(counted[key] ?? 0, value) }
        var out = native
        func weight(_ l: Line) -> Int { l.account.hasSuffix("-Grok-Build") ? 0 : (l.account.hasSuffix("-Cursor") ? 1 : 2) }
        for line in cloud.sorted(by: { a, b in
            if a.day != b.day { return before(a.day, b.day) }
            if a.tool != b.tool { return before(a.tool.rawValue, b.tool.rawValue) }
            if weight(a) != weight(b) { return weight(a) < weight(b) }
            return before(a.account, b.account)
        }) {
            let earlier = total(cloud.filter { other in
                guard other.day == line.day && other.tool == line.tool && other.account != line.account else { return false }
                return weight(other) < weight(line) || (weight(other) == weight(line) && before(other.account, line.account))
            }.map(\.tokens))
            let left = max(0, minus(line.tokens, max(0, minus(counted[line.day + "|" + line.tool.rawValue] ?? 0, earlier))))
            if left > 0 {
                var extraLine = line
                extraLine.tokens = left
                extraLine.micros = 0
                extraLine.models = Self.shrink(line.models, [:], left, 0)
                out.append(extraLine)
            }
        }
        return out
    }

    // MARK: Records

    struct Sum {
        var micros: Int64 = 0, tokens: Int64 = 0, ledger: Int64 = 0, noLedger = false, unpriced: Int64 = 0
        var models: [ModelKey: (Int64, Int64)] = [:]
        var capped = false, partial = false
        var sources: Set<String> = []
        var fullDigests: [String: String] = [:]
        var lids: [String: [String: String]] = [:]
        var writers: Set<String> = []
        var handoffs: Set<String> = []

        mutating func model(_ name: String, _ tokens: Int64, _ micros: Int64) {
            let old = models[modelKey(name)] ?? (0, 0)
            models[modelKey(name)] = (plus(old.0, tokens), plus(old.1, micros))
        }
    }

    var sums: [String: Sum] = [:]

    func recordKey(_ subject: String?, _ tool: ToolType, _ day: String) -> String {
        UsageSummaryDay.identifier(subject: subject, tool: tool, day: day)
    }

    func rowsDigest(_ device: String, _ tool: ToolType, _ day: String) -> String {
        guard let data = input.full[device] else { return "" }
        var items: [Data] = []
        for row in data.costDays where row.tool == tool && row.day == day {
            let models = SyncJSON.array(row.models.map { .array([.string($0.name), .int($0.tokens), .int($0.micros)]) })
            if let bytes = try? SyncJSON.array([.string("cost"), .string(row.account), .int(row.tokens),
                                                .int(row.micros), models]).encoded() { items.append(bytes) }
        }
        for row in data.tokenDays where row.tool == tool && row.day == day {
            if let bytes = try? SyncJSON.array([.string("tokens"), .int(row.tokens), .int(row.previousUTC),
                                                .int(row.nextUTC)]).encoded() { items.append(bytes) }
        }
        items.sort { $0.lexicographicallyPrecedes($1) }
        let list = SyncJSON.array(items.compactMap { try? SyncJSON.parse($0) })
        return (try? SyncCrypto.hash("vibebar/v2/summary-fingerprint", .object(["rows": list]))).map(SyncCrypto.b64) ?? ""
    }

    var countedFacts: [(subject: String, fact: In.LegacyFact, tool: ToolType, day: String)] = []
    /// Legacy subject → "tool|day" on which it has usage of its own in this
    /// result: counted facts and its bound writer's counted events.
    var ownUsage: [String: Set<String>] = [:]

    func factTool(_ name: String) -> ToolType? {
        ["codex": ToolType.codex, "claude": .claude, "antigravity": .antigravity, "grok": .grok][name]
    }

    func collectFacts() {
        for (id, s) in legacies where s.on {
            guard let zone = s.revision?.timeZone else { continue }
            let bound = s.revision?.legacyProducer.flatMap { viaStates[$0]?.legacyBound }
            for f in s.facts {
                if let bound, f.t >= bound { continue }
                if f.tool == "grok" && f.total != nil { continue }
                if f.t > input.now { continue }
                guard let tool = factTool(f.tool) else { continue }
                countedFacts.append((id, f, tool, Civil.local(f.t, zone)))
            }
        }
    }

    func addFact(_ key: String, _ entry: (subject: String, fact: In.LegacyFact, tool: ToolType, day: String)) {
        var s = sums[key] ?? Sum()
        let n = Self.tokensOf(entry.fact)
        let cost = Self.price(entry.fact)
        s.tokens = plus(s.tokens, n)
        s.ledger = plus(s.ledger, n)
        s.micros = plus(s.micros, cost ?? 0)
        if cost == nil { s.unpriced = plus(s.unpriced, n) }
        if let m = entry.fact.m { s.model(m, n, cost ?? 0) }
        s.sources.insert("legacy_hour")
        s.lids[entry.subject, default: [:]][entry.fact.lid] = entry.fact.hash
        if let via = legacies[entry.subject]?.revision?.legacyProducer {
            s.handoffs.formUnion(viaStates[via]?.applied ?? [])
        }
        sums[key] = s
    }

    func addWriter(_ key: String, _ r: Req, cost: Bool, ledger: Bool) {
        var s = sums[key] ?? Sum()
        if cost {
            s.tokens = plus(s.tokens, r.amount)
            s.micros = plus(s.micros, r.cost ?? 0)
            if r.cost == nil { s.unpriced = plus(s.unpriced, r.amount) }
            s.model(r.e.model, r.amount, r.cost ?? 0)
        }
        if ledger { s.ledger = plus(s.ledger, r.amount) }
        s.sources.insert("writer_hour")
        s.writers.insert(r.e.owner + "@" + r.subject)
        s.handoffs.formUnion(writerPlans[r.e.owner]?.handoffs ?? [])
        sums[key] = s
    }

    func addLine(_ key: String, _ line: Line, ledger: Bool) {
        var s = sums[key] ?? Sum()
        if ledger {
            s.ledger = plus(s.ledger, line.tokens)
        } else {
            s.tokens = plus(s.tokens, line.tokens)
            s.micros = plus(s.micros, line.micros)
            for m in line.models { s.model(m.name, m.tokens, m.micros) }
            if line.capped { s.capped = true }
        }
        s.sources.insert("full_snapshot")
        s.fullDigests[line.device] = rowsDigest(line.device, line.tool, line.day)
        sums[key] = s
    }

    func rawLines(_ device: String) -> [Line] {
        guard let data = input.full[device], data.costCoverage else { return [] }
        return data.costDays.map { Line(device: device, tool: $0.tool, day: $0.day, account: $0.account,
                                        tokens: $0.tokens, micros: $0.micros, models: $0.models,
                                        capped: $0.models.count >= 20) }
    }

    func rawLedger(_ device: String) -> [Line] {
        guard let data = input.full[device], data.tokenCoverage else { return [] }
        return data.tokenDays.map { Line(device: device, tool: $0.tool, day: $0.day, account: "", tokens: $0.tokens,
                                         micros: 0, models: [], capped: false) }
    }

    func bestOf(_ reqs: [Req]) -> [Req] {
        reqs.filter { r in
            guard !r.bad else { return false }
            guard r.e.nativeID != nil else { return true }
            return !reqs.contains { o in
                !o.bad && o.e.nativeID == r.e.nativeID && !Self.same(o, r) && Self.outranks(o, r, sameDevice: false)
            }
        }
    }

    func amount(_ e: In.Event) -> Int64 { total([e.freshInput, e.output, e.cacheRead, e.cacheCreation]) }

    func buildRecords() {
        let fulls = input.devices.filter { $0.kind == .full && !$0.unavailable }.map(\.id)
        var reqs: [Req] = []
        for device in fulls {
            for var e in input.full[device]?.events ?? [] where e.via == nil && e.tool.supportsTokenCost {
                e.owner = device
                reqs.append(Req(e: e, full: true, subject: device, day: e.sourceDay ?? "", amount: amount(e),
                                cost: e.basisCost ?? 0))
            }
        }
        for (id, plan) in writerPlans where !plan.held {
            for var e in input.writerEvents[id] ?? [] where e.via == nil && e.tool.supportsTokenCost {
                if let from = plan.from, e.t < from { continue }
                e.owner = id
                reqs.append(Req(e: e, full: false, subject: plan.subject, day: Civil.local(e.t, plan.zone),
                                amount: amount(e), cost: Self.price(e)))
            }
        }
        for entry in countedFacts { ownUsage[entry.subject, default: []].insert(entry.tool.rawValue + "|" + entry.day) }
        for r in reqs where !r.full && !r.bad && legacies[r.subject] != nil {
            ownUsage[r.subject, default: []].insert(r.e.tool.rawValue + "|" + r.day)
        }
        let scoped = reqs.filter { selected($0.subject) }
        let scopedFulls = fulls.filter(selected)
        let costCut = deductions(scoped, ledger: false)
        let ledgerCut = deductions(scoped, ledger: true)
        var costLines: [Line] = []
        var ledgerLines: [Line] = []
        for device in scopedFulls {
            for line in rawLines(device) {
                var adjusted = line
                if !line.account.hasPrefix("gx-"), let d = costCut[device + "|" + line.tool.rawValue + "|" + line.day] {
                    adjusted.tokens = max(0, minus(line.tokens, d.tokens))
                    adjusted.micros = max(0, minus(line.micros, d.micros))
                    adjusted.models = Self.shrink(line.models, d.byModel, adjusted.tokens, adjusted.micros)
                } else {
                    adjusted.models = Self.shrink(line.models, [:], line.tokens, line.micros)
                }
                costLines.append(adjusted)
            }
            for line in rawLedger(device) {
                var adjusted = line
                if let d = ledgerCut[device + "|" + line.tool.rawValue + "|" + line.day] {
                    adjusted.tokens = max(0, minus(line.tokens, d.tokens))
                }
                ledgerLines.append(adjusted)
            }
        }
        var costExtra: [String: Int64] = [:]
        var ledgerExtra: [String: Int64] = [:]
        for r in scoped where !r.full && r.e.tool == .grok {
            let key = Civil.utc(r.e.t) + "|grok"
            if counts(r, among: scoped, ledger: false) { costExtra[key] = plus(costExtra[key] ?? 0, r.amount) }
            if counts(r, among: scoped, ledger: true) { ledgerExtra[key] = plus(ledgerExtra[key] ?? 0, r.amount) }
        }
        for entry in countedFacts where entry.tool == .grok && selected(entry.subject) {
            let key = Civil.utc(entry.fact.t) + "|grok"
            costExtra[key] = plus(costExtra[key] ?? 0, Self.tokensOf(entry.fact))
            ledgerExtra[key] = plus(ledgerExtra[key] ?? 0, Self.tokensOf(entry.fact))
        }
        let costCounted = scoped.filter { $0.full && counts($0, among: scoped, ledger: false) }
        let ledgerCounted = scoped.filter { $0.full && counts($0, among: scoped, ledger: true) }
        for line in accounts(costLines, pick: true, native: nil, requests: costCounted, extra: costExtra) {
            addLine(recordKey(nil, line.tool, line.day), line, ledger: false)
        }
        for line in accounts(costLines, pick: true, native: ledgerLines, requests: ledgerCounted, extra: ledgerExtra) {
            addLine(recordKey(nil, line.tool, line.day), line, ledger: true)
        }
        // § 4.5: any cost row, a dashboard row included, nulls the ledger of a
        // device with cost coverage and no token coverage.
        for device in scopedFulls {
            guard let data = input.full[device], data.costCoverage, !data.tokenCoverage else { continue }
            for row in data.costDays { sums[recordKey(nil, row.tool, row.day), default: Sum()].noLedger = true }
        }
        for r in scoped where !r.full && !r.bad {
            let c = counts(r, among: scoped, ledger: false)
            let l = counts(r, among: scoped, ledger: true)
            if c || l { addWriter(recordKey(nil, r.e.tool, r.day), r, cost: c, ledger: l) }
        }
        for entry in countedFacts where selected(entry.subject) {
            addFact(recordKey(nil, entry.tool, entry.day), entry)
        }

        if custom == nil {
            for device in fulls {
                guard let data = input.full[device] else { continue }
                let own = bestOf(reqs.filter { $0.full && $0.e.owner == device })
                let raw = rawLines(device).map { line -> Line in
                    var l = line
                    l.models = Self.shrink(line.models, [:], line.tokens, line.micros)
                    return l
                }
                let lines = accounts(raw, pick: false, native: nil, requests: own, extra: [:])
                var cursorDays: Set<String> = []
                for line in lines where line.tool == .cursor { cursorDays.insert(line.day) }
                for day in cursorDays {
                    var best: [String: Line] = [:]
                    for line in lines where line.tool == .cursor && line.day == day {
                        if let held = best[line.account],
                           held.micros > line.micros || (held.micros == line.micros && held.tokens >= line.tokens) { continue }
                        best[line.account] = line
                    }
                    var namedT: Int64 = 0, namedM: Int64 = 0, rest: Int64 = 0
                    for (account, line) in best {
                        if account.hasPrefix("gx-") { rest = plus(rest, line.tokens) } else if !account.isEmpty {
                            namedT = plus(namedT, line.tokens); namedM = plus(namedM, line.micros)
                        }
                    }
                    var t = plus(namedT, rest), m = namedM
                    if let u = best[""], u.micros > namedM || (u.micros == namedM && u.tokens > namedT) {
                        t = plus(u.tokens, rest); m = u.micros
                    }
                    let key = recordKey(device, .cursor, day)
                    var s = sums[key] ?? Sum()
                    s.tokens = plus(s.tokens, t); s.micros = plus(s.micros, m); s.sources.insert("full_snapshot")
                    sums[key] = s
                }
                for line in lines where line.tool != .cursor {
                    var s = sums[recordKey(device, line.tool, line.day)] ?? Sum()
                    s.tokens = plus(s.tokens, line.tokens); s.micros = plus(s.micros, line.micros)
                    for mrow in line.models { s.model(mrow.name, mrow.tokens, mrow.micros) }
                    if line.capped { s.capped = true }
                    s.sources.insert("full_snapshot")
                    sums[recordKey(device, line.tool, line.day)] = s
                }
                if data.tokenCoverage {
                    for line in accounts(raw, pick: false, native: rawLedger(device), requests: own, extra: [:]) {
                        var s = sums[recordKey(device, line.tool, line.day)] ?? Sum()
                        s.ledger = plus(s.ledger, line.tokens)
                        s.sources.insert("full_snapshot")
                        sums[recordKey(device, line.tool, line.day)] = s
                    }
                } else if data.costCoverage {
                    for row in data.costDays { sums[recordKey(device, row.tool, row.day), default: Sum()].noLedger = true }
                }
                for key in sums.keys where key.hasPrefix("day/d/\(device)/") {
                    let parts = key.split(separator: "/").map(String.init)
                    if let tool = ToolType(rawValue: parts[3]) { sums[key]?.fullDigests[device] = rowsDigest(device, tool, parts[4]) }
                }
            }
            for (id, plan) in writerPlans where !plan.held && plan.subject == id {
                for r in bestOf(reqs.filter { !$0.full && $0.subject == id }) {
                    addWriter(recordKey(id, r.e.tool, r.day), r, cost: true, ledger: true)
                }
            }
            for id in legacies.keys {
                for entry in countedFacts where entry.subject == id { addFact(recordKey(id, entry.tool, entry.day), entry) }
                for r in bestOf(reqs.filter { !$0.full && $0.subject == id }) {
                    addWriter(recordKey(id, r.e.tool, r.day), r, cost: true, ledger: true)
                }
            }
        }

        // Q1: an unknown day is marked only for a tool on which the subject
        // itself has usage that day; nothing is written for other days.
        for (id, s) in legacies where selected(id) {
            let usage = ownUsage[id] ?? []
            for day in marks(s).all {
                for tool in ToolType.allCases where usage.contains(tool.rawValue + "|" + day) {
                    // Only records that exist: no zero record is written (Q1).
                    var keys = [recordKey(nil, tool, day)]
                    if custom == nil { keys.append(recordKey(id, tool, day)) }
                    for key in keys where sums[key] != nil { sums[key]?.partial = true }
                }
            }
        }
    }

    func marks(_ s: Legacy) -> (open: String?, all: Set<String>) {
        guard let zone = s.revision?.timeZone else { return (nil, []) }
        let today = Civil.localNumber(input.now, zone)
        var open: Int64?
        var all: Set<String> = []
        // Day numbers, cut to the labels a record can carry (1970-01-01, day
        // 0, through 9999-12-30), so a value range of any size stays finite.
        let end = Civil.number(9999, 12, 30)
        for (from, to) in s.unknown where to.map({ from < $0 }) ?? true {
            let na = max(0, Civil.localNumber(from, zone))
            let nb = min(end, to.map { Civil.localNumber(minus($0, 1), zone) } ?? today)
            guard na <= nb else { continue }
            if to == nil { open = min(open ?? na, na) }
            for n in na...nb { all.insert(Civil.text(n)) }
        }
        return (open.map(Civil.text), all)
    }

    func dayRecord(_ key: String, _ s: Sum) -> UsageSummaryDay? {
        let parts = key.split(separator: "/").map(String.init)
        guard parts.count == 5, let tool = ToolType(rawValue: parts[3]) else { return nil }
        let subject: String? = parts[1] == "g" ? nil : parts[2]
        var rows = s.models.map { (key: $0.key, row: Row(name: modelName($0.key), tokens: $0.value.0, micros: $0.value.1)) }
        rows.sort { a, b in
            a.row.micros != b.row.micros ? a.row.micros > b.row.micros
                : (a.row.tokens != b.row.tokens ? a.row.tokens > b.row.tokens : a.key.lexicographicallyPrecedes(b.key))
        }
        let kept = rows.prefix(20).map {
            Row(name: $0.row.name, tokens: min($0.row.tokens, s.tokens), micros: min($0.row.micros, s.micros))
        }
        return UsageSummaryDay(scope: subject == nil ? "group" : "device", subject: subject, tool: tool, day: parts[4],
                               micros: s.micros, tokens: s.tokens, ledgerTokens: s.noLedger ? nil : s.ledger,
                               unpricedTokens: s.unpriced, models: Array(kept), modelsTruncated: rows.count > 20 || s.capped,
                               sources: s.sources.sorted(by: before), partial: s.partial)
    }

    func print(_ s: Sum) -> UsageSummaryFingerprint {
        UsageSummaryFingerprint(full: s.fullDigests, legacy: s.lids, writers: s.writers.sorted(by: before),
                                handoffs: s.handoffs.sorted(by: before))
    }

    // MARK: Final days, walked day label by day label

    struct Finals {
        var days: [UsageSummaryDay] = []
        var cut: String?
        var prints: [String: UsageSummaryFingerprint] = [:]
        var snapshots: [String: [String]] = [:]
        var expired: [String] = []
    }

    /// Who is in the group scope right now, contributing or not: full
    /// devices still on the roster and legacy subjects with sharing on.
    func scopeMembers() -> [String] {
        var ids: Set<String> = []
        for device in input.devices where device.kind == .full && !device.unavailable { ids.insert(device.id) }
        for (id, s) in legacies where s.on { ids.insert(id) }
        return ids.sorted(by: before)
    }

    static func snapshotName(_ members: [String]) -> String {
        let value = SyncJSON.object(["members": .array(members.map { .string($0) })])
        guard let hash = try? SyncCrypto.hash("vibebar/v2/summary-scope", value) else { return "" }
        return SyncCrypto.b64(hash)
    }

    /// The members a stored snapshot names, trusted only when they hash back
    /// to its name.
    func remembered(_ name: String?) -> [String]? {
        guard let name, let list = input.reference.scopeSnapshots[name] else { return nil }
        let ordered = list.sorted(by: before)
        return Self.snapshotName(ordered) == name ? ordered : nil
    }

    static func earliest(_ day: String) -> Int64? { Civil.parse(day).map { $0 * 86_400 - 50_400 } }

    static func isFinal(_ day: String, at r: Int64) -> Bool { earliest(day).map { r >= $0 - 172_800 } ?? false }

    static func unavailable(_ record: UsageSummaryDay) -> UsageSummaryDay {
        var day = record
        day.final = "unavailable"; day.finalReason = "withdrawn"
        day.micros = 0; day.tokens = 0; day.ledgerTokens = 0; day.unpricedTokens = 0
        day.models = []; day.modelsTruncated = false; day.partial = true
        return day
    }

    func finalDays(_ fresh: [String: UsageSummaryDay]) -> Finals {
        let now = input.now
        let r = now - (now % 3600) - 34_560_000
        var finals = Finals()
        if custom != nil {
            finals.days = fresh.values.filter { !Self.isFinal($0.day, at: r) }
            finals.expired = Set(fresh.values.filter { Self.isFinal($0.day, at: r) }.map(\.day)).sorted(by: before)
            return finals
        }
        var cut = input.reference.unrecoverableThrough
        if let term = input.term, !term.inheritanceVerified {
            let r0 = term.startedAt - (term.startedAt % 3600) - 34_560_000
            // The last day label already final when the term began.
            var n = Civil.floorDiv(r0, 86_400) + 5
            while !Self.isFinal(Civil.text(n), at: r0) { n -= 1 }
            let last = Civil.text(n)
            if cut == nil || before(cut!, last) { cut = last }
        }
        finals.cut = cut
        let members = scopeMembers()
        let here = Self.snapshotName(members)
        var gone: Set<String> = []
        for (_, s) in legacies where s.revision != nil && !s.on { gone.insert(s.id) }
        let waiting = Set(writerPlans.filter { $0.value.link == "waiting" }.map(\.key))

        // Every record of the result and of the reference, by day label.
        var labels: [String: (fresh: [String: UsageSummaryDay], old: [String: UsageSummaryDay])] = [:]
        for day in fresh.values { labels[day.day, default: ([:], [:])].fresh[day.id] = day }
        for day in input.reference.days where labels[day.day]?.old[day.id] == nil {
            labels[day.day, default: ([:], [:])].old[day.id] = day
        }
        for label in labels.keys.sorted(by: before) {
            let (newer, older) = labels[label]!
            if let cut, !before(cut, label) { continue }
            guard Self.isFinal(label, at: r) else {
                finals.days += newer.values
                continue
            }
            let late = Self.earliest(label).map { r >= $0 } ?? false
            // The tools of this day whose figures carry withdrawn history: a
            // withdrawn subject's record listing `legacy_hour`, or already
            // unavailable, among what was last published for the day.
            let withdrawnTools = Set(older.values.filter { record in
                record.subject.map(gone.contains) == true
                    && (record.sources.contains("legacy_hour") || record.final == "unavailable")
            }.map(\.tool))
            func withdrawn(_ record: UsageSummaryDay) -> Bool {
                if let subject = record.subject {
                    return gone.contains(subject) && record.sources.contains("legacy_hour")
                }
                return withdrawnTools.contains(record.tool)
            }
            for id in Set(newer.keys).union(older.keys).sorted(by: before) {
                if let kept = older[id], kept.final != nil {
                    finals.days.append(carryFinal(id, kept, withdrawn: withdrawn(kept), waiting: waiting, members: members,
                                                  here: here, into: &finals))
                } else if let kept = older[id], late || input.reference.inherited {
                    // First freeze from what was last published or inherited.
                    var basis = prints[id] ?? UsageSummaryFingerprint()
                    basis.frozenReason = nil
                    basis.scope = here
                    finals.prints[id] = basis
                    var day = kept
                    day.final = "frozen"; day.finalReason = nil
                    finals.days.append(withdrawn(kept) ? Self.unavailable(day) : day)
                } else if var day = newer[id] {
                    day.final = "frozen"; day.finalReason = late ? "late" : nil
                    var basis = prints[id] ?? UsageSummaryFingerprint()
                    basis.frozenReason = day.finalReason
                    basis.scope = here
                    finals.prints[id] = basis
                    finals.days.append(day)
                }
            }
        }
        for name in Set(finals.prints.values.compactMap(\.scope)) {
            if name == here {
                finals.snapshots[name] = members
            } else if let list = remembered(name) {
                finals.snapshots[name] = list
            }
        }
        return finals
    }

    /// A record already final in the reference: carried with its markings.
    func carryFinal(_ id: String, _ kept: UsageSummaryDay, withdrawn: Bool, waiting: Set<String>, members: [String],
                    here: String, into finals: inout Finals) -> UsageSummaryDay {
        var day = kept
        let stored = input.reference.fingerprints[id]
        var basis: UsageSummaryFingerprint
        if let stored {
            basis = stored
        } else {
            // Nothing kept from the freeze: today's inputs become the
            // baseline later runs compare against.
            basis = prints[id] ?? UsageSummaryFingerprint()
            basis.frozenReason = kept.final == "frozen" ? kept.finalReason : nil
            basis.scope = here
        }
        finals.prints[id] = basis
        if kept.final == "unavailable" || withdrawn { return Self.unavailable(day) }
        if basis.writers.contains(where: { tag in waiting.contains { tag.hasPrefix($0 + "@") } }) {
            day.final = "regenerate"; day.finalReason = "awaiting_link"
        } else if let stored {
            let then = remembered(stored.scope).map(Set.init)
            if let why = change(stored, prints[id] ?? UsageSummaryFingerprint(), members: then) {
                day.final = "regenerate"; day.finalReason = why
            } else {
                day.final = "frozen"; day.finalReason = stored.frozenReason
            }
        }
        return day
    }

    /// The change a frozen record reports, from the contributor sets on both
    /// sides at once. `then` is who was in the scope when it froze, nil when
    /// unknown. A contributor that left counts as a scope change only when it
    /// departed (left the roster or the scope, was held, or its decision is no
    /// longer applied); ordinary detail expiry is no change.
    func change(_ was: UsageSummaryFingerprint, _ now: UsageSummaryFingerprint, members then: Set<String>?) -> String? {
        func member(_ id: String) -> Bool { then.map { $0.contains(id) } ?? false }
        let applied = Set(viaStates.values.flatMap(\.applied))
        func departedDevice(_ id: String) -> Bool { roster[id] == nil || roster[id]?.unavailable == true }
        func departedSubject(_ id: String) -> Bool { legacies[id]?.on != true }
        func departedWriter(_ tag: String) -> Bool {
            let writer = String(tag.split(separator: "@", maxSplits: 1).first ?? "")
            return roster[writer] == nil || roster[writer]?.unavailable == true || writerPlans[writer]?.held == true
        }
        let fullBefore = Set(was.full.keys), fullNow = Set(now.full.keys)
        let legacyBefore = Set(was.legacy.keys), legacyNow = Set(now.legacy.keys)
        let writersBefore = Set(was.writers), writersNow = Set(now.writers)
        let handoffsBefore = Set(was.handoffs), handoffsNow = Set(now.handoffs)
        let fullIn = fullNow.subtracting(fullBefore), fullOut = fullBefore.subtracting(fullNow)
        let legacyIn = legacyNow.subtracting(legacyBefore), legacyOut = legacyBefore.subtracting(legacyNow)

        let scope = fullIn.contains { !member($0) } || legacyIn.contains { !member($0) }
            || fullOut.contains(where: departedDevice) || legacyOut.contains(where: departedSubject)
            || !writersNow.subtracting(writersBefore).isEmpty
            || writersBefore.subtracting(writersNow).contains(where: departedWriter)
            || !handoffsNow.subtracting(handoffsBefore).isEmpty
            || handoffsBefore.subtracting(handoffsNow).contains { !applied.contains($0) }
        if scope { return "scope_change" }

        let correction = fullBefore.contains { now.full[$0] != was.full[$0] }
            || was.legacy.contains { subject, lids in lids.contains { now.legacy[subject]?[$0.key] != $0.value } }
        if correction { return "correction" }

        let fresh = !fullIn.isEmpty || !legacyIn.isEmpty
            || now.legacy.contains { subject, lids in lids.keys.contains { was.legacy[subject]?[$0] == nil } }
        return fresh ? "new_history" : nil
    }

    var prints: [String: UsageSummaryFingerprint] = [:]

    // MARK: States

    func states() -> [UsageSummaryState] {
        guard custom == nil else { return [] }
        var out: [UsageSummaryState] = []
        let order = ["conflict", "confirm_again", "needs_recovery", "waiting", "bound", "rejected", "own"]
        for (id, s) in legacies {
            let via = s.revision?.legacyProducer
            let plans = writerPlans.filter { $0.value.via != nil && $0.value.via == via }
            let vstate = via.flatMap { viaStates[$0] }
            var link = "none"
            var who: Set<String> = []
            if let vstate, vstate.conflict {
                link = "conflict"
                who = vstate.involved.union(plans.filter { $0.value.link == "conflict" }.map(\.key))
            } else if let found = order.first(where: { name in plans.contains { $0.value.link == name } }) {
                link = found
                who = Set(plans.filter { $0.value.link == found }.map(\.key))
            }
            let m = marks(s)
            let rest = Array(m.all.filter { m.open == nil || before($0, m.open!) }).compactMap(Civil.parse).sorted()
            var spans: [UsageSummaryState.DayRange] = []
            var i = 0
            while i < rest.count {
                var j = i
                while j + 1 < rest.count && rest[j + 1] == rest[j] + 1 { j += 1 }
                spans.append(.init(first: Civil.text(rest[i]), last: Civil.text(rest[j])))
                i = j + 1
            }
            if spans.count > 16 { spans = Array(spans.prefix(15)) + [.init(first: spans[15].first, last: spans.last!.last)] }
            let pinned = s.paused ? input.reference.states.first { $0.subject == id && $0.revision != nil } : nil
            // Q2: no zone when the subject contributes nothing.
            let contributes = s.on && !(ownUsage[id] ?? []).isEmpty
            let revision: UsageSummaryState.Revision?
            if let pinned {
                revision = pinned.revision
            } else {
                revision = s.revision.map { .init(number: $0.revision, digest: $0.digest) }
            }
            let grant = consentGenerations[id] ?? pinned?.grant
            var binding = vstate?.evidence ?? pinned?.bindingEvidence
            if binding == nil, s.revision != nil, let writer = vstate?.contract?.writer,
               let record = input.handoffs.first(where: { $0.writer == writer && vstate?.applied.contains($0.digest) == true }) {
                binding = UsageSummaryState.BindingEvidence(record)
            }
            let legacyVia = s.revision != nil && pinned != nil
                ? pinned?.legacyVia : pausedProducers[id] ?? (who.isEmpty ? nil : via)
            var projected = UsageSummaryState(
                subject: id, revision: revision,
                timeZone: pinned?.timeZone ?? (contributes ? s.revision?.timeZone : nil),
                handoffs: pinned?.handoffs ?? Array((vstate?.applied ?? []).sorted(by: before).prefix(16)),
                history: s.history, historyReason: s.reason, earlierMissing: s.earlier, link: pinned?.link ?? link,
                writers: pinned?.writers.filter { !departedWriters[id, default: []].contains($0) }
                    ?? Array(who.sorted(by: before).prefix(8)), partialFrom: m.open, gaps: spans,
                requestDetail: plans.contains { $0.value.link == "bound" } && s.on ? "partial" : "none",
                forwardedThrough: s.on ? s.forwarded : nil,
                legacyVia: legacyVia, grant: grant, bindingEvidence: binding)
            if let pinned {
                projected.bindings = pinned.bindings
            } else if s.revision != nil, let vstate {
                var writersSeen = Set(projected.bindings.map(\.writer))
                for writer in vstate.rejected.sorted() where writersSeen.contains(writer) || writersSeen.count < 8 {
                    if projected.bindings.contains(where: { $0.writer == writer && $0.binding == "reject" }) { continue }
                    if let record = input.handoffs.filter({ candidate in
                        candidate.writer == writer && candidate.via == via && candidate.binding == "reject" &&
                            candidate.hour == vstate.rejectHour[writer] && handoffValid(candidate)
                    }).sorted(by: { before($0.digest, $1.digest) }).first {
                        projected.bindings.append(.init(record))
                        writersSeen.insert(writer)
                    } else if let previous = input.reference.states.first(where: { $0.subject == id })?
                        .bindings.first(where: { $0.writer == writer && $0.binding == "reject" && $0.hour == vstate.rejectHour[writer] }) {
                        projected.bindings.append(previous)
                        writersSeen.insert(writer)
                    }
                }
                projected.bindings.sort { ($0.writer, $0.binding) < ($1.writer, $1.binding) }
            }
            out.append(projected)
        }
        for (id, plan) in writerPlans {
            if missingSubjectPins.contains(id), let prior = input.reference.states.first(where: { $0.subject == id }) {
                out.append(prior)
                continue
            }
            let own = !plan.held && plan.subject == id
            out.append(UsageSummaryState(
                subject: id, revision: writerRevision[id].map { .init(number: $0.revision, digest: $0.digest) },
                timeZone: own ? plan.zone : nil, handoffs: Array(plan.handoffs.sorted(by: before).prefix(16)),
                link: plan.link, writers: [id], requestDetail: "full"))
        }
        for state in input.reference.states where state.revision != nil && writerPlans[state.subject] == nil {
            if let device = roster[state.subject], device.kind == .writer, device.revoked, device.unavailable {
                out.append(state)
            }
        }
        return out.sorted { before($0.id, $1.id) }
    }

    func run() -> UsageReconciler.Output {
        checkFeeds()
        chooseSubjects()
        historyStates()
        classify()
        collectFacts()
        buildRecords()
        var fresh: [String: UsageSummaryDay] = [:]
        for (key, s) in sums {
            if let day = dayRecord(key, s) { fresh[key] = day; prints[key] = print(s) }
        }
        let finals = finalDays(fresh)
        return .init(days: finals.days.sorted { before($0.id, $1.id) }, states: states(), unrecoverableThrough: finals.cut,
                     fingerprints: finals.prints, scopeSnapshots: finals.snapshots, expiredDays: finals.expired)
    }
}

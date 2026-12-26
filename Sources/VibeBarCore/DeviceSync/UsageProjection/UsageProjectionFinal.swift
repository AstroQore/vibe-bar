import Foundation

extension UsageProjection {
    /// R: the start of the current UTC hour minus 400 days (§ 6 step 12).
    static func retention(_ now: Int64) -> Int64 { now - now % 3600 - 400 * 86_400 }

    /// The earliest instant a day label can denote: its 00:00 in UTC+14.
    static func earliest(_ day: String) -> Int64? { UsageSummaryInput.dayValue(day).map { $0 - 14 * 3600 } }

    /// Final once R has reached the earliest instant less 48 hours.
    static func isFinal(_ day: String, retention: Int64) -> Bool {
        guard let earliest = earliest(day) else { return false }
        return retention >= earliest - 48 * 3600
    }

    /// A late run: detail for the day may already have expired.
    static func isLate(_ day: String, retention: Int64) -> Bool {
        guard let earliest = earliest(day) else { return false }
        return retention >= earliest
    }

    static let scopeLabel = "vibebar/v2/summary-scope"

    /// Digest of one scope snapshot: the sorted member ids under an object.
    static func scopeDigest(_ members: [String]) -> String {
        (try? SyncCrypto.hash(scopeLabel, .object(["members": .array(members.map(SyncJSON.string))])))
            .map(SyncCrypto.b64) ?? ""
    }

    /// Which change a frozen record would take, or nil (§ 6 step 12).
    /// `members` is the scope snapshot the record froze with, nil when that
    /// snapshot is unknown: then nothing can be shown to have been a member,
    /// and a contributor the record did not list counts as a scope change.
    /// Departures are known from the roster, the writers' classification,
    /// the applied handoffs and the subjects' sharing — never inferred from
    /// detail that merely expired: a contributor missing from `current` that
    /// has not departed is a correction or nothing.
    struct Departures {
        var full: (String) -> Bool
        /// `writer@subject` whose writer no longer counts at all.
        var writer: (String) -> Bool
        /// An applied handoff digest no longer applied.
        var handoff: (String) -> Bool
        /// A legacy subject that is no longer a member of the scope.
        var legacy: (String) -> Bool
    }

    static func regenerateReason(stored: UsageSummaryFingerprint, current: UsageSummaryFingerprint,
                                 members: Set<String>?, departed: Departures) -> String? {
        func member(_ id: String) -> Bool { members?.contains(id) == true }
        if !Set(current.writers).isSubset(of: Set(stored.writers))
            || !Set(current.handoffs).isSubset(of: Set(stored.handoffs)) {
            return "scope_change"
        }
        // A writer's counted events leaving, or a handoff decision covering
        // the day changing.
        if stored.writers.contains(where: { !current.writers.contains($0) && departed.writer($0) })
            || stored.handoffs.contains(where: { !current.handoffs.contains($0) && departed.handoff($0) }) {
            return "scope_change"
        }
        if stored.full.keys.contains(where: { current.full[$0] == nil && departed.full($0) }) { return "scope_change" }
        if stored.legacy.keys.contains(where: { current.legacy[$0] == nil && departed.legacy($0) }) { return "scope_change" }
        // A contributor the record never listed that was outside the scope
        // when the day froze has entered it since.
        if current.legacy.keys.contains(where: { stored.legacy[$0] == nil && !member($0) })
            || current.full.keys.contains(where: { stored.full[$0] == nil && !member($0) }) {
            return "scope_change"
        }
        if stored.full.contains(where: { current.full[$0.key] != $0.value }) { return "correction" }
        for (subject, lids) in stored.legacy {
            let now = current.legacy[subject] ?? [:]
            if lids.contains(where: { now[$0.key] != $0.value }) { return "correction" }
        }
        // What is left is new data from members: more facts of a listed
        // subject, or the first facts or rows of a member that had none.
        for (subject, lids) in current.legacy where lids.keys.contains(where: { stored.legacy[subject]?[$0] == nil }) {
            return "new_history"
        }
        if current.full.keys.contains(where: { stored.full[$0] == nil }) { return "new_history" }
        return nil
    }
}

extension UsageProjectionContext {
    /// A snapshot handed back in the reference, only when its members still
    /// hash to the digest that names it.
    func storedSnapshot(_ digest: String?) -> [String]? {
        guard let digest, let members = input.reference.scopeSnapshots[digest] else { return nil }
        let sorted = members.sorted(by: Self.less)
        return UsageProjection.scopeDigest(sorted) == digest ? sorted : nil
    }

    /// § 6 step 12: freezing, markings, inheritance and
    /// `unrecoverable_through`.
    func finalise() throws {
        let retention = UsageProjection.retention(now)
        if !isGroup {
            var expired: Set<String> = []
            for id in computed.keys.sorted(by: Self.less) {
                guard let day = computed[id] else { continue }
                if UsageProjection.isFinal(day.day, retention: retention) {
                    expired.insert(day.day)
                    expiredTools[day.day, default: []].insert(day.tool)
                } else {
                    days.append(day)
                }
            }
            expiredDays = expired.sorted(by: Self.less)
            return
        }
        var unrecoverable = input.reference.unrecoverableThrough
        if let term = input.term, !term.inheritanceVerified {
            let last = Self.utcLabel(UsageProjection.retention(term.startedAt) + 62 * 3600)
            if unrecoverable.map({ Self.less($0, last) }) ?? true { unrecoverable = last }
        }
        unrecoverableThrough = unrecoverable
        // The scope snapshot of this run: every full device and every shared
        // legacy subject, contributing or not. Records frozen now refer to it.
        let members = Set(input.devices.filter { $0.kind == .full && !$0.unavailable }.map(\.id))
            .union(legacy.values.filter(\.sharing).map(\.id)).sorted(by: Self.less)
        let scope = UsageProjection.scopeDigest(members)
        let reference = Dictionary(input.reference.days.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let withdrawn = Set(legacy.values.filter { $0.revision != nil && !$0.sharing }.map(\.id))
        // Records carried from the reference this run: already final, or
        // frozen now from the last published or inherited record (late or
        // first run of a term). Either way withdrawn history must not show.
        func carriedFrozen(_ record: UsageSummaryDay) -> Bool {
            if record.final != nil { return true }
            return UsageProjection.isFinal(record.day, retention: retention)
                && (UsageProjection.isLate(record.day, retention: retention) || input.reference.inherited)
        }
        var unavailableDays: Set<String> = []
        for record in input.reference.days where carriedFrozen(record) {
            guard let subject = record.subject, withdrawn.contains(subject),
                  record.sources.contains("legacy_hour") || record.final == "unavailable" else { continue }
            unavailableDays.insert(record.tool.rawValue + "|" + record.day)
        }
        func withdrawnRecord(_ record: UsageSummaryDay) -> Bool {
            record.subject.map { withdrawn.contains($0) && record.sources.contains("legacy_hour") }
                ?? unavailableDays.contains(record.tool.rawValue + "|" + record.day)
        }
        func markWithdrawn(_ day: inout UsageSummaryDay) {
            day.final = "unavailable"
            day.finalReason = "withdrawn"
            day.micros = 0
            day.tokens = 0
            day.ledgerTokens = 0
            day.unpricedTokens = 0
            day.models = []
            day.modelsTruncated = false
            day.partial = true
        }
        let waiting = Set(writers.values.filter { $0.link == "waiting" }.map(\.id))
        let appliedNow = Set(vias.values.flatMap(\.applied))
        let departures = UsageProjection.Departures(
            full: { [devices] device in devices[device] == nil || devices[device]?.unavailable == true },
            // A writer that is gone, unavailable or held no longer counts at
            // all. A writer that only moved to another subject (bound later,
            // or back under its own UUID) still counts: its own frozen
            // records stay as they are (§ 9.2), and the move reaches the
            // group record as a new writer entry or a changed handoff.
            writer: { [devices, writers] entry in
                let id = String(entry.split(separator: "@", maxSplits: 1).first ?? "")
                guard let device = devices[id], !device.unavailable, let plan = writers[id] else { return true }
                return plan.held
            },
            handoff: { !appliedNow.contains($0) },
            legacy: { [legacy] subject in legacy[subject]?.sharing != true })

        let ids = Set(computed.keys).union(reference.keys)
        for id in ids.sorted(by: Self.less) {
            let record = computed[id] ?? reference[id]
            guard let record else { continue }
            if let limit = unrecoverable, !Self.less(limit, record.day) { continue }
            guard UsageProjection.isFinal(record.day, retention: retention) else {
                if let fresh = computed[id] { days.append(fresh) }
                continue
            }
            if let carried = reference[id], let final = carried.final {
                var day = carried
                var print = input.reference.fingerprints[id] ?? currentPrints[id] ?? UsageSummaryFingerprint()
                if input.reference.fingerprints[id] == nil {
                    print.frozenReason = final == "frozen" ? carried.finalReason : nil
                    print.scope = scope
                }
                fingerprints[id] = print
                if final == "unavailable" || withdrawnRecord(carried) {
                    markWithdrawn(&day)
                } else if print.writers.contains(where: { waiting.contains(String($0.split(separator: "@")[0])) }) {
                    day.final = "regenerate"
                    day.finalReason = "awaiting_link"
                } else if input.reference.fingerprints[id] != nil,
                          let reason = UsageProjection.regenerateReason(
                              stored: print, current: currentPrints[id] ?? UsageSummaryFingerprint(),
                              members: storedSnapshot(print.scope).map(Set.init),
                              departed: departures) {
                    day.final = "regenerate"
                    day.finalReason = reason
                } else if input.reference.fingerprints[id] != nil {
                    day.final = "frozen"
                    day.finalReason = print.frozenReason
                }
                days.append(day)
                continue
            }
            let late = UsageProjection.isLate(record.day, retention: retention)
            if let carried = reference[id], late || input.reference.inherited {
                var day = carried
                day.final = "frozen"
                day.finalReason = nil
                if withdrawnRecord(carried) { markWithdrawn(&day) }
                var print = currentPrints[id] ?? UsageSummaryFingerprint()
                print.frozenReason = nil
                print.scope = scope
                fingerprints[id] = print
                days.append(day)
            } else if var fresh = computed[id] {
                fresh.final = "frozen"
                fresh.finalReason = late ? "late" : nil
                var print = currentPrints[id] ?? UsageSummaryFingerprint()
                print.frozenReason = fresh.finalReason
                print.scope = scope
                fingerprints[id] = print
                days.append(fresh)
            }
        }
        for print in fingerprints.values {
            guard let digest = print.scope, scopeSnapshots[digest] == nil else { continue }
            if digest == scope {
                scopeSnapshots[digest] = members
            } else if let kept = storedSnapshot(digest) {
                scopeSnapshots[digest] = kept
            }
        }
    }
}

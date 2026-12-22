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

    /// Which change a frozen record would take, or nil (§ 6 step 12).
    static func regenerateReason(stored: UsageSummaryFingerprint, current: UsageSummaryFingerprint,
                                 departed: (String) -> Bool) -> String? {
        if !Set(current.writers).isSubset(of: Set(stored.writers))
            || !Set(current.handoffs).isSubset(of: Set(stored.handoffs)) {
            return "scope_change"
        }
        if stored.full.keys.contains(where: { current.full[$0] == nil && departed($0) }) { return "scope_change" }
        if stored.legacy.keys.contains(where: { current.legacy[$0] == nil }) { return "scope_change" }
        if stored.full != current.full { return "correction" }
        var added = false
        for (subject, lids) in stored.legacy {
            let now = current.legacy[subject] ?? [:]
            if lids.contains(where: { now[$0.key] != $0.value }) { return "correction" }
        }
        for (subject, lids) in current.legacy where lids.keys.contains(where: { stored.legacy[subject]?[$0] == nil }) {
            added = true
        }
        return added ? "new_history" : nil
    }
}

extension UsageProjectionContext {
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
        let reference = Dictionary(input.reference.days.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let withdrawn = Set(legacy.values.filter { $0.revision != nil && !$0.sharing }.map(\.id))
        var unavailableDays: Set<String> = []
        for record in input.reference.days where record.final != nil {
            guard let subject = record.subject, withdrawn.contains(subject),
                  record.sources.contains("legacy_hour") || record.final == "unavailable" else { continue }
            unavailableDays.insert(record.tool.rawValue + "|" + record.day)
        }
        let waiting = Set(writers.values.filter { $0.link == "waiting" }.map(\.id))
        func departed(_ device: String) -> Bool { devices[device] == nil || devices[device]?.unavailable == true }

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
                if input.reference.fingerprints[id] == nil { print.frozenReason = final == "frozen" ? carried.finalReason : nil }
                fingerprints[id] = print
                let dayKey = carried.tool.rawValue + "|" + carried.day
                let withdrawnRecord = carried.subject.map { withdrawn.contains($0) && carried.sources.contains("legacy_hour") }
                    ?? unavailableDays.contains(dayKey)
                if final == "unavailable" || withdrawnRecord {
                    day.final = "unavailable"
                    day.finalReason = "withdrawn"
                    day.micros = 0
                    day.tokens = 0
                    day.ledgerTokens = 0
                    day.unpricedTokens = 0
                    day.models = []
                    day.modelsTruncated = false
                    day.partial = true
                } else if print.writers.contains(where: { waiting.contains(String($0.split(separator: "@")[0])) }) {
                    day.final = "regenerate"
                    day.finalReason = "awaiting_link"
                } else if input.reference.fingerprints[id] != nil,
                          let reason = UsageProjection.regenerateReason(
                              stored: print, current: currentPrints[id] ?? UsageSummaryFingerprint(),
                              departed: departed) {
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
                var print = currentPrints[id] ?? UsageSummaryFingerprint()
                print.frozenReason = nil
                fingerprints[id] = print
                days.append(day)
            } else if var fresh = computed[id] {
                fresh.final = "frozen"
                fresh.finalReason = late ? "late" : nil
                var print = currentPrints[id] ?? UsageSummaryFingerprint()
                print.frozenReason = fresh.finalReason
                fingerprints[id] = print
                days.append(fresh)
            }
        }
    }
}

import Foundation

extension LegacyUsageForwarding {
    typealias Fact = UsageSummaryInput.LegacyFact
    typealias Gap = UsageSummaryInput.Gap
    typealias Hour = RemoteUsageLedger.ForwardingHour

    struct Difference: Sendable, Equatable {
        struct Count: Sendable, Equatable {
            var facts: Int64 = 0
            var tokens: Int128 = 0

            mutating func add(_ tokens: Int64) {
                facts += 1
                self.tokens += Int128(tokens)
            }
        }
        var ledger = Count()
        var afterHandoff = Count()
        var outOfBounds = Count()
        var contextSize = Count()
        var counted = Count()
        var forwarded: Int64 = 0
    }

    struct Scan: Sendable {
        var groups: [Hour: [Fact]] = [:]
        var excluded: [Int64: Int64] = [:]
        var newest: Int64?
        var oldest: Int64?
        var nextDue: Int64?
        var difference = Difference()

        init(snapshot: RemoteUsageLedger.ForwardingSnapshot, now: Int64, handoff: Int64?) {
            for raw in snapshot.facts {
                if raw.time > now {
                    nextDue = raw.time
                    break
                }
                oldest = oldest ?? raw.time
                newest = raw.time
                let hour = LegacyUsageForwarding.hour(raw.time)
                let group = Hour(tool: raw.tool, hour: hour)
                let valid = raw.time >= 0 && UsageSummaryInput.legacyTools.contains(raw.tool)
                    ? UsageSummaryInput.legacyFact(raw.wire, tool: raw.tool, hour: hour) : nil
                difference.ledger.add(raw.tokens)
                if let handoff, raw.time >= handoff {
                    difference.afterHandoff.add(raw.tokens)
                } else if valid == nil {
                    difference.outOfBounds.add(raw.tokens)
                } else if valid?.ex == "context_size" {
                    difference.contextSize.add(raw.tokens)
                } else {
                    difference.counted.add(raw.tokens)
                }
                if let valid {
                    groups[group, default: []].append(valid)
                    difference.forwarded += 1
                } else {
                    excluded[hour, default: 0] += 1
                }
            }
        }
    }

    static func hour(_ seconds: Int64) -> Int64 { seconds - ((seconds % 3600 + 3600) % 3600) }

    static func hourText(_ seconds: Int64) -> String {
        Date(timeIntervalSince1970: Double(seconds)).formatted(.iso8601.year().month().day()
            .time(includingFractionalSeconds: false).timeZone(separator: .omitted).timeSeparator(.colon))
    }

    static func parts(_ facts: [Fact], group: Hour, via: String, subject: String,
                      budget: Int) throws -> [SyncMutation] {
        let hour = hourText(group.hour)
        let prefix = "v1/\(subject)/\(group.tool)/\(hour.prefix(13))/"
        var parts: [SyncMutation] = []
        var chunk: [SyncJSON] = []
        var size = 512
        func finish() throws {
            guard !chunk.isEmpty else { return }
            let id = prefix + String(parts.count)
            let payload: SyncJSON = .object([
                "schema": .int(1), "kind": .string("usage_legacy_hour"), "id": .string(id),
                "subject": .string(subject), "via": .string(via), "tool": .string(group.tool),
                "hour": .string(hour), "facts": .array(chunk)
            ])
            guard try payload.encoded().count <= SyncUsagePublisher.partBudget,
                  UsageSummaryInput.legacyHour(payload) != nil else { throw SyncProtocolError("legacy_part") }
            parts.append(.init(identifier: id, payload: payload))
            chunk.removeAll(keepingCapacity: true)
            size = 512
        }
        for fact in facts.sorted(by: { $0.lid.utf8.lexicographicallyPrecedes($1.lid.utf8) }) {
            let bytes = try fact.json.encoded().count + 1
            if size + bytes > budget { try finish() }
            chunk.append(fact.json)
            size += bytes
        }
        try finish()
        return parts
    }

    static func ranges(_ hours: Set<Int64>, limit: Int = 16) -> [UsageSummaryInput.HourRange] {
        guard limit > 0 else { return [] }
        var result: [UsageSummaryInput.HourRange] = []
        for hour in hours.sorted() {
            if let last = result.last, last.to == hour || result.count == limit {
                result[result.count - 1].to = hour + 3600
            } else {
                result.append(.init(from: hour, to: hour + 3600))
            }
        }
        return result
    }

    static func gapsWhilePaused(_ prior: [Gap], from: Int64) -> [Gap] {
        let known = prior.filter { $0.reason != "storage_limit" }
        // If all slots are occupied, widen the open pause range to retain
        // every omitted known hour. Resume regenerates their original reasons.
        let start = min(from, known.dropFirst(15).compactMap(\.from).min() ?? from)
        return Array(known.prefix(15)) + [.init(from: start, to: nil, reason: "storage_limit")]
    }

    static func coverage(via: String, subject: String, state: String, first: Int64?, snapshot: Int64?,
                         imported: Int64?, frontier: Int64?, facts: [Fact], excluded: Int64,
                         gaps: [Gap], pending: [UsageSummaryInput.HourRange] = [], now: Int64) -> SyncJSON? {
        let times = facts.map(\.t)
        return coverage(via: via, subject: subject, state: state, first: first, snapshot: snapshot, imported: imported,
            frontier: frontier, evidence: .init(count: Int64(facts.count), first: times.min(), last: times.max(),
                                                 digest: UsageSummaryInput.factsDigest(facts)),
            excluded: excluded, gaps: gaps, pending: pending, now: now)
    }

    static func coverage(via: String, subject: String, state: String, first: Int64?, snapshot: Int64?,
                         imported: Int64?, frontier: Int64?, evidence: Evidence, excluded: Int64,
                         gaps: [Gap], pending: [UsageSummaryInput.HourRange] = [], now: Int64) -> SyncJSON? {
        let wire: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_legacy_coverage"), "id": .string("v1cov/\(subject)"),
            "subject": .string(subject), "via": .string(via), "state": .string(state),
            "first_sequence": first.map(SyncJSON.int) ?? .null,
            "snapshot_sequence": snapshot.map(SyncJSON.int) ?? .null,
            "imported_through": imported.map(SyncJSON.int) ?? .null,
            "forwarded_through": frontier.map { .string(hourText($0)) } ?? .null,
            "first_t": evidence.first.map(SyncJSON.int) ?? .null, "last_t": evidence.last.map(SyncJSON.int) ?? .null,
            "fact_count": .int(evidence.count), "facts_digest": .string(evidence.digest),
            "excluded": .object(["out_of_bounds": .int(excluded)]),
            "pending": .array(pending.map { .object(["from": .int($0.from), "to": .int($0.to)]) }),
            "gaps": .array(gaps.map {
                .object(["from": $0.from.map(SyncJSON.int) ?? .null, "to": $0.to.map(SyncJSON.int) ?? .null,
                         "reason": .string($0.reason)])
            }),
            "updated_at": .int(now)
        ])
        return UsageSummaryInput.coverage(wire) == nil ? nil : wire
    }
}

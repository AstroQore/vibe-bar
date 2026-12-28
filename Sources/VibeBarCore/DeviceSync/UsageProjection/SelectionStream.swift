import Foundation

/// Each batch owns complete portable IDs across *all* owners and dates.
/// Anonymous events need no grouping. SQLite supplies native_id order;
/// array-backed callers bucket offsets, never copies of the entire input.
struct SelectionStream: Sendable {
    typealias Event = UsageSummaryInput.Event
    var legacyReader: UsageAuthorityFactReader? = nil
    let scan: @Sendable (([Event]) throws -> Void) throws -> Void

    static func arrays(_ input: UsageSummaryInput) -> Self {
        Self { consume in
            let sources = input.full.mapValues(\.events).merging(input.writerEvents) { full, _ in full }
            var buckets = Array(repeating: [EventOffset](), count: 512)
            let arrays = Array(sources)
            for (source, pair) in arrays.enumerated() {
                for (i, event) in pair.value.enumerated() {
                    if i % 1024 == 0 { try Task.checkCancellation() }
                    let bucket = (event.nativeID?.hashValue ?? i) & 511
                    buckets[bucket].append(EventOffset(source: source, index: i))
                }
            }
            for bucket in buckets where !bucket.isEmpty {
                try Task.checkCancellation()
                try consume(bucket.map {
                    let pair = arrays[$0.source]
                    var event = pair.value[$0.index]
                    event.owner = pair.key
                    return event
                })
            }
        }
    }

    private struct EventOffset {
        let source: Int
        let index: Int
    }
}

extension UsageProjectionContext {
    /// Deductions are additive by device/tool/day/model. Clamp only once,
    /// after merging every batch. Account remainders also run once.
    func mergeLosses(_ batch: Axis, into axis: inout Axis) {
        for (key, delta) in batch.losses {
            var loss = axis.losses.removeValue(forKey: key) ?? Loss()
            loss.tokens = sum(loss.tokens, delta.tokens, key)
            loss.micros = sum(loss.micros, delta.micros, key)
            for (model, amount) in delta.models {
                let old = loss.models[model] ?? (0, 0)
                loss.models[model] = (sum(old.tokens, amount.tokens, key), sum(old.micros, amount.micros, key))
            }
            axis.losses[key] = loss
        }
    }
}

/// Reusable day rows are captured before applying the moving retention
/// boundary. Reuse requires the same pricing and independent UTC writers.
struct SelectionPrefix: Sendable {
    let generation: String
    let subjects: Set<String>
    let pricing: UsageSummaryInput.Pricing
    let days: [UsageSummaryDay]

    static func eligible(_ input: UsageSummaryInput, subjects: Set<String>) -> Bool {
        guard input.legacyFeeds.isEmpty, input.trusted.isEmpty, !subjects.isEmpty else { return false }
        let plans = SyncUsageSummary.resolve(input).writers
        guard plans.values.allSatisfy({ plan in
            !subjects.contains(plan.subject) || (plan.id == plan.subject && !plan.held &&
                plan.lower == nil && plan.zone == "UTC" && plan.handoffs.isEmpty)
        }), subjects.allSatisfy({ plans[$0]?.subject == $0 }) else { return false }
        let writers = input.devices.filter {
            $0.kind == .writer && !$0.unavailable && !$0.revoked && $0.deviceHeadVerified &&
                $0.marker == nil && $0.timeZone == "UTC"
        }
        return subjects.isSubset(of: Set(writers.map(\.id)))
    }
}

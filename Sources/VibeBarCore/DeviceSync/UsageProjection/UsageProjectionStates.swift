import Foundation

extension UsageProjectionContext {
    /// Day ranges from a set of labels: merge adjacent days, then, past
    /// `cap` entries, widen the last one over the rest (§ 4.9's rule).
    static func ranges(_ labels: [String], cap: Int) -> [UsageSummaryState.DayRange] {
        var result: [UsageSummaryState.DayRange] = []
        for label in labels.sorted(by: less) {
            if let last = result.last, shift(last.last, by: 1) == label {
                result[result.count - 1].last = label
            } else {
                result.append(.init(first: label, last: label))
            }
        }
        if result.count > cap {
            let tail = result[(cap - 1)...]
            result = Array(result.prefix(cap - 1)) + [.init(first: tail.first!.first, last: tail.last!.last)]
        }
        return result
    }

    /// § 6 step 13.
    func buildStates() {
        guard isGroup else { return }
        let linkOrder = ["conflict", "confirm_again", "needs_recovery", "waiting", "bound", "rejected", "own"]
        for id in legacy.keys.sorted(by: Self.less) {
            guard let subject = legacy[id] else { continue }
            let via = subject.via
            let plans = writers.values.filter { $0.via != nil && $0.via == via }
            var link = "none"
            var involved: [String] = []
            let state = via.flatMap { vias[$0] }
            if let state, state.conflict {
                link = "conflict"
                involved = Array(state.involved.union(plans.filter { $0.link == "conflict" }.map(\.id)))
            } else {
                for candidate in linkOrder {
                    let matching = plans.filter { $0.link == candidate }.map(\.id)
                    if !matching.isEmpty {
                        link = candidate
                        involved = matching
                        break
                    }
                }
            }
            let marks = partialLabels(subject)
            let open = marks.open
            let closed = marks.all.filter { label in open.map { Self.less(label, $0) } ?? true }
            let bound = plans.contains { $0.link == "bound" }
            // Keep the adopted pin while sharing is paused, so the next
            // publication still cannot adopt a different revision 1.
            let pinned = subject.paused ? input.reference.states.first { $0.subject == id }?.revision : nil
            states.append(UsageSummaryState(
                subject: id,
                revision: subject.revision.map { .init(number: $0.revision, digest: $0.digest) } ?? pinned,
                // § 4.11: null when the subject contributes nothing.
                timeZone: subject.sharing && contributing.contains(id) ? subject.zone : nil,
                handoffs: Array((state?.applied ?? []).sorted(by: Self.less).prefix(16)),
                history: subject.history, historyReason: subject.historyReason,
                earlierMissing: subject.earlierMissing, link: link,
                writers: Array(involved.sorted(by: Self.less).prefix(8)),
                partialFrom: open, gaps: Self.ranges(Array(closed), cap: 16),
                requestDetail: bound && subject.sharing ? "partial" : "none",
                forwardedThrough: subject.sharing ? subject.forwardedThrough : nil))
        }
        for id in writers.keys.sorted(by: Self.less) {
            guard let plan = writers[id] else { continue }
            let own = !plan.held && plan.subject == id
            states.append(UsageSummaryState(
                subject: id,
                revision: writerRevisions[id].map { .init(number: $0.revision, digest: $0.digest) },
                timeZone: own ? plan.zone : nil,
                handoffs: Array(plan.handoffs.sorted(by: Self.less).prefix(16)),
                link: plan.link, writers: [id], requestDetail: "full"))
        }
        states.sort { Self.less($0.id, $1.id) }
        days.sort { Self.less($0.id, $1.id) }
    }
}

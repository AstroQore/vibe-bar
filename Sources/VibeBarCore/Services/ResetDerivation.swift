import Foundation

/// One successful percentage observation. The sampling clock is the acceptance
/// clock. Keep the provider query clock separately for usage attribution.
struct ResetReading: Codable, Equatable, Sendable {
    let id: UUID
    let account: String
    let tool: ToolType
    let bucket: String
    let at: Date
    let queried: Date
    let used: Double
    let deadline: Date?
    let seconds: Int?
    let notStarted: Bool
    let rolling: Bool
    var plan: String? = nil

    var key: SubscriptionHistoryKey { .init(accountId: account, bucketId: bucket) }
    var idle: Bool {
        if notStarted { return true }
        guard used <= 0.5, let deadline, let seconds else { return false }
        return abs(deadline.timeIntervalSince(at) - Double(seconds)) < 120
    }

    func open(_ end: Date) -> SubscriptionWindowSample {
        .init(accountId: account, tool: tool, bucketId: bucket, windowEnd: end,
              windowStart: seconds.map { end.addingTimeInterval(-Double($0)) },
              rawWindowSeconds: seconds, peakUsedPercent: used, lastUsedPercent: used,
              firstSeenAt: at, lastSeenAt: at)
    }
}

extension SubscriptionHistoryStore {
    // Initial replay horizon. Calibrate against offline traces before tuning.
    static let replayWindow: TimeInterval = 72 * 3600
    static let maximumPollGap: TimeInterval = 15 * 60

    /// Input is one lane in acceptance order, with unique reading IDs.
    /// Only the prefix summary is retained at compaction. All lookahead,
    /// including the losing side of an alternating run, is local to this call.
    static func derive(seed: SubscriptionWindowSample?, readings: [ResetReading],
                       receipts: [ResetCreditEvent], previous: Date? = nil) -> [SubscriptionWindowSample] {
        var current = seed
        var result: [SubscriptionWindowSample] = []
        var credits = receipts.sorted { ($0.occurredAt, $0.id) < ($1.occurredAt, $1.id) }
        var excluded = Set<Int>()
        var prior = previous
        for (i, r) in readings.enumerated() where !r.rolling && !excluded.contains(i) {
            guard var old = current else {
                if let end = r.deadline { current = r.open(end) }
                continue
            }
            guard r.at > old.lastSeenAt else { continue }
            let moved = r.deadline != nil && !deadlinesMatch(old.windowEnd, r.deadline)
            let expired = r.at >= old.windowEnd && (moved || r.deadline == nil)
                && old.peakUsedPercent > idle
            let drop = old.lastUsedPercent - r.used
            let material = isMaterialRefill(tool: r.tool, previous: old.lastUsedPercent,
                                             peak: old.peakUsedPercent, current: r.used)
            var details = QuotaResetDetails(previousResetAt: old.windowEnd, nextResetAt: r.deadline,
                previousUsedPercent: old.lastUsedPercent, nextUsedPercent: r.used,
                observedAfter: old.lastSeenAt, observedBefore: r.at, plan: r.plan)
            if r.queried >= old.lastSeenAt && r.queried < r.at { details.observedReadingAt = r.queried }
            var credit: ResetCreditEvent?
            if drop > 0 && !credits.isEmpty && !expired {
                var probe = old
                probe.completedAt = r.at
                probe.resetKind = .earlyUnclear
                probe.resetDetails = details
                probe.resetConfirmedAt = r.at
                credit = creditMatch(for: probe, events: credits)
            }
            // A weak drop cannot satisfy #585 even with a changed clock.
            // Hold a single large clock edit with a simultaneous small
            // decrease until the next read disambiguates the CLI snapshot.
            if !expired && credit == nil && !material && drop > 0 && r.tool == .antigravity,
               let end = r.deadline, end.timeIntervalSince(old.windowEnd) > 1800,
               i == readings.count - 1 {
                old.estimatePaused = true
                current = old
                continue
            }
            let significant = material && (moved || r.deadline == nil || r.tool == .antigravity)
            if expired || credit != nil || significant {
                let proof = evidence(readings, from: i, old: old, scheduled: expired)
                if proof.reverted {
                    // A→B→A. Keep the precursor intact for a later real drop.
                    continue
                }
                if !expired && proof.crossedAgain { continue }
                if expired || (proof.second != nil && (proof.newAnchor != nil || credit != nil)) {
                    excluded.formUnion(proof.conflicts)
                    let boundary = expired ? old.windowEnd : r.at
                    details.nextResetAt = r.deadline ?? proof.newAnchor
                    let end = proof.newAnchor ?? r.deadline ?? old.windowEnd
                    let gap = old.rawWindowSeconds.map {
                        r.at.timeIntervalSince(old.windowEnd) >= Double($0)
                    } ?? proof.crossedAgain
                    let alertEnd = old.alertDeadline ?? old.windowEnd
                    close(&old, details: details, at: boundary,
                          reason: expired ? .scheduledReset : .refillDetected, credit: credit,
                          confirmedAt: gap ? nil : proof.stable)
                    old.derivedAt = r.at
                    old.hasObservationGap = gap ? true : nil
                    old.resetConfidence = gap || proof.stable == nil ? .tentative : .stable
                    old.intervalSeconds = gap ? nil : prior.map { boundary.timeIntervalSince($0) }
                    old.alertDeadline = nil
                    old.estimatePaused = nil
                    for j in proof.conflicts {
                        old.peakUsedPercent = max(old.peakUsedPercent, readings[j].used)
                    }
                    result.append(old)
                    prior = boundary
                    if let credit { credits.removeAll { $0.id == credit.id } }
                    var next = r.open(end)
                    if !old.isStableCycle { next.alertDeadline = alertEnd }
                    next.estimatePaused = gap || proof.second == nil ? true : nil
                    current = next
                    continue
                }
                // Single unsupported drop. The next evaluation starts from
                // the original inputs. Never use the previous baseline here.
                old.estimatePaused = true
                current = old
                continue
            }
            // A material fall on the same clock, without a receipt, gives
            // no defensible starting value for a whole-window projection.
            // A late receipt will replay this exact pair.
            if material && !moved { old.estimatePaused = true }
            if moved, let end = r.deadline {
                anchor(&old, to: end, seconds: r.seconds)
            }
            old.rawWindowSeconds = r.seconds ?? old.rawWindowSeconds
            accumulate(r.used, now: r.at, in: &old)
            current = old
        }
        if let current { result.append(current) }
        return result
    }

    private struct Evidence {
        var newAnchor: Date?
        var conflicts: [Int] = []
        var second: Date?
        var stable: Date?
        var reverted = false
        var crossedAgain = false
    }

    /// Compare against the first anchor, never against the last jittered
    /// timestamp. Idle slides and missing clocks do not vote for the old side.
    private static func evidence(_ rows: [ResetReading], from i: Int, old: SubscriptionWindowSample,
                                 scheduled: Bool) -> Evidence {
        let first = rows[i]
        var proof = Evidence(newAnchor: first.deadline)
        var since = first.at
        var last = first.at
        var oldRun = 0
        var same = deadlinesMatch(old.windowEnd, first.deadline)
        for j in rows.indices.dropFirst(i + 1) {
            let r = rows[j]
            if r.rolling { continue }
            let returned = !r.idle && r.deadline != nil &&
                deadlinesMatch(old.windowEnd, r.deadline) &&
                (!same || (abs(r.used - old.lastUsedPercent) < abs(r.used - first.used) &&
                    rows[(j + 1)...].prefix { $0.at.timeIntervalSince(r.at) <= rollbackGrace }
                        .contains { abs($0.used - first.used) < abs($0.used - old.lastUsedPercent) }))
            if returned {
                proof.conflicts.append(j)
                if scheduled { since = r.at; last = r.at; continue }
                oldRun += 1
                proof.reverted = oldRun >= 2 || proof.second == nil
                since = r.at
                last = r.at
                if r.at.timeIntervalSince(first.at) > rollbackGrace { break }
                continue
            }
            if !scheduled && first.deadline == nil && r.at >= old.windowEnd && proof.second == nil {
                proof.crossedAgain = true
                break
            }
            if let end = proof.newAnchor, r.at >= end, !deadlinesMatch(end, r.deadline) {
                proof.crossedAgain = proof.second == nil
                break
            }
            if oldRun > 0 {
                if r.at.timeIntervalSince(last) > rollbackGrace && proof.reverted { break }
                since = r.at
                oldRun = 0
                proof.reverted = false
            }
            if proof.newAnchor == nil, let d = r.deadline {
                proof.newAnchor = d
                same = deadlinesMatch(old.windowEnd, d)
                if same && !scheduled && first.deadline == nil { proof.reverted = true; break }
            }
            if r.at.timeIntervalSince(last) > maximumPollGap { since = r.at }
            last = r.at
            if r.at.timeIntervalSince(first.at) >= confirmationDelay, proof.second == nil {
                proof.second = r.at
            }
            if r.at.timeIntervalSince(since) >= rollbackGrace, proof.second != nil {
                proof.stable = r.at
                break
            }
        }
        return proof
    }
}

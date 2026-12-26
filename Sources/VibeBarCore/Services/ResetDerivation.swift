import Foundation

/// One successful percentage observation. The sampling clock is the acceptance
/// clock. Keep the provider query clock separately for usage attribution.
struct ResetReading: Codable, Equatable, Sendable {
    let id: UUID
    let account: String
    let tool: ToolType
    let bucket: String
    var at: Date
    let queried: Date
    let used: Double
    let deadline: Date?
    let seconds: Int?
    let notStarted: Bool
    let rolling: Bool
    var plan: String? = nil
    var pollSeconds: Int? = nil
    var clockCorrected: Bool? = nil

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
        projection(seed: seed, readings: readings, receipts: receipts, previous: previous).cycles
    }

    static func projection(seed: SubscriptionWindowSample?, readings: [ResetReading],
                           receipts: [ResetCreditEvent], previous: Date?)
        -> (cycles: [SubscriptionWindowSample], pendingGap: Bool) {
        var current = seed
        var result: [SubscriptionWindowSample] = []
        var credits = receipts.sorted { ($0.occurredAt, $0.id) < ($1.occurredAt, $1.id) }
        var excluded = Set<Int>()
        var prior = previous
        var missedCandidate = false
        for (i, r) in readings.enumerated() where !r.rolling && !excluded.contains(i) {
            guard var old = current else {
                if let end = r.deadline { current = r.open(end) }
                continue
            }
            guard r.at > old.lastSeenAt else { continue }
            if old.awaitingAnchor == true {
                if let end = r.deadline {
                    anchor(&old, to: end, seconds: r.seconds)
                    old.awaitingAnchor = nil
                    if let start = old.windowStart, abs(r.at.timeIntervalSince(start)) <= maximumPollGap {
                        old.estimatePaused = nil
                    }
                }
                accumulate(r.used, now: r.at, in: &old)
                current = old
                continue
            }
            let moved = r.deadline != nil && !deadlinesMatch(old.windowEnd, r.deadline)
            let drop = old.lastUsedPercent - r.used
            let material = isMaterialRefill(tool: r.tool, previous: old.lastUsedPercent,
                                             peak: old.peakUsedPercent, current: r.used)
            let advanced = moved && (r.deadline ?? old.windowEnd) > old.windowEnd
            let due = r.at >= old.windowEnd || (advanced && material && deadlinesMatch(r.at, old.windowEnd))
            let expired = due && (advanced || r.deadline == nil) && old.peakUsedPercent > idle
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
                let proof = evidence(readings, from: i, old: old, scheduled: expired,
                                     credit: credit, receipts: credits)
                if proof.reverted {
                    // Revoke the entire empty run, even after the initial
                    // stability delay. Reprocessing its suffix would split it again.
                    if let end = proof.discardUntil { excluded.formUnion(i..<end) }
                    continue
                }
                if !expired && proof.crossedAgain && credit == nil {
                    missedCandidate = true
                    continue
                }
                let empty = r.deadline == nil && r.used <= idle && proof.stable != nil
                if expired || credit != nil || (proof.second != nil && (proof.newAnchor != nil || empty)) {
                    excluded.formUnion(proof.conflicts)
                    let boundary = r.at
                    details.nextResetAt = proof.newAnchor ?? r.deadline
                    let end = proof.newAnchor ?? r.deadline ?? r.at
                    let gap = missedCandidate || (old.rawWindowSeconds.map {
                        r.at.timeIntervalSince(old.windowEnd) >= Double($0)
                    } ?? proof.crossedAgain)
                    missedCandidate = false
                    let confirmation = expired || credit != nil ? r.at : proof.stable
                    close(&old, details: details, at: boundary,
                          reason: expired ? .scheduledReset : .refillDetected, credit: credit,
                          confirmedAt: gap ? nil : confirmation)
                    old.derivedAt = r.at
                    old.hasObservationGap = gap ? true : nil
                    old.resetConfidence = gap || confirmation == nil ? .tentative : .stable
                    old.intervalSeconds = gap ? nil : prior.map { boundary.timeIntervalSince($0) }
                    old.alertDeadline = nil
                    old.estimatePaused = nil
                    let preClosePeak = old.peakUsedPercent
                    for j in proof.conflicts {
                        old.peakUsedPercent = max(old.peakUsedPercent, readings[j].used)
                    }
                    if old.peakUsedPercent > preClosePeak {
                        old.peakBeforeConflicts = preClosePeak
                    }
                    result.append(old)
                    prior = boundary
                    if let credit { credits.removeAll { $0.id == credit.id } }
                    var next = r.open(end)
                    // Lookahead can establish the eventual deadline, but the
                    // start is observed at first use, not at the idle wake.
                    if r.deadline == nil {
                        next.awaitingAnchor = true
                        next.windowStart = nil
                    }
                    let nearStart = next.windowStart.map { abs(r.at.timeIntervalSince($0)) <= maximumPollGap } ?? false
                    next.estimatePaused = gap && !nearStart ? true : nil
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
            if material && !moved && drop > 1 { old.estimatePaused = true }
            if moved, let end = r.deadline {
                anchor(&old, to: end, seconds: r.seconds)
            }
            old.rawWindowSeconds = r.seconds ?? old.rawWindowSeconds
            accumulate(r.used, now: r.at, in: &old)
            current = old
        }
        if let current { result.append(current) }
        return (result, missedCandidate)
    }

    private struct Evidence {
        var newAnchor: Date?
        var conflicts: [Int] = []
        var second: Date?
        var stable: Date?
        var discardUntil: Int?
        var reverted = false
        var crossedAgain = false
    }

    /// Inspect one contiguous visit to the old usage band. Even several
    /// polls in the band can be part of a climb straight through it.
    private static func sustainedReturn(_ rows: [ResetReading], from start: Int,
                                        old: SubscriptionWindowSample, through cutoff: Date) -> Bool {
        let tolerance = oldUsageTolerance(old.lastUsedPercent)
        var last = rows[start]
        for row in rows.dropFirst(start + 1) where !row.rolling {
            guard row.at <= cutoff, deadlinesMatch(old.windowEnd, row.deadline) else { break }
            // An upward exit ends a pass-through even if capacity jitter
            // briefly lowered usage inside the band. A later visit votes anew.
            if row.used > old.lastUsedPercent + tolerance { return false }
            guard abs(row.used - old.lastUsedPercent) <= tolerance else { break }
            last = row
        }
        return last.at.timeIntervalSince(rows[start].at) >= confirmationDelay
    }

    /// Compare against the first anchor, never against the last jittered
    /// timestamp. Idle slides and missing clocks do not vote for the old side.
    private static func evidence(_ rows: [ResetReading], from i: Int, old: SubscriptionWindowSample,
                                 scheduled: Bool, credit: ResetCreditEvent?,
                                 receipts: [ResetCreditEvent]) -> Evidence {
        let first = rows[i]
        var proof = Evidence(newAnchor: first.deadline)
        var since = first.at
        var last = first.at
        var oldRun = 0
        var same = deadlinesMatch(old.windowEnd, first.deadline)
        let undatedEmpty = first.deadline == nil && first.used <= idle && !scheduled && credit == nil
        var checkDip = same && first.tool == .antigravity && !scheduled && credit == nil
        // Allow a stabilization window plus one grace period for slow polls.
        // Bound every lookahead from the dip itself, well before replayWindow.
        let dipCutoff = first.at.addingTimeInterval(2 * rollbackGrace)
        var inOldBand = false
        var reused = false
        var staleThrough = i
        for j in rows.indices.dropFirst(i + 1) {
            let r = rows[j]
            if r.rolling || j <= staleThrough { continue }
            let originalClock = deadlinesMatch(old.windowEnd, r.deadline)
            if checkDip && (!originalClock || r.at > dipCutoff) {
                if proof.stable != nil { break }
                checkDip = false
            }
            if checkDip {
                // Fast reuse can cross the midpoint in a single poll. Outside
                // the old tolerance, require a plateau on the old side.
                let distance = abs(r.used - old.lastUsedPercent)
                let nearOld = distance <= oldUsageTolerance(old.lastUsedPercent)
                let entering = nearOld && !inOldBand
                inOldBand = nearOld
                if !nearOld && r.used > first.used + idle { reused = true }
                let plateau = j <= i + 2 && !nearOld && distance <= abs(r.used - first.used) && j + 1 < rows.count
                    && rows[j + 1].at <= dipCutoff && !rows[j + 1].rolling
                    && deadlinesMatch(old.windowEnd, rows[j + 1].deadline)
                    && rows[j + 1].used <= r.used && r.used - rows[j + 1].used <= idle
                // An immediate snap back without reuse is still a transient
                // dip. After reuse, passing through the old band is harmless.
                let snapBack = nearOld && !reused && j <= i + 2
                if snapBack || plateau || (entering && sustainedReturn(rows, from: j, old: old, through: dipCutoff)) {
                    // A delayed clock change can corroborate the first dip.
                    // Group intervening returns only when a new anchor follows.
                    let next = rows[(j + 1)...].prefix {
                        $0.at.timeIntervalSince(first.at) <= rollbackGrace
                    }.firstIndex { !deadlinesMatch(old.windowEnd, $0.deadline) }
                    guard let next, let end = rows[next].deadline,
                          abs(rows[next].used - first.used) <= idle else {
                        proof.reverted = true
                        break
                    }
                    proof.newAnchor = end
                    proof.conflicts.append(contentsOf: j..<next)
                    staleThrough = next - 1
                    same = false
                    checkDip = false
                    continue
                }
                // Keep the original confirmation time while checking for a timely return.
                if proof.stable != nil { continue }
            }
            // A run of cached pre-redemption values can be bracketed by
            // increasing usage. A second receipt or a new clock ends the run.
            if same, credit != nil, originalClock, abs(r.used - old.lastUsedPercent) <= idle,
               r.at.timeIntervalSince(first.at) <= rollbackGrace {
                var k = j + 1
                while k < rows.count, deadlinesMatch(old.windowEnd, rows[k].deadline),
                      abs(rows[k].used - old.lastUsedPercent) <= idle { k += 1 }
                if k < rows.count, deadlinesMatch(old.windowEnd, rows[k].deadline),
                   rows[k].at.timeIntervalSince(first.at) <= rollbackGrace,
                   rows[k].used >= rows[j-1].used - idle,
                   isMaterialRefill(tool: r.tool, previous: r.used, peak: r.used, current: rows[k].used),
                   !receipts.contains(where: { $0.id != credit?.id && $0.occurredAt > rows[k-1].at &&
                       $0.occurredAt <= rows[k].at && ($0.clears?.contains(r.bucket) ?? true) }) {
                    proof.conflicts.append(contentsOf: j..<k)
                    staleThrough = k - 1
                    continue
                }
            }
            if undatedEmpty && proof.newAnchor == nil && r.deadline != nil {
                if originalClock && !r.idle {
                    if j + 1 < rows.count, deadlinesMatch(old.windowEnd, rows[j + 1].deadline),
                       !rows[j + 1].idle, rows[j + 1].used >= old.lastUsedPercent - oldUsageTolerance(old.lastUsedPercent),
                       r.used >= old.lastUsedPercent - oldUsageTolerance(old.lastUsedPercent) {
                        proof.reverted = true
                        proof.discardUntil = j
                        break
                    }
                    proof.conflicts.append(j)
                    continue
                }
                if j+1 < rows.count, rows[j+1].deadline == nil, rows[j+1].used <= idle {
                    proof.conflicts.append(j)
                    continue
                }
            }
            let returned = !same && !r.idle && r.deadline != nil && originalClock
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
            let continuingEmpty = first.used <= idle && r.used <= idle && r.deadline == nil &&
                r.at.timeIntervalSince(last) <= max(maximumPollGap, 2 * TimeInterval(r.pollSeconds ?? 300))
            if !scheduled && first.deadline == nil && r.at >= old.windowEnd &&
                proof.second == nil && !continuingEmpty {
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
            let gapLimit = max(maximumPollGap, 2 * TimeInterval(r.pollSeconds ?? 300))
            if r.at.timeIntervalSince(last) > gapLimit { since = r.at }
            last = r.at
            if r.at.timeIntervalSince(first.at) >= confirmationDelay, proof.second == nil {
                proof.second = r.at
            }
            if r.at.timeIntervalSince(since) >= rollbackGrace, proof.second != nil {
                proof.stable = proof.stable ?? r.at
                if !checkDip && (!undatedEmpty || proof.newAnchor != nil) { break }
            }
        }
        return proof
    }
}

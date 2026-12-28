import Foundation

enum UsageRefreshPolicy {
    // Progress, gaps and partial dates affect the next calculation,
    // not the right to display the last authorized result.
    static func sameAuthority(_ lhs: [UsageSummaryState], _ rhs: [UsageSummaryState]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs.sorted { $0.subject < $1.subject }, rhs.sorted { $0.subject < $1.subject }).allSatisfy { a, b in
            a.subject == b.subject && a.revision == b.revision && a.timeZone == b.timeZone &&
                a.handoffs == b.handoffs && a.link == b.link && a.writers == b.writers &&
                a.legacyVia == b.legacyVia && a.grant == b.grant && a.bindings == b.bindings &&
                a.requestDetail == b.requestDetail && (a.history == "withdrawn") == (b.history == "withdrawn") &&
                (a.historyReason == "sharing_paused") == (b.historyReason == "sharing_paused")
        }
    }

    // 1 part work to 19 parts rest, capped so long legacy scans do
    // not suppress an active page indefinitely.
    static let maximumRest = Duration.seconds(600)
    static func rest(after elapsed: Duration) -> Duration {
        min(maximumRest, max(.seconds(1), elapsed * 19))
    }
}

extension AdoptedUsage.SelectionInput {
    /// Numeric deltas may reuse a visible result. Fail closed on any
    /// change to the authorization or writer attribution plan.
    func canCarry(_ old: Self) -> Bool {
        sameAuthority(as: old) && input.pricing == old.input.pricing && excludingEarly == old.excludingEarly &&
            input.now >= old.input.now && input.now < old.cache.clock.withLock { $0.nextChange }
    }

    func sameAuthority(as old: Self) -> Bool {
        guard mark.roster == old.mark.roster, local.devices == old.local.devices,
              input.closedGrants == old.input.closedGrants,
              input.subjects == old.input.subjects, input.handoffs == old.input.handoffs,
              input.validClaims == old.input.validClaims,
              input.unavailableSummaryOwners == old.input.unavailableSummaryOwners,
              input.consents.map(\.digest) == old.input.consents.map(\.digest),
              input.bindingReceipts.map(\.digest) == old.input.bindingReceipts.map(\.digest),
              UsageRefreshPolicy.sameAuthority(input.reference.states, old.input.reference.states)
        else { return false }
        return input.devices.map(\.id) == old.input.devices.map(\.id)
            && input.devices.map(\.unavailable) == old.input.devices.map(\.unavailable)
            && input.devices.map(\.revoked) == old.input.devices.map(\.revoked)
            && input.devices.map(\.marker) == old.input.devices.map(\.marker)
            && input.devices.map(\.timeZone) == old.input.devices.map(\.timeZone)
    }
}


/// Track an uncovered input, never the age of an idle manifest.
struct UsageFollowPolicy {
    struct Decision {
        let basis: SharedUsageState.Basis
        let reason: SharedUsageState.FallbackReason?
        let behind: Bool
    }

    static let grace = UsageRefreshPolicy.maximumRest * 2
    static let stable = Duration.seconds(60)
    private struct Gap {
        let covered: Int64
        let since: Duration
    }
    private var member: String?
    private var gaps: [String: Gap] = [:]
    private var firstCovered: Duration?
    private var fallback: SharedUsageState.FallbackReason?

    // Each outstanding input has its own progress clock. A busy but healthy
    // owner cannot hide an unrelated stalled one.
    mutating func evaluate(device: String, following: Bool, now: Duration?, lag: [String: Int64],
                           status: SyncUsageSummary.ReadResult.Status?, accepted: Bool) -> Decision {
        if member != device || !following {
            self = Self()
            member = device
        }
        guard following else {
            let shared = accepted || status == .recoveryRequired
            return .init(basis: shared ? .shared : .local, reason: nil, behind: !lag.isEmpty)
        }
        if !accepted || status == .waitingForEvidence || status == .recoveryRequired ||
            status == .authorityConflict || status == .unsupportedVersion || status == .stopped {
            fallback = status == .recoveryRequired ? .recoveryRequired : .missingEvidence
            firstCovered = nil
            gaps.removeAll()
        } else if let now {
            let old = gaps
            gaps = [:]
            for (owner, covered) in lag {
                if let gap = old[owner], covered <= gap.covered, now >= gap.since {
                    gaps[owner] = gap
                } else {
                    gaps[owner] = Gap(covered: covered, since: now)
                }
            }
            if gaps.values.contains(where: { now - $0.since >= Self.grace }) {
                fallback = .newerUsage
                firstCovered = nil
            } else if fallback != nil {
                // A new gap during the stability window cancels recovery.
                // Progress on every previously stalled input also qualifies.
                if lag.keys.contains(where: { old[$0] == nil }) {
                    firstCovered = nil
                } else if lag.isEmpty || old.allSatisfy({ gaps[$0.key]?.since != $0.value.since }) {
                    firstCovered = min(firstCovered ?? now, now)
                }
                if let firstCovered, now - firstCovered >= Self.stable {
                    fallback = nil
                    self.firstCovered = nil
                }
            }
        }
        return .init(basis: fallback == nil ? .shared : .local, reason: fallback, behind: !lag.isEmpty)
    }
}

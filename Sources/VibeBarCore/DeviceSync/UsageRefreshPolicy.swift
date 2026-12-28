import Foundation

enum UsageRefreshPolicy {
    // 1 part work to 19 parts rest, capped so long legacy scans do
    // not suppress an active page indefinitely.
    static func rest(after elapsed: Duration) -> Duration {
        min(.seconds(600), max(.seconds(1), elapsed * 19))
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
              input.reference.states == old.input.reference.states
        else { return false }
        return input.devices.map(\.id) == old.input.devices.map(\.id)
            && input.devices.map(\.unavailable) == old.input.devices.map(\.unavailable)
            && input.devices.map(\.revoked) == old.input.devices.map(\.revoked)
            && input.devices.map(\.marker) == old.input.devices.map(\.marker)
            && input.devices.map(\.timeZone) == old.input.devices.map(\.timeZone)
    }
}

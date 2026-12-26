import Foundation

#if DEBUG
/// A bounded report over a complete snapshot. Do not truncate input before
/// electing winners or a request spanning the window could change owners.
struct UsageComparison: Sendable {
    let loaded: Int
    let differentDays: [String]
    let differentStates: [String]
    let differentFingerprints: [String]
    let differentBoundary: Bool
    let differentExpiredDays: Bool
    let differentScopeSnapshots: Bool

    static func compare(_ input: UsageSummaryInput, published: UsageProjectionResult,
                        window: ClosedRange<String>) throws -> Self {
        guard input.pricing.revision == PricingResolver.activeRevision else { throw UsageProjectionFailure.pricingMismatch }
        let expected = UsageReconciler.reconcile(input)
        guard input.pricing.revision == PricingResolver.activeRevision else { throw UsageProjectionFailure.pricingMismatch }
        func differences<T: Equatable>(_ left: [String: T], _ right: [String: T]) -> [String] {
            Set(left.keys).union(right.keys).filter { left[$0] != right[$0] }.sorted()
        }
        func days(_ list: [UsageSummaryDay]) -> [String: UsageSummaryDay] {
            Dictionary(uniqueKeysWithValues: list.filter { window.contains($0.day) }.map { ($0.id, $0) })
        }
        func states(_ list: [UsageSummaryState]) -> [String: UsageSummaryState] {
            Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        }
        let full = input.full.values.reduce(0) { $0 + $1.events.count + $1.costDays.count + $1.tokenDays.count }
        let writers = input.writerEvents.values.reduce(0) { $0 + $1.count }
        let legacy = input.legacyFeeds.reduce(0) { $0 + $1.facts.count }
        let fingerprints = differences(expected.fingerprints, published.fingerprints).filter {
            guard let label = $0.split(separator: "/").last else { return false }
            return window.contains(String(label))
        }
        return Self(loaded: full + writers + legacy, differentDays: differences(days(expected.days), days(published.days)),
                    differentStates: differences(states(expected.states), states(published.states)),
                    differentFingerprints: fingerprints,
                    differentBoundary: expected.unrecoverableThrough != published.unrecoverableThrough,
                    differentExpiredDays: expected.expiredDays != published.expiredDays,
                    differentScopeSnapshots: expected.scopeSnapshots != published.scopeSnapshots)
    }
}
#endif

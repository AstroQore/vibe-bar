import Foundation

/// How a card draws a quota reading once its age is known.
///
/// A percentage keeps its status colour only while it describes the account
/// now. Past the stale threshold the same number is history: it stays
/// readable, with every status colour drained and the row pulled back.
public struct QuotaReadingAppearance: Equatable, Sendable {
    public let isStale: Bool
    /// 1 keeps the status colours, 0 leaves only neutral greys.
    public let saturation: Double
    public let opacity: Double
    /// "Stale · updated 3d ago", for surfaces with no freshness line of
    /// their own. Nil while the reading is current.
    public let note: String?

    public static let current = QuotaReadingAppearance(isStale: false, saturation: 1, opacity: 1, note: nil)

    /// - Parameters:
    ///   - lastSuccessAt: when the shown data was fetched. Nil means the age
    ///     is unknown, which is not evidence that the reading is old.
    ///   - needsAction: the account is in an account-class failure, which the
    ///     cards already dim whatever the age.
    public static func resolve(
        lastSuccessAt: Date?,
        staleAfter: TimeInterval,
        needsAction: Bool = false,
        now: Date = Date()
    ) -> QuotaReadingAppearance {
        let isStale = lastSuccessAt.map {
            QuotaFreshnessLabel.isStale(lastSuccessAt: $0, staleAfter: staleAfter, now: now)
        } ?? false
        return QuotaReadingAppearance(
            isStale: isStale,
            saturation: isStale ? 0 : 1,
            opacity: needsAction ? 0.5 : (isStale ? 0.6 : 1),
            note: isStale ? lastSuccessAt.map {
                L10n.Quota.Freshness.staleUpdatedAgo(
                    age: QuotaFreshnessLabel.compactAge(now.timeIntervalSince($0))
                )
            } : nil
        )
    }
}

import Foundation

/// The rows for one account card, in display order.
public struct APICreditCardProjection: Sendable {
    public struct Row: Identifiable, Equatable, Sendable {
        public let id: String
        public let unit: String
        public let amount: Decimal
        public let grant: APICreditGrant?
        public let isPending: Bool
        public let expiresSoon: Bool
    }

    public let rows: [Row]
    /// The next event that can change these rows without a new reading.
    public let nextChangeAt: Date?

    public init(credits: APICredits, now: Date) {
        let walletRows = credits.wallets.compactMap { wallet -> Row? in
            guard let total = wallet.total else { return nil }
            return Row(id: wallet.unit, unit: wallet.unit, amount: total, grant: nil,
                       isPending: false, expiresSoon: false)
        }.sorted {
            let leftPositive = $0.amount > 0
            let rightPositive = $1.amount > 0
            if leftPositive != rightPositive { return leftPositive }
            return $0.unit < $1.unit
        }

        let warningInterval: TimeInterval = 7 * 24 * 60 * 60
        var grantRows: [Row] = []
        var changes: [Date] = []
        for wallet in credits.wallets {
            for grant in wallet.grants {
                let state = grant.state(at: now)
                guard state == .available || state == .pending else { continue }
                let warningDate = grant.expiresAt?.addingTimeInterval(-warningInterval)
                let expiresSoon = state == .available && warningDate.map { $0 <= now } == true
                grantRows.append(Row(
                    id: wallet.unit + ":" + grant.id, unit: wallet.unit, amount: grant.remaining, grant: grant,
                    isPending: state == .pending, expiresSoon: expiresSoon
                ))
                changes.append(contentsOf: [grant.startsAt, warningDate, grant.expiresAt].compactMap { $0 })
            }
        }
        grantRows.sort {
            let leftExpiry = $0.grant?.expiresAt ?? .distantFuture
            let rightExpiry = $1.grant?.expiresAt ?? .distantFuture
            if leftExpiry != rightExpiry { return leftExpiry < rightExpiry }
            return $0.id < $1.id
        }
        rows = walletRows + grantRows
        nextChangeAt = changes.filter { $0 > now }.min()
    }
}

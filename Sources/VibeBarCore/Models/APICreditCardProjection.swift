import Foundation

/// The rows for one account card, in display order.
public struct APICreditCardProjection: Sendable {
    public struct Row: Identifiable, Equatable, Sendable {
        public let id: String
        public let unit: String
        public let walletNumber: Int?
        public let amount: Decimal
        public let grant: APICreditGrant?
        public let isPending: Bool
        public let expiresSoon: Bool
    }

    public let rows: [Row]
    /// The next event that can change these rows without a new reading.
    public let nextChangeAt: Date?

    public init(credits: APICredits, now: Date) {
        let unitCounts = Dictionary(grouping: credits.wallets, by: \.unit).mapValues(\.count)
        let wallets = credits.wallets.enumerated().map { index, wallet in
            let number = unitCounts[wallet.unit, default: 0] > 1 ? index + 1 : nil
            let id = number.map { "\(wallet.unit):\($0)" } ?? wallet.unit
            return (wallet: wallet, number: number, id: id)
        }
        let walletRows = wallets.compactMap { entry -> Row? in
            guard let total = entry.wallet.total else { return nil }
            return Row(id: entry.id, unit: entry.wallet.unit, walletNumber: entry.number, amount: total, grant: nil,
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
        for entry in wallets {
            for grant in entry.wallet.grants {
                guard grant.isVisible(at: now) else { continue }
                let state = grant.state(at: now)
                let warningDate = grant.expiresAt?.addingTimeInterval(-warningInterval)
                let expiresSoon = state == .available && warningDate.map { $0 <= now } == true
                grantRows.append(Row(
                    id: entry.id + ":" + grant.id, unit: entry.wallet.unit, walletNumber: entry.number,
                    amount: grant.remaining, grant: grant,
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

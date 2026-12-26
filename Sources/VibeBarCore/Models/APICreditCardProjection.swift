import Foundation

/// The rows for one account card, in display order.
public struct APICreditCardProjection: Sendable {
    public struct Row: Identifiable, Equatable, Sendable {
        public let id: String
        public let unit: String
        public let walletNumber: Int?
        public let amount: Decimal
        public let grant: APICreditGrant?
        let breakdown: WalletBreakdown?

        public let isPending: Bool
    }

    package struct WalletBreakdown: Equatable, Sendable {
        package let paid: Decimal
        package let granted: Decimal
    }

    package static let collapsedGrantLimit = 3

    public let rows: [Row]
    /// The next event that can change these rows without a new reading.
    public let nextChangeAt: Date?

    public init(credits: APICredits, now: Date) {
        let unitCounts = Dictionary(grouping: credits.wallets, by: \.unit).mapValues(\.count)
        let coverage = credits.organizations
        let wallets = credits.wallets.enumerated().map { index, wallet in
            let number: Int? = if let coverage, coverage.total > 1, coverage.walletNumbers.indices.contains(index) {
                coverage.walletNumbers[index]
            } else {
                unitCounts[wallet.unit, default: 0] > 1 ? index + 1 : nil
            }
            let id = number.map { "\(wallet.unit):\($0)" } ?? wallet.unit
            return (wallet: wallet, number: number, id: id)
        }
        let walletRows = wallets.compactMap { entry -> Row? in
            guard let total = entry.wallet.total else { return nil }
            let breakdown: WalletBreakdown? = if let paid = entry.wallet.toppedUp, let granted = entry.wallet.granted {
                WalletBreakdown(paid: paid, granted: granted)
            } else { nil }
            return Row(id: entry.id, unit: entry.wallet.unit, walletNumber: entry.number, amount: total, grant: nil, breakdown: breakdown,
                       isPending: false)
        }.sorted {
            let leftPositive = $0.amount > 0
            let rightPositive = $1.amount > 0
            if leftPositive != rightPositive { return leftPositive }
            return $0.unit < $1.unit
        }

        var grantRows: [Row] = []
        var changes: [Date] = []
        for entry in wallets {
            var occurrences: [String: Int] = [:]
            for grant in entry.wallet.grants {
                guard grant.isVisible(at: now) else { continue }
                let occurrence = occurrences[grant.id, default: 0]
                occurrences[grant.id] = occurrence + 1
                let id = entry.id + ":" + grant.id + (occurrence == 0 ? "" : ":\(occurrence)")
                grantRows.append(Row(
                    id: id, unit: entry.wallet.unit, walletNumber: entry.number,
                    amount: grant.remaining, grant: grant, breakdown: nil,
                    isPending: grant.state(at: now) == .pending
                ))
                changes.append(contentsOf: [grant.startsAt, grant.expiresAt].compactMap { $0 })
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

import Foundation

/// A quota amount with the observation and window of the device that supplied it.
public struct SyncViewAmount<Value: Sendable & Equatable>: Sendable, Equatable {
    public let value: Value
    public let device: String
    public let observedAt: Date
    public let endsAt: Date?
    private(set) var readingFetchedAt: Date?

    public init(value: Value, device: String, observedAt: Date, endsAt: Date? = nil) {
        self.value = value
        self.device = device
        self.observedAt = observedAt
        self.endsAt = endsAt
    }

    func carried(by fetchedAt: Date) -> Self {
        var copy = self
        copy.readingFetchedAt = fetchedAt
        return copy
    }

    func replacingValue(_ value: Value) -> Self {
        var copy = Self(value: value, device: device, observedAt: observedAt, endsAt: endsAt)
        copy.readingFetchedAt = readingFetchedAt
        return copy
    }

    public func isUsable(at now: Date) -> Bool {
        now <= observedAt.addingTimeInterval(30 * 86_400)
            && (readingFetchedAt.map { now <= $0.addingTimeInterval(30 * 86_400) } ?? true)
            && (endsAt.map { now < $0 } ?? true)
    }

    public func isCurrent(at now: Date) -> Bool {
        isUsable(at: now) && now <= observedAt.addingTimeInterval(86_400)
    }
}

public struct SyncViewBalance: Sendable, Equatable {
    public let totalMicros: Int64?
    public let toppedUpMicros: Int64?
    public let grantedMicros: Int64?
    public let grants: [SyncQuotaWallet.Grant]?

    public init(totalMicros: Int64? = nil, toppedUpMicros: Int64? = nil, grantedMicros: Int64? = nil,
                grants: [SyncQuotaWallet.Grant]? = nil) {
        self.totalMicros = totalMicros
        self.toppedUpMicros = toppedUpMicros
        self.grantedMicros = grantedMicros
        self.grants = grants
    }
}

public struct SyncViewQuotaWallet: Sendable, Equatable {
    public let walletClass: SyncQuotaWallet.WalletClass
    public let unit: String
    public let balance: SyncViewAmount<SyncViewBalance>?
    public let spend: SyncViewAmount<SyncQuotaWallet.Spend>?

    public init(walletClass: SyncQuotaWallet.WalletClass, unit: String,
                balance: SyncViewAmount<SyncViewBalance>? = nil, spend: SyncViewAmount<SyncQuotaWallet.Spend>? = nil) {
        self.walletClass = walletClass
        self.unit = unit
        self.balance = balance
        self.spend = spend
    }
}

/// The raw identity and labels of a bucket from the reading carrying a reset credit.
public struct SyncViewBucketReference: Sendable, Equatable {
    public let id: String
    public let title: String
    public let groupTitle: String?

    public init(id: String, title: String, groupTitle: String? = nil) {
        self.id = id
        self.title = title
        self.groupTitle = groupTitle
    }
}

public struct SyncViewResetCredits: Sendable, Equatable {
    public struct Credit: Sendable, Equatable {
        public let expiresAt: Date
        /// Nil means unknown reach. An empty array means the known buckets are hidden.
        public let clears: [SyncViewBucketReference]?

        public init(expiresAt: Date, clears: [SyncViewBucketReference]? = nil) {
            self.expiresAt = expiresAt
            self.clears = clears
        }
    }

    public let available: Int64
    public let credits: [Credit]?

    public init(available: Int64, credits: [Credit]? = nil) {
        self.available = available
        self.credits = credits
    }
}

/// One reading's amounts within a display fold. Each component carries its own source.
public struct SyncViewAccountAmounts: Sendable, Equatable {
    public let device: String
    public let wallets: [SyncViewQuotaWallet]
    public let resetCredits: SyncViewAmount<SyncViewResetCredits>?

    public init(device: String, wallets: [SyncViewQuotaWallet] = [], resetCredits: SyncViewAmount<SyncViewResetCredits>? = nil) {
        self.device = device
        self.wallets = wallets
        self.resetCredits = resetCredits
    }

    var readingFetchedAt: Date?

    public var isEmpty: Bool { wallets.isEmpty && resetCredits == nil }
}


// Kept on each cached scoped account so folding and replacing presentation
// preserve the amount sources without exposing candidates through layout.
struct SyncQuotaAmountCandidates: Sendable, Equatable {
    struct Wallet: Sendable, Equatable {
        let walletClass: SyncQuotaWallet.WalletClass
        let unit: String
        let balances: [SyncViewAmount<SyncViewBalance>]
        let spends: [SyncViewAmount<SyncQuotaWallet.Spend>]

        func selected(at now: Date) -> SyncViewQuotaWallet? {
            let balance = balances.first { $0.isUsable(at: now) }
            let spend = spends.first { $0.isUsable(at: now) }
            guard balance != nil || spend != nil else { return nil }
            return .init(walletClass: walletClass, unit: unit, balance: balance, spend: spend)
        }
    }

    let wallets: [Wallet]
    let inventories: [SyncViewAmount<SyncViewResetCredits>]

    func selected(at now: Date) -> (wallets: [SyncViewQuotaWallet], inventory: SyncViewAmount<SyncViewResetCredits>?) {
        (wallets.compactMap { $0.selected(at: now) }, inventories.first { $0.isUsable(at: now) })
    }
}

import Foundation

/// A provider-reported balance and optional independent monthly spend.
public struct SyncQuotaWallet: Sendable, Equatable {
    public enum WalletClass: String, Sendable { case subscription, api }

    public struct Grant: Sendable, Equatable {
        public enum Kind: String, Sendable {
            case subscriptionGrant = "subscription_grant"
            case promotional, purchased, monthly, other
        }

        public enum State: String, Sendable {
            case available, pending, expired
            case usedUp = "used_up"
        }

        public let kind: Kind
        public let state: State
        public let remainingMicros: Int64
        public let limitMicros: Int64?
        public let startsAt: Int64?
        public let expiresAt: Int64?

        public init?(kind: Kind, state: State, remainingMicros: Int64, limitMicros: Int64? = nil,
                     startsAt: Int64? = nil, expiresAt: Int64? = nil) {
            guard (0...maximum).contains(remainingMicros),
                  limitMicros.map({ (max(1, remainingMicros)...maximum).contains($0) }) ?? true,
                  startsAt.map(scheduled.contains) ?? true,
                  expiresAt.map(scheduled.contains) ?? true,
                  (startsAt ?? 0) <= (expiresAt ?? scheduled.upperBound) else { return nil }
            self.kind = kind
            self.state = state
            self.remainingMicros = remainingMicros
            self.limitMicros = limitMicros
            self.startsAt = startsAt
            self.expiresAt = expiresAt
        }

        public func state(at now: Int64) -> State {
            expiresAt.map { $0 <= now } == true ? .expired : state
        }

        public init?(wire: SyncJSON) {
            guard let kind = wire["kind"]?.text, (1...32).contains(kind.utf8.count),
                  kind.utf8.allSatisfy({ $0 == 95 || (97...122).contains($0) }),
                  let state = wire["state"]?.text.flatMap(State.init(rawValue:)),
                  let remaining = amount(wire["remaining_micros"]),
                  let limit = optional(wire["limit_micros"], in: 1...maximum),
                  let start = optional(wire["starts_at"], in: scheduled),
                  let expiry = optional(wire["expires_at"], in: scheduled) else { return nil }
            self.init(kind: Kind(rawValue: kind) ?? .other, state: state, remainingMicros: remaining,
                      limitMicros: limit, startsAt: start, expiresAt: expiry)
        }

        public var wire: SyncJSON {
            SyncJSON.object(["kind": .string(kind.rawValue), "state": .string(state.rawValue),
                             "remaining_micros": .int(remainingMicros)])
                .setting("limit_micros", limitMicros.map(SyncJSON.int))
                .setting("starts_at", startsAt.map(SyncJSON.int))
                .setting("expires_at", expiresAt.map(SyncJSON.int))
        }
    }

    public struct Spend: Sendable, Equatable {
        public let periodStart: Int64
        public let usedMicros: Int64
        public let limitMicros: Int64?
        public let observedAt: Int64

        public init?(periodStart: Int64, usedMicros: Int64, limitMicros: Int64? = nil, observedAt: Int64) {
            guard scheduled.contains(periodStart), (periodStart...SyncJSON.limit).contains(observedAt),
                  (0...maximum).contains(usedMicros),
                  limitMicros.map({ (1...maximum).contains($0) }) ?? true else { return nil }
            self.periodStart = periodStart
            self.usedMicros = usedMicros
            self.limitMicros = limitMicros
            self.observedAt = observedAt
        }

        public init?(wire: SyncJSON, now: Int64) {
            guard wire["period"]?.text == "month",
                  let start = wire["period_start"]?.number,
                  let observed = SyncQuotaWire.observed(wire["observed_at"], now: now),
                  let used = amount(wire["used_micros"]),
                  let limit = optional(wire["limit_micros"], in: 1...maximum) else { return nil }
            self.init(periodStart: start, usedMicros: used, limitMicros: limit, observedAt: observed)
        }

        public var wire: SyncJSON {
            SyncJSON.object(["period": .string("month"), "period_start": .int(periodStart),
                             "used_micros": .int(usedMicros), "observed_at": .int(observedAt)])
                .setting("limit_micros", limitMicros.map(SyncJSON.int))
        }
    }

    public let walletClass: WalletClass
    public let unit: String
    public let observedAt: Int64
    public let totalMicros: Int64?
    public let toppedUpMicros: Int64?
    public let grantedMicros: Int64?
    public let grants: [Grant]?
    public let spend: Spend?

    public init?(wire: SyncJSON, now: Int64) {
        guard let walletClass = wire["class"]?.text.flatMap(WalletClass.init(rawValue:)),
              let unit = wire["unit"]?.text, SyncQuotaMoney.validUnit(unit),
              let observedAt = SyncQuotaWire.observed(wire["observed_at"], now: now) else { return nil }
        let total = amount(wire["total_micros"], low: -maximum)
        let toppedUp = amount(wire["topped_up_micros"])
        let granted = amount(wire["granted_micros"])
        let parts = [toppedUp, granted].compactMap { $0 }
        let inconsistent = total.map { total in
            (parts.count == 2 && parts.reduce(0, +) != total) || (total >= 0 && parts.contains { $0 > total })
        } ?? false
        let grants = wire["grants"]?.items.flatMap { values -> [Grant]? in
            guard values.count <= 32 else { return nil }
            let grants = values.compactMap(Grant.init(wire:))
            let order = grants.map { $0.expiresAt ?? Int64.max }
            return order == order.sorted() ? grants : nil
        }
        let spend = wire["spend"].flatMap { Spend(wire: $0, now: now) }
        guard total != nil || grants != nil || spend?.observedAt == observedAt else { return nil }
        self.walletClass = walletClass
        self.unit = unit
        self.observedAt = observedAt
        totalMicros = total
        toppedUpMicros = inconsistent ? nil : toppedUp
        grantedMicros = inconsistent ? nil : granted
        self.grants = grants
        self.spend = spend
    }

    public static func decode(_ wire: SyncJSON?, now: Int64) -> [Self]? {
        guard let items = wire?.items else { return nil }
        var seen: Set<String> = []
        return items.prefix(8).compactMap { value in
            guard let wallet = Self(wire: value, now: now),
                  seen.insert(wallet.walletClass.rawValue + "/" + wallet.unit).inserted else { return nil }
            return wallet
        }
    }

    public var wire: SyncJSON {
        SyncJSON.object(["class": .string(walletClass.rawValue), "unit": .string(unit), "observed_at": .int(observedAt)])
            .setting("total_micros", totalMicros.map(SyncJSON.int))
            .setting("topped_up_micros", toppedUpMicros.map(SyncJSON.int))
            .setting("granted_micros", grantedMicros.map(SyncJSON.int))
            .setting("grants", grants.map { .array($0.map(\.wire)) })
            .setting("spend", spend?.wire)
    }
}

private let maximum = SyncQuotaMoney.maximumMicros
private let scheduled: ClosedRange<Int64> = 1...32_503_680_000

private func amount(_ wire: SyncJSON?, low: Int64 = 0) -> Int64? {
    wire?.number.flatMap { (low...maximum).contains($0) ? $0 : nil }
}

/// Outer nil denotes a present but malformed optional field.
private func optional(_ wire: SyncJSON?, in range: ClosedRange<Int64>) -> Int64?? {
    guard let wire else { return .some(nil) }
    guard let number = wire.number, range.contains(number) else { return nil }
    return .some(number)
}

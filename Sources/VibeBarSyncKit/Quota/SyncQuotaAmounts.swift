import Foundation

/// The amount behind the percentage in a single quota bucket.
public struct SyncQuotaMoney: Sendable, Equatable {
    public static let maximumMicros: Int64 = 10_000_000_000_000

    public let unit: String
    public let limitMicros: Int64
    public let remainingMicros: Int64
    public let observedAt: Int64

    static func validUnit(_ unit: String) -> Bool {
        unit == "credits" || (unit.utf8.count == 3 && unit.utf8.allSatisfy { (65...90).contains($0) })
    }

    public init?(unit: String, limitMicros: Int64, remainingMicros: Int64, observedAt: Int64) {
        guard Self.validUnit(unit),
              (1...Self.maximumMicros).contains(limitMicros), (0...limitMicros).contains(remainingMicros),
              (1...SyncJSON.limit).contains(observedAt) else { return nil }
        self.unit = unit
        self.limitMicros = limitMicros
        self.remainingMicros = remainingMicros
        self.observedAt = observedAt
    }

    /// The sole unit-to-micros conversion. Round to nearest, ties away from
    /// zero, after checking the unrounded values. Never clamp either input.
    public init?(unit: String, limit: Double, remaining: Double, observedAt: Int64) {
        let scale = 1_000_000.0
        guard limit.isFinite, remaining.isFinite, limit >= 0, remaining >= 0,
              remaining <= limit, limit <= Double(Self.maximumMicros) / scale else { return nil }
        self.init(unit: unit, limitMicros: Int64((limit * scale).rounded(.toNearestOrAwayFromZero)),
                  remainingMicros: Int64((remaining * scale).rounded(.toNearestOrAwayFromZero)),
                  observedAt: observedAt)
    }

    public init?(wire: SyncJSON?, usedPPM: Int64?, now: Int64) {
        guard let unit = wire?["unit"]?.text, let limit = wire?["limit_micros"]?.number,
              let remaining = wire?["remaining_micros"]?.number,
              let observedAt = SyncQuotaWire.observed(wire?["observed_at"], now: now) else { return nil }
        self.init(unit: unit, limitMicros: limit, remainingMicros: remaining, observedAt: observedAt)
        guard agrees(with: usedPPM) else { return nil }
    }

    public func agrees(with usedPPM: Int64?) -> Bool {
        guard let usedPPM, (0...1_000_000).contains(usedPPM) else { return false }
        let limit = Int128(limitMicros)
        let used = (limit - Int128(remainingMicros)) * 1_000_000
        return abs(used - Int128(usedPPM) * limit) <= 5_000 * limit
    }

    public func wire(usedPPM: Int64?, now: Int64) -> SyncJSON? {
        guard agrees(with: usedPPM), SyncQuotaWire.observed(.int(observedAt), now: now) != nil else { return nil }
        return .object(["unit": .string(unit), "limit_micros": .int(limitMicros),
                        "remaining_micros": .int(remainingMicros), "observed_at": .int(observedAt)])
    }
}

/// The provider's reset-credit inventory and optional known expirations.
public struct SyncQuotaResetCredits: Sendable, Equatable {
    public struct Credit: Sendable, Equatable {
        public let expiresAt: Int64
        public let clears: [String]?

        public init(expiresAt: Int64, clears: [String]? = nil) {
            self.expiresAt = expiresAt
            self.clears = clears
        }

        fileprivate var wire: SyncJSON {
            .object(["expires_at": .int(expiresAt)])
                .setting("clears", clears.map { .array($0.map(SyncJSON.string)) })
        }
    }

    public let observedAt: Int64
    public let available: Int64
    public let credits: [Credit]?

    public init(observedAt: Int64, available: Int64, credits: [Credit]? = nil) {
        self.observedAt = observedAt
        self.available = available
        self.credits = credits
    }

    public init?(wire: SyncJSON?, bucketIDs: [String], now: Int64) {
        guard let observedAt = SyncQuotaWire.observed(wire?["observed_at"], now: now),
              let available = wire?["available"]?.number, (0...1_000).contains(available) else { return nil }
        let ids = Set(bucketIDs.map { SyncJSONKey($0) })
        let credits = wire?["credits"]?.items.flatMap { values -> [Credit]? in
            guard values.count <= min(32, Int(available)) else { return nil }
            var lastExpiry: Int64 = 0
            var credits: [Credit] = []
            for value in values {
                guard let expiry = value["expires_at"]?.number, (1...32_503_680_000).contains(expiry),
                      expiry >= lastExpiry, let entries = (value["clears"] ?? .array([])).items,
                      entries.count <= 128 else { return nil }
                let labels = entries.compactMap { SyncQuotaWire.label($0.text, limit: 160) }
                let keys = labels.map { SyncJSONKey($0) }
                guard labels.count == entries.count, Set(keys).count == keys.count else { return nil }
                let known = labels.filter { ids.contains(SyncJSONKey($0)) }
                credits.append(Credit(expiresAt: expiry, clears: known.isEmpty ? nil : known))
                lastExpiry = expiry
            }
            return credits
        }
        self.init(observedAt: observedAt, available: available, credits: credits)
    }

    public func wire(bucketIDs: [String], now: Int64) -> SyncJSON? {
        let candidate = SyncJSON.object(["observed_at": .int(observedAt), "available": .int(available)])
            .setting("credits", credits.map { .array($0.map(\.wire)) })
        guard let checked = Self(wire: candidate, bucketIDs: bucketIDs, now: now) else { return nil }
        return candidate.setting("credits", checked.credits.map { .array($0.map(\.wire)) })
    }
}

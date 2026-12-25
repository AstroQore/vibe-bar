import Foundation

/// One device's approximation for a quota bucket's current window.
public struct SyncQuotaWindowEstimate: Sendable, Equatable {
    public enum Basis: String, Sendable {
        case device, synced, authority
    }

    public let basis: Basis
    public let tokens: Int64
    public let costMicros: Int64?
    public let windowStart: Int64
    public let countedFrom: Int64
    public let observedAt: Int64

    public init(basis: Basis, tokens: Int64, costMicros: Int64? = nil,
                windowStart: Int64, countedFrom: Int64, observedAt: Int64) {
        self.basis = basis
        self.tokens = tokens
        self.costMicros = costMicros
        self.windowStart = windowStart
        self.countedFrom = countedFrom
        self.observedAt = observedAt
    }

    package init?(_ wire: SyncJSON?, ppm: Int64?, reset: Int64?, duration: Int64?,
                  portable: Bool, now: Int64) {
        let lastSecond: Int64 = 32_503_680_000
        guard let rawBasis = wire?["basis"]?.text, let basis = Basis(rawValue: rawBasis),
              portable || basis == .device,
              let ppm, (10_000...1_000_000).contains(ppm),
              let reset, (1...lastSecond).contains(reset),
              let duration, (1...63_072_000).contains(duration),
              let tokens = wire?["tokens"]?.number, (1...SyncQuotaMoney.maximumMicros).contains(tokens),
              let start = wire?["window_start"]?.number, (1...lastSecond).contains(start),
              let counted = wire?["counted_from"]?.number,
              let observed = SyncQuotaWire.observed(wire?["observed_at"], now: now),
              start <= counted, counted <= observed, observed <= lastSecond,
              abs(start + duration - reset) <= 60
        else { return nil }
        let cost = wire?["cost_micros"]?.number.flatMap { (0...SyncQuotaMoney.maximumMicros).contains($0) ? $0 : nil }
        self.init(basis: basis, tokens: tokens, costMicros: cost, windowStart: start,
                  countedFrom: counted, observedAt: observed)
    }

    package var wire: SyncJSON {
        SyncJSON.object(["basis": .string(basis.rawValue), "tokens": .int(tokens), "window_start": .int(windowStart),
                         "counted_from": .int(countedFrom), "observed_at": .int(observedAt)])
            .setting("cost_micros", costMicros.map(SyncJSON.int))
    }
}

public struct SyncQuotaWindowEstimateSource: Sendable, Equatable {
    public let device: String
    public let value: SyncQuotaWindowEstimate
    public let endsAt: Date
    private(set) var readingFetchedAt: Date?
    public var observedAt: Date { Date(timeIntervalSince1970: TimeInterval(value.observedAt)) }

    public init(device: String, value: SyncQuotaWindowEstimate, endsAt: Date) {
        self.device = device
        self.value = value
        self.endsAt = endsAt
    }

    func carried(by fetchedAt: Date) -> Self {
        var copy = self
        copy.readingFetchedAt = fetchedAt
        return copy
    }

    func isUsable(at now: Date) -> Bool { amount.isUsable(at: now) }

    public func isCurrent(at now: Date) -> Bool { amount.isCurrent(at: now) }

    private var amount: SyncViewAmount<SyncQuotaWindowEstimate> {
        let amount = SyncViewAmount(value: value, device: device, observedAt: observedAt, endsAt: endsAt)
        return readingFetchedAt.map { amount.carried(by: $0) } ?? amount
    }

    static func preferred(_ left: Self, _ right: Self) -> Bool {
        let priority: [SyncQuotaWindowEstimate.Basis: Int] = [.device: 0, .synced: 1, .authority: 2]
        if left.value.basis != right.value.basis {
            return priority[left.value.basis, default: 0] > priority[right.value.basis, default: 0]
        }
        if left.value.basis != .authority, left.value.tokens != right.value.tokens {
            return left.value.tokens > right.value.tokens
        }
        if left.value.observedAt != right.value.observedAt {
            return left.value.observedAt > right.value.observedAt
        }
        return left.device.utf8.lexicographicallyPrecedes(right.device.utf8)
    }
}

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

    package init?(_ wire: SyncJSON?, ppm: Int64?, reset: Int64?, duration: Int64?,
                  portable: Bool, now: Int64) {
        let lastSecond: Int64 = 32_503_680_000
        guard let rawBasis = wire?["basis"]?.text, let basis = Basis(rawValue: rawBasis),
              portable || basis == .device,
              let ppm, (10_000...1_000_000).contains(ppm),
              let reset, (1...lastSecond).contains(reset),
              let duration, (1...63_072_000).contains(duration),
              let tokens = wire?["tokens"]?.number, tokens >= 1,
              let start = wire?["window_start"]?.number, (1...lastSecond).contains(start),
              let counted = wire?["counted_from"]?.number,
              let observed = wire?["observed_at"]?.number,
              start <= counted, counted <= observed,
              (max(1, now - 30 * 86_400)...min(lastSecond, now + 300)).contains(observed),
              abs(start + duration - reset) <= 60
        else { return nil }
        self.basis = basis
        self.tokens = tokens
        costMicros = wire?["cost_micros"]?.number.flatMap { $0 >= 0 ? $0 : nil }
        windowStart = start
        countedFrom = counted
        observedAt = observed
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
    public let isCurrent: Bool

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
        return left.device < right.device
    }
}

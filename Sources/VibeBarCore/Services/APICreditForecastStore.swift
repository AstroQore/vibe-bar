import Foundation

package struct APICreditForecast: Equatable, Sendable {
    let remainingAtExpiry: Decimal
    let usedPercentAtExpiry: Double
    let runsOutBeforeExpiry: Bool
    let runsOutAt: Date?

    static let day: TimeInterval = 86_400
    static let lookback = 7 * day

    static func project(
        _ grant: APICreditGrant, samples: [APICreditBalanceSample], observedAt: Date, now: Date
    ) -> Self? {
        guard grant.state(at: now) == .available, let limit = grant.limit, limit > 0,
              let expiry = grant.expiresAt, expiry > now, observedAt <= now,
              now.timeIntervalSince(observedAt) < day else { return nil }

        let cutoff = observedAt.addingTimeInterval(-lookback)
        let dates = [cutoff, grant.issuedAt, grant.startsAt].compactMap { $0 }
        let firstAllowed = dates.max() ?? cutoff
        var baseline: APICreditBalanceSample?
        var previous: APICreditBalanceSample?
        let current = APICreditBalanceSample(at: observedAt, remaining: grant.remaining)
        for sample in samples where sample.at >= firstAllowed && sample.at < observedAt {
            if baseline == nil || previous.map({ sample.remaining > $0.remaining }) == true {
                baseline = sample
            }
            previous = sample
        }
        guard let baseline, let previous, current.remaining <= previous.remaining else { return nil }
        let span = current.at.timeIntervalSince(baseline.at)
        guard span >= day else { return nil }

        let secondsToExpiry = expiry.timeIntervalSince(current.at)
        let spent = baseline.remaining - current.remaining
        let consumption = spent * Decimal(secondsToExpiry / span)
        let projected = current.remaining - consumption
        guard !projected.isNaN else { return nil }
        let remaining = max(0, projected)
        let share = NSDecimalNumber(decimal: min(limit, remaining)).doubleValue
            / NSDecimalNumber(decimal: limit).doubleValue
        let runsOutAt: Date? = if projected < 0, spent > 0 {
            current.at.addingTimeInterval(span * NSDecimalNumber(decimal: current.remaining / spent).doubleValue)
        } else {
            nil
        }
        return Self(
            remainingAtExpiry: remaining,
            usedPercentAtExpiry: (1 - share) * 100,
            runsOutBeforeExpiry: projected < 0,
            runsOutAt: runsOutAt
        )
    }
}

struct APICreditBalanceSample: Codable, Equatable, Sendable {
    let at: Date
    let remaining: Decimal
}

/// Short, on-device balance histories keyed by the digest of a stable grant ID.
/// Only successful provider observations enter this store.
package actor APICreditForecastStore {
    package static let shared = APICreditForecastStore(base: VibeBarLocalStore.baseDirectory)

    private struct State: Codable {
        let version: Int
        var lanes: [String: [APICreditBalanceSample]]
    }

    private let base: URL
    private var file: LastGoodStateFile
    private var state: State?
    private var canWrite = true

    init(base: URL) {
        self.base = base
        file = LastGoodStateFile(url: VibeBarLocalStore.QuotaPaths(base: base).apiCreditHistoryURL,
                                 maxBytes: 4 * 1_024 * 1_024)
    }

    package func observe(_ credits: APICredits, now: Date = Date()) {
        guard credits.source != .manual, credits.wallets.contains(where: { !$0.grants.isEmpty }) else { return }
        loadIfNeeded()
        guard var updated = state else { return }
        let cutoff = now.addingTimeInterval(-APICreditForecast.lookback)
        var changed = false
        let counts = grantCounts(in: credits)
        for wallet in credits.wallets where (cutoff...now).contains(wallet.observedAt) {
            for grant in wallet.grants {
                let status = grant.state(at: wallet.observedAt)
                guard grant.hasStableID == true, counts[grant.id] == 1, let limit = grant.limit, limit > 0,
                      status == .available || status == .usedUp,
                      grant.remaining >= 0, !grant.remaining.isNaN, grant.expiresAt != nil else { continue }
                var lane = updated.lanes[grant.id, default: []]
                let point = APICreditBalanceSample(at: wallet.observedAt, remaining: grant.remaining)
                if let last = lane.last {
                    guard point.at > last.at else { continue }
                    if point.remaining > last.remaining {
                        lane.removeAll()
                    } else if lane.count > 1,
                              Self.hourSlot(point.at) == Self.hourSlot(last.at) {
                        lane.removeLast()
                    }
                }
                lane.removeAll { $0.at < cutoff }
                lane.append(point)
                updated.lanes[grant.id] = lane
                changed = true
            }
        }
        guard changed else { return }
        updated.lanes = updated.lanes.compactMapValues { lane in
            let recent = lane.filter { $0.at >= cutoff }
            return recent.isEmpty ? nil : recent
        }
        if updated.lanes.count > 256 {
            let ordered = updated.lanes.sorted {
                ($0.value.last?.at ?? .distantPast) > ($1.value.last?.at ?? .distantPast)
            }
            updated.lanes = Dictionary(uniqueKeysWithValues: ordered.prefix(256).map { ($0.key, $0.value) })
        }
        state = updated
        guard canWrite else { return }
        do {
            let data = try JSONEncoder().encode(updated)
            guard data.count <= file.maxBytes else { return }
            try VibeBarLocalStore.ensureDirectory(base)
            try file.write(data, now: now) { _ in
                // Our actor only writes over the generation it loaded or
                // last wrote. Preserve any file changed by another writer.
                throw LastGoodStateFile.WriteError.unreadablePrimary
            }
        } catch {
            SafeLog.warn("Could not persist API credit observations")
        }
    }

    func forecasts(for credits: APICredits, now: Date) -> [String: APICreditForecast] {
        guard credits.source != .manual, credits.wallets.contains(where: { !$0.grants.isEmpty }) else { return [:] }
        loadIfNeeded()
        var result: [String: APICreditForecast] = [:]
        let counts = grantCounts(in: credits)
        for wallet in credits.wallets {
            for grant in wallet.grants where grant.hasStableID == true {
                guard counts[grant.id] == 1, let lane = state?.lanes[grant.id],
                      lane.last == APICreditBalanceSample(at: wallet.observedAt, remaining: grant.remaining) else { continue }
                result[grant.id] = APICreditForecast.project(grant, samples: lane, observedAt: wallet.observedAt, now: now)
            }
        }
        return result
    }

    private static func hourSlot(_ date: Date) -> Double {
        (date.timeIntervalSinceReferenceDate / 3_600).rounded(.down)
    }

    private func grantCounts(in credits: APICredits) -> [String: Int] {
        var counts: [String: Int] = [:]
        for wallet in credits.wallets {
            for grant in wallet.grants { counts[grant.id, default: 0] += 1 }
        }
        return counts
    }

    private func loadIfNeeded() {
        guard state == nil else { return }
        let result = file.read(Self.decode)
        // A readable backup supplies history while the original is preserved.
        switch result {
        case .missing, .loaded: break
        case .recovered, .unreadable: canWrite = false
        }
        state = result.value ?? State(version: 1, lanes: [:])
    }

    private static func decode(_ data: Data) throws -> State {
        let state = try JSONDecoder().decode(State.self, from: data)
        guard state.version == 1, state.lanes.count <= 256,
              state.lanes.values.allSatisfy({ lane in
                  lane.count <= 170 && lane.allSatisfy { $0.remaining >= 0 && !$0.remaining.isNaN }
                      && zip(lane, lane.dropFirst()).allSatisfy { $0.at < $1.at }
              }) else { throw CocoaError(.fileReadCorruptFile) }
        return state
    }
}

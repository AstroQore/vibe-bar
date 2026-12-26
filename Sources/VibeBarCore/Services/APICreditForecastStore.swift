import Foundation

/// Feeds one grant's recorded balances to the forecast every quota window
/// uses, so a grant is judged by the same model, thresholds and wording.
enum APICreditForecast {
    static let day: TimeInterval = 86_400
    static let lookback = 7 * day

    static func project(
        _ grant: APICreditGrant, samples: [APICreditBalanceSample], observedAt: Date, now: Date
    ) -> QuotaPaceForecast? {
        guard grant.state(at: now) == .available, let limit = grant.limit,
              // Nothing is said about a balance nobody has read for a day.
              observedAt <= now, now.timeIntervalSince(observedAt) < day,
              let expiry = grant.expiresAt,
              var bucket = CreditQuotaRow.bucket(id: grant.id, grant: grant, unit: APICreditWallet.creditsUnit)
        else { return nil }

        // Seven days of the current run: a balance that rose was topped up,
        // and what was spent before says nothing about the new one.
        let first = [observedAt.addingTimeInterval(-lookback), grant.issuedAt, grant.startsAt].compactMap { $0 }.max() ?? observedAt
        var run: [APICreditBalanceSample] = []
        let current = APICreditBalanceSample(at: observedAt, remaining: grant.remaining)
        for sample in samples.filter({ $0.at >= first && $0.at < observedAt }) + [current] {
            if let last = run.last, sample.remaining > last.remaining { run.removeAll() }
            run.append(sample)
        }
        let points = run.map { sample in
            let used = min(100, max(0, 100 - NSDecimalNumber(decimal: sample.remaining / limit).doubleValue * 100))
            return FillTimelinePoint(accountId: "", tool: .noQuotaHarness, bucketId: bucket.id,
                                     slotStart: sample.at, usedPercent: used, sampledAt: sample.at)
        }

        if bucket.rawWindowSeconds == nil {
            // The provider left the start out. A day of readings gives the
            // pace; the window is then the one that pace would have taken
            // from full, which makes the model's average the observed one.
            guard let oldest = points.first else { return nil }
            let span = observedAt.timeIntervalSince(oldest.sampledAt)
            guard span >= day else { return nil }
            let spent = bucket.usedPercent - oldest.usedPercent
            let elapsed = spent > 0 ? bucket.usedPercent / spent * span : .infinity
            let start = observedAt.addingTimeInterval(-min(max(elapsed, span), 3_650 * day))
            bucket.rawWindowSeconds = Int(expiry.timeIntervalSince(start))
        }
        return QuotaPaceForecast.compute(bucket: bucket, observations: points, cycles: [], now: now)
    }
}

extension QuotaPaceForecast {
    /// The verdict line of a grant: a quota's verdict, then what is left when
    /// the grant expires.
    package var grantStatus: String {
        let outcome = verdict == .atRisk
            ? L10n.Quota.Grant.Forecast.runsOut
            : L10n.Quota.Grant.Forecast.remaining(
                remaining: L10n.Common.percent(value: Int(projectedRemainingPercent.rounded()))
            )
        return verdictLabel + " · " + outcome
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

    func forecasts(for credits: APICredits, now: Date) -> [String: QuotaPaceForecast] {
        guard credits.wallets.contains(where: { !$0.grants.isEmpty }) else { return [:] }
        loadIfNeeded()
        var result: [String: QuotaPaceForecast] = [:]
        let counts = grantCounts(in: credits)
        for wallet in credits.wallets {
            for grant in wallet.grants where counts[grant.id] == 1 {
                // The history belongs to this grant only when its latest point
                // is the reading on screen. Without one the forecast rests on
                // the grant's own dates, as a new quota window's does.
                let lane = grant.hasStableID == true ? state?.lanes[grant.id] ?? [] : []
                let isCurrent = lane.last == APICreditBalanceSample(at: wallet.observedAt, remaining: grant.remaining)
                result[grant.id] = APICreditForecast.project(
                    grant, samples: isCurrent ? lane : [], observedAt: wallet.observedAt, now: now
                )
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

import Foundation

extension SyncQuotaFitting {
    /// Fit a caller-validated publication candidate in both forms. Amount
    /// timestamps are evaluated independently. Wallets and estimates stay
    /// raw here; their structural codecs belong with their eventual sources.
    package static func publication(_ candidate: SyncJSON, now: Int64, enabled: Bool) throws
        -> (before: Result, after: Result) {
        func deleted(_ reason: String) -> (Result, Result) {
            let result = Result(snapshot: nil, stages: [reason], presentationRemoved: [])
            return (result, result)
        }
        guard enabled else { return deleted("disabled") }
        guard candidate["kind"] == .string("quota_snapshot"), candidate["schema"] == .int(1),
              SyncQuotaWire.observed(candidate["published_at"], now: now) != nil,
              let accounts = candidate["accounts"]?.items else { return deleted("invalid_snapshot") }
        guard (try? candidate.encoded()) != nil else { return deleted("invalid_snapshot") }
        let prepared = candidate.setting("accounts", .array(accounts.map { freshAmounts(in: $0, now: now) }))
        return (try fit(prepared), try fit(stripAmounts(prepared)))
    }

    private static func freshAmounts(in account: SyncJSON, now: Int64) -> SyncJSON {
        func current(_ value: SyncJSON?) -> Bool {
            guard let at = SyncQuotaWire.observed(value?["observed_at"], now: now) else { return false }
            return now - at <= 30 * 86_400
        }
        guard let buckets = account["buckets"]?.items else { return account }
        var updated = account.setting("buckets", .array(buckets.map { bucket in
            var reading = bucket.setting("rolling_reset", .bool(bucket["rolling_reset"]?.boolean ?? false))
            let money = SyncQuotaMoney(wire: bucket["money"], usedPPM: bucket["used_ppm"]?.number, now: now)
            if !current(bucket["money"]) || money == nil { reading = reading.setting("money", nil) }
            if !current(bucket["window_estimate"]) { reading = reading.setting("window_estimate", nil) }
            return reading
        }))
        if let reset = account["reset_credits"], current(reset) {
            let ids = buckets.compactMap { $0["id"]?.text }
            let inventory = SyncQuotaResetCredits(wire: reset, bucketIDs: ids, now: now)
            updated = updated.setting("reset_credits", inventory?.wire(bucketIDs: ids, now: now))
        } else {
            updated = updated.setting("reset_credits", nil)
        }
        if let credits = account["credits"]?.items {
            let retained = credits.compactMap { wallet -> SyncJSON? in
                var fresh = current(wallet) ? wallet : wallet.without(["total_micros", "topped_up_micros", "granted_micros", "grants"])
                if let spend = fresh["spend"] {
                    if !current(spend) {
                        fresh = fresh.setting("spend", nil)
                    } else if fresh["total_micros"] == nil && fresh["grants"] == nil {
                        fresh = fresh.setting("observed_at", spend["observed_at"])
                    }
                }
                return ["total_micros", "grants", "spend"].contains { fresh[$0] != nil } ? fresh : nil
            }
            updated = updated.setting("credits", retained.isEmpty ? nil : .array(retained))
        }
        return updated
    }
}

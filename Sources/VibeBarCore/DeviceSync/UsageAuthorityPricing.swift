import Foundation

#if DEBUG
enum UsageAuthorityPricing {
    static func current() throws -> UsageSummaryInput.Pricing {
        try snapshot().pricing
    }

    static func snapshot() throws -> (pricing: UsageSummaryInput.Pricing, generation: UInt64, table: PricingDataSet) {
        let (table, generation) = PricingResolver.authorityPriceSnapshot()
        let pricing = try identity(revision: PricingResolver.revision(of: table), rows: table.effectiveModelPrices)
        return (pricing, generation, table)
    }

    /// § 4.4. Work from one resolved table so the revision and rates
    /// cannot come from two different price refreshes.
    static func identity(revision: String, rows: [EffectiveModelPricingRow]) throws -> UsageSummaryInput.Pricing {
        func rate(_ value: Double?) throws -> SyncJSON {
            guard let value else { return .null }
            let scaled = (value * 1_000_000).rounded(.toNearestOrEven)
            guard let integer = Int64(exactly: scaled), (0...SyncJSON.limit).contains(integer) else {
                throw SyncProtocolError("usage_claim_pricing_rate")
            }
            return .int(integer)
        }
        func threshold(_ value: Int?) throws -> SyncJSON {
            guard let value else { return .null }
            try syncRequire((0...SyncJSON.limit).contains(Int64(value)), "usage_claim_pricing_rate")
            return .int(Int64(value))
        }
        let sorted = rows.sorted { left, right in
            if left.provider != right.provider { return left.provider.rawValue < right.provider.rawValue }
            return left.normalizedKey.utf8.lexicographicallyPrecedes(right.normalizedKey.utf8)
        }
        let wireRows = try sorted.map { row -> SyncJSON in
            let model = row.model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var ultrafast = SyncJSON.null
            if let tier = row.ultrafast {
                ultrafast = try .array([
                    rate(tier.inputPerMillion), rate(tier.outputPerMillion), rate(tier.cacheReadPerMillion),
                    rate(tier.cacheWritePerMillion), threshold(tier.thresholdTokens), rate(tier.inputAboveThresholdPerMillion),
                    rate(tier.outputAboveThresholdPerMillion), rate(tier.cacheReadAboveThresholdPerMillion),
                    rate(tier.cacheWriteAboveThresholdPerMillion)
                ])
            }
            return try .array([
                .string(row.provider.rawValue), .string(model), rate(row.inputPerMillion), rate(row.outputPerMillion),
                rate(row.cacheReadPerMillion), rate(row.cacheWritePerMillion), threshold(row.thresholdTokens),
                rate(row.inputAboveThresholdPerMillion), rate(row.outputAboveThresholdPerMillion),
                rate(row.cacheReadAboveThresholdPerMillion), rate(row.cacheWriteAboveThresholdPerMillion),
                rate(row.fastMultiplier), ultrafast
            ])
        }
        let digest = try SyncUsageSummary.pricingDigest(.object(["revision": .string(revision), "rows": .array(wireRows)]))
        return .init(revision: revision, digest: digest)
    }
}
#endif

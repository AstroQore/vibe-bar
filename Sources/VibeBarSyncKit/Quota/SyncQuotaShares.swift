import Foundation

/// The optional `shares` field of a synced quota bucket
/// (`docs/device-sync-collections.md`, `quota`): the bucket's used part split
/// by product, so a device that did not read the provider can draw the same
/// segmented bar.
///
/// Unit: each entry's `used_ppm` is points of the bucket's window in parts
/// per million, the same scale as the bucket's own `used_ppm` — exactly what
/// `QuotaBucketShare.usedPercent` holds in memory (the shares sum to the
/// bucket's used percent, not to 100). Using the bucket's unit keeps the
/// round trip exact (`usedPercent * 10_000`) and lets a reader check the sum
/// against the bucket without any conversion.
///
/// Labels form a closed vocabulary (`QuotaShareVocabulary.syncLabels`):
/// anything else is summed into one `Other` entry, by the publisher before
/// it leaves the Mac and again by every reader. Core's `SyncQuota` and the
/// viewer both decode through `decode(_:bucketPPM:)`, so a Mac and a phone
/// accept exactly the same shares.
package enum SyncQuotaShares {
    /// At most this many entries per bucket.
    package static let maximumEntries = 16
    /// A label's UTF-8 byte limit, under the kit's safe-label rule.
    package static let labelLimit = 48
    /// How far the entries' sum may exceed the bucket's own `used_ppm`: two
    /// points of the window. Shares are parts of what was used, but each
    /// provider rounds its headline and its split separately — Grok's
    /// headline is a whole number while its per-product credits carry
    /// decimals and are accepted within 1.5 points of it, and claude.ai's
    /// per-product percentages can add up to 101 — and every entry rounds to
    /// a whole ppm. Anything further off is not a split of this reading.
    package static let sumTolerancePPM: Int64 = 20_000

    private static let maximumPPM: Int64 = 1_000_000

    /// The shares a publisher may put on the wire for a bucket whose
    /// `used_ppm` is `bucketPPM`, already in their final form: canonical
    /// labels, unlisted labels folded into `Other`, repeats merged, zero
    /// entries dropped, at most `maximumEntries` (the smallest folded into
    /// `Other`), each rounded to a whole ppm. Nil — the key is omitted — when
    /// the bucket has no percentage, nothing is left, or the split does not
    /// fit the bucket.
    package static func publishable(_ shares: [QuotaBucketShare]?, bucketPPM: Int64?) -> [QuotaBucketShare]? {
        guard let bucketPPM, (0...maximumPPM).contains(bucketPPM), let shares, !shares.isEmpty else { return nil }
        var entries: [(label: String, ppm: Int64)] = []
        for share in shares where share.usedPercent.isFinite {
            let ppm = Int64((min(100, max(0, share.usedPercent)) * 10_000).rounded())
            entries.append((QuotaShareVocabulary.syncLabelOrOther(share.label), ppm))
        }
        var merged = merge(entries)
        if merged.count > maximumEntries {
            let keep = Set(merged.indices.sorted {
                merged[$0].ppm == merged[$1].ppm ? $0 < $1 : merged[$0].ppm > merged[$1].ppm
            }.prefix(maximumEntries - 1))
            merged = merge(merged.indices.map {
                keep.contains($0) ? merged[$0] : (QuotaShareVocabulary.other, merged[$0].ppm)
            })
        }
        return accepted(merged, bucketPPM: bucketPPM)
    }

    /// The wire value for shares `publishable` returned.
    package static func wire(_ shares: [QuotaBucketShare]) -> SyncJSON {
        .array(shares.map {
            .object(["label": .string($0.label), "used_ppm": .int(Int64(($0.usedPercent * 10_000).rounded()))])
        })
    }

    /// A reader's view of a bucket's `shares`. Nil when the key is absent or
    /// null, when the bucket has no `used_ppm`, and when the value is
    /// malformed: not an array, more than `maximumEntries` entries, an entry
    /// that is not an object, a label that is not a safe string of at most
    /// `labelLimit` bytes, a `used_ppm` that is not an integer in
    /// 0…1,000,000, or a sum above `bucketPPM + sumTolerancePPM`. Malformed
    /// shares cost only the shares; the bucket stays. Labels off the list are
    /// summed into `Other`, repeats merged and zero entries dropped.
    package static func decode(_ wire: SyncJSON?, bucketPPM: Int64?) -> [QuotaBucketShare]? {
        guard let wire, wire != .null, let bucketPPM, (0...maximumPPM).contains(bucketPPM), let items = wire.items,
              !items.isEmpty, items.count <= maximumEntries else { return nil }
        var entries: [(label: String, ppm: Int64)] = []
        for item in items {
            guard item.dictionary != nil,
                  let raw = item["label"]?.text, !raw.isEmpty,
                  let label = SyncQuotaWire.safeLabel(raw, limit: labelLimit), label == raw,
                  let ppm = item["used_ppm"]?.number, (0...maximumPPM).contains(ppm) else { return nil }
            entries.append((label, ppm))
        }
        guard entries.reduce(0, { $0 + $1.ppm }) <= bucketPPM + sumTolerancePPM else { return nil }
        return accepted(merge(entries.map { (QuotaShareVocabulary.syncLabelOrOther($0.label), $0.ppm) }),
                        bucketPPM: bucketPPM)
    }

    /// Repeated labels summed into the first occurrence; zero entries dropped.
    private static func merge(_ entries: [(label: String, ppm: Int64)]) -> [(label: String, ppm: Int64)] {
        var order: [String] = []
        var totals: [String: Int64] = [:]
        for entry in entries where entry.ppm > 0 {
            if totals[entry.label] == nil { order.append(entry.label) }
            totals[entry.label, default: 0] += entry.ppm
        }
        return order.map { ($0, totals[$0] ?? 0) }
    }

    private static func accepted(_ entries: [(label: String, ppm: Int64)], bucketPPM: Int64) -> [QuotaBucketShare]? {
        guard !entries.isEmpty, entries.count <= maximumEntries,
              entries.allSatisfy({ $0.ppm <= maximumPPM }),
              entries.reduce(0, { $0 + $1.ppm }) <= bucketPPM + sumTolerancePPM else { return nil }
        return entries.map { QuotaBucketShare(label: $0.label, usedPercent: Double($0.ppm) / 10_000) }
    }
}

import Foundation

/// The X Subscription's one weekly pool, assembled from the two accounts that
/// read it: Grok's (the pool and its split by product) and Cursor's (the same
/// pool as the `grok_bot_weekly` bucket, to a finer precision).
///
/// Grok's headline percent is a whole number — xAI rounds it — while Cursor
/// reports the pool with decimals, so when both describe one pool the pool is
/// drawn with Cursor's figure. One pool is recognised by its reset, which the
/// two providers report to the millisecond; two readings that do not reset
/// together are two pools, and this summary does not exist.
public struct SharedPoolSummary: Equatable, Sendable {
    /// The product row's name when an account is on the bundle; a glossary
    /// term in vibe-bar-i18n, never translated.
    public static let subProviderName = SyncQuotaSharedPool.xSubscriptionName

    /// Which mark a product row wears.
    public enum Member: String, Sendable {
        /// Grok's own products: Build, Chat, Imagine, Voice, API …
        case grok
        case grokBot
        case cursor
        /// A product xAI has not named yet.
        case other
    }

    /// One product's share of the pool, as xAI lists it — "Chat 1% ·
    /// Grok Bot 1% · Cursor 1%" on grok.com's usage page — with the mark
    /// it wears.
    public struct MemberShare: Equatable, Sendable {
        public let label: String
        public let member: Member
        public let usedPercent: Double

        public init(label: String, member: Member, usedPercent: Double) {
            self.label = label
            self.member = member
            self.usedPercent = usedPercent
        }
    }

    /// The pool as a bucket, ready to draw: Grok's Weekly, its percent
    /// replaced by Cursor's finer reading, its shares kept for the
    /// used-by-product line under it.
    public let bucket: QuotaBucket
    /// Who drew from the pool, in display order, only the members with a
    /// known share. Empty when xAI reported no split.
    public let members: [MemberShare]

    /// How far apart two readings of one pool may reset.
    public static let resetTolerance: TimeInterval = 60

    public init(bucket: QuotaBucket, members: [MemberShare]) {
        self.bucket = bucket
        self.members = members
    }

    /// `nil` unless Grok's quota has a live Weekly and Cursor's quota is a
    /// unified seat (no legacy monthly buckets) reading the same pool.
    public static func make(grok: AccountQuota?, cursor: AccountQuota?) -> SharedPoolSummary? {
        guard let grok, grok.error == nil, let weekly = grok.weeklyBucket, weekly.hasPercentage,
              let cursor, cursor.error == nil,
              !cursor.buckets.contains(where: { $0.id == "models" || $0.id == "other_models" }),
              let poolOnCursor = cursor.bucket(id: "grok_bot_weekly"),
              let grokReset = weekly.resetAt, let cursorReset = poolOnCursor.resetAt,
              abs(grokReset.timeIntervalSince(cursorReset)) <= Self.resetTolerance
        else { return nil }

        var bucket = weekly
        bucket.usedPercent = poolOnCursor.usedPercent
        return SharedPoolSummary(bucket: bucket, members: Self.members(from: weekly.shares ?? []))
    }

    /// How grok.com's usage page breaks ties when two products used the
    /// same share; anything it does not name follows, in the order reported.
    /// Defined in the kit (`QuotaShareVocabulary`) so a phone sorts alike.
    static var displayOrder: [String] { QuotaShareVocabulary.displayOrder }

    /// Labels an earlier build wrote into the quota cache, read as the
    /// current name so an upgrade does not show them as unknown products
    /// until the next successful refresh.
    static var legacyLabels: [String: String] { QuotaShareVocabulary.legacyLabels }

    /// One row per product, in grok.com's order, a repeated label folded
    /// into one.
    static func members(from shares: [QuotaBucketShare]) -> [MemberShare] {
        var order: [String] = []
        var totals: [String: Double] = [:]
        for share in shares {
            let label = Self.legacyLabels[share.label] ?? share.label
            if totals[label] == nil { order.append(label) }
            totals[label, default: 0] += share.usedPercent
        }
        // grok.com lists the heaviest product first and breaks ties in a
        // fixed order ("API 3% · Imagine 2% · Chat 1% · Grok Build 1% …").
        func rank(_ label: String) -> Int {
            Self.displayOrder.firstIndex { $0.caseInsensitiveCompare(label) == .orderedSame } ?? Self.displayOrder.count
        }
        let sorted = order.enumerated().sorted { lhs, rhs in
            let (lu, ru) = (totals[lhs.element] ?? 0, totals[rhs.element] ?? 0)
            if lu != ru { return lu > ru }
            let (lr, rr) = (rank(lhs.element), rank(rhs.element))
            return lr == rr ? lhs.offset < rhs.offset : lr < rr
        }.map(\.element)
        return sorted.map { label in
            MemberShare(label: label, member: Self.member(for: label), usedPercent: totals[label] ?? 0)
        }
    }

    static func member(for label: String) -> Member {
        switch label.lowercased().replacingOccurrences(of: " ", with: "") {
        case "grokbot": return .grokBot
        // Bugbot is Cursor's review agent: it wears Cursor's mark.
        case "cursor", "bugbot": return .cursor
        case "other": return .other
        default: return .grok
        }
    }
}

import Foundation

/// The product names a quota pool's split may carry, and the order rules the
/// "Used by product" line follows. Lives in the kit so a Mac and a phone sort,
/// fold and colour the same shares identically.
public enum QuotaShareVocabulary {
    /// The catch-all every unknown product folds into.
    public static let other = "Other"

    /// How grok.com's usage page breaks ties when two products used the
    /// same share; anything it does not name follows, in the order reported.
    /// Bugbot (Cursor's review agent, billed to the pool since 2026-12) sits
    /// between the two Cursor-side products it ships beside.
    public static let displayOrder = ["API", "Chat", "Imagine", "Voice", "Grok Build", "Grok Bot", "Bugbot", "Cursor"]

    /// Labels an earlier build wrote into the quota cache, read as the
    /// current name so an upgrade does not show them as unknown products
    /// until the next successful refresh.
    public static let legacyLabels = ["Build": "Grok Build"]

    /// Products shown under another product's name: Cursor was renamed Grok
    /// Build, so a split that still lists both draws one row. The label
    /// itself stays in caches and synced records.
    public static let displayLabels = ["Cursor": "Grok Build"]

    /// Every label a synced quota record may carry in a bucket's `shares`
    /// (`docs/device-sync-collections.md`, `quota`). A closed list on
    /// purpose: a publisher folds any other label into `other` before it
    /// leaves the Mac, and a reader folds any other label it receives the same
    /// way, so neither a provider's free text nor a misbehaving peer can put
    /// arbitrary words on another device's screen. None names an account,
    /// mailbox, organisation or project.
    ///
    /// Sources, each pinned by a test against the code that produces it:
    /// - Codex: the values of `CodexUsageGrouping.surfaceLabels`, plus its
    ///   `other` and `unknown`;
    /// - Grok / X Subscription: `displayOrder` (what
    ///   `GrokQuotaAdapter.productLabel(code:)` and the named cases of
    ///   `productLabel(_:)` produce) and the targets of `legacyLabels`;
    /// - Claude: the claude.ai "usage by product" rows the app recognises
    ///   (`QuotaProductHarnessTable`, `QuotaShareColors`).
    public static let syncLabels: [String] = [
        // Codex surfaces
        "Desktop app", "CLI", "Exec", "IDE extensions", "Web", "Mobile", "ChatGPT Work",
        "GitHub code review", "Integrations", "SDK", "Unknown",
        // Grok / X Subscription products
        "API", "Chat", "Imagine", "Voice", "Grok Build", "Grok Bot", "Bugbot", "Cursor",
        // Claude products
        "Claude Code", "Chats", "Cowork",
        // Catch-all
        other
    ]

    private static let canonicalByKey: [String: String] = {
        var map: [String: String] = [:]
        for label in syncLabels { map[label.lowercased()] = label }
        for (legacy, current) in legacyLabels { map[legacy.lowercased()] = current }
        return map
    }()

    /// The allow-listed spelling of `label` (case-insensitive, a legacy
    /// label read as today's), or nil when the label is not on the list.
    public static func syncLabel(_ label: String) -> String? {
        canonicalByKey[label.lowercased()]
    }

    /// `syncLabel(_:)`, with anything off the list folded into `other`.
    public static func syncLabelOrOther(_ label: String) -> String {
        syncLabel(label) ?? other
    }
}

/// A bucket's used percent broken down by product, ready to draw as the
/// "Used by product" line: one row per product, heaviest first, each with
/// a whole-number share of the pool and its fraction of what was used.
///
/// The whole numbers are apportioned (largest remainder) so they add up to
/// the rounded total — Claude's shares are the week's utilisation split by
/// product and rarely whole, and rounding each on its own made the parts
/// disagree with the sum (4.5 + 1.5 read as 5% · 2%).
public struct QuotaShareBreakdown: Equatable, Sendable {
    public struct Row: Equatable, Sendable {
        public let label: String
        /// Whole points of the pool this product used.
        public let points: Int
        /// Its share of what the pool has used, 0…1 — the segment's width.
        public let fraction: Double
        /// Used something, but less than half a point.
        public var isBelowOnePoint: Bool { points == 0 }

        public init(label: String, points: Int, fraction: Double) {
            self.label = label
            self.points = points
            self.fraction = fraction
        }
    }

    public let rows: [Row]

    /// `nil` when nothing was used: an empty breakdown draws nothing.
    public init?(shares: [QuotaBucketShare]) {
        var order: [String] = []
        var totals: [String: Double] = [:]
        for share in shares where share.usedPercent > 0 {
            let stored = QuotaShareVocabulary.legacyLabels[share.label] ?? share.label
            let label = QuotaShareVocabulary.displayLabels[stored] ?? stored
            if totals[label] == nil { order.append(label) }
            totals[label, default: 0] += share.usedPercent
        }
        let sum = totals.values.reduce(0, +)
        guard sum > 0 else { return nil }

        func rank(_ label: String) -> Int {
            QuotaShareVocabulary.displayOrder.firstIndex { $0.caseInsensitiveCompare(label) == .orderedSame }
                ?? QuotaShareVocabulary.displayOrder.count
        }
        let labels = order.enumerated().sorted { lhs, rhs in
            let (lu, ru) = (totals[lhs.element] ?? 0, totals[rhs.element] ?? 0)
            if lu != ru { return lu > ru }
            let (lr, rr) = (rank(lhs.element), rank(rhs.element))
            return lr == rr ? lhs.offset < rhs.offset : lr < rr
        }.map(\.element)

        let points = Self.apportion(labels.map { totals[$0] ?? 0 })
        rows = zip(labels, points).map { label, points in
            Row(label: label, points: points, fraction: (totals[label] ?? 0) / sum)
        }
    }

    /// Largest-remainder rounding: whole numbers that add up to the rounded
    /// sum, each within one of its exact value.
    package static func apportion(_ values: [Double]) -> [Int] {
        let target = Int(values.reduce(0, +).rounded())
        var floors = values.map { Int($0.rounded(.down)) }
        var missing = target - floors.reduce(0, +)
        let byRemainder = values.indices.sorted {
            let (l, r) = (values[$0] - Double(floors[$0]), values[$1] - Double(floors[$1]))
            return l == r ? $0 < $1 : l > r
        }
        var index = 0
        while missing > 0, !byRemainder.isEmpty {
            floors[byRemainder[index % byRemainder.count]] += 1
            missing -= 1
            index += 1
        }
        return floors
    }

    /// How many colours the product palette has. A client maps slot `n` to
    /// its own `n`th colour; the Mac's palette is `QuotaShareColors`.
    public static let colorSlotCount = 9

    /// Fixed slots by product name, across providers: a colour follows its
    /// product, never its rank. Claude Code and Grok Build share the first
    /// slot because they never appear in the same pool. Bugbot has the ninth
    /// slot to itself: the X Subscription's pool can name every other slot.
    private static let colorSlotByLabel: [String: Int] = [
        "claude code": 0, "grok build": 0,
        "cowork": 1, "grok bot": 1,
        "chats": 2, "api": 2,
        "imagine": 3,
        "chat": 4,
        "voice": 5,
        "cursor": 6, "other": 7,
        "bugbot": 8
    ]

    /// One palette slot (0..<`colorSlotCount`) per row, in the rows' order.
    /// A product without a fixed slot takes the first slot no other row in
    /// this pool uses, or Other's when every slot is taken.
    public static func colorSlots(for rows: [Row]) -> [Int] {
        var used = Set(rows.compactMap { colorSlotByLabel[$0.label.lowercased()] })
        return rows.map { row in
            if let fixed = colorSlotByLabel[row.label.lowercased()] { return fixed }
            let slot = (0..<colorSlotCount).first { !used.contains($0) } ?? colorSlotByLabel["other"]!
            used.insert(slot)
            return slot
        }
    }

    /// `colorSlots(for: rows)`.
    public var colorSlots: [Int] { Self.colorSlots(for: rows) }
}

/// Segment widths that fit `span` exactly: one point of gap between
/// segments while there is room for a point of colour in each, no gaps once
/// there is not, and never wider than the span either way.
public enum QuotaShareSegments {
    public static func layout(span: CGFloat, fractions: [Double]) -> (widths: [CGFloat], spacing: CGFloat) {
        guard span > 0, !fractions.isEmpty else { return (fractions.map { _ in 0 }, 0) }
        let gaps = CGFloat(fractions.count - 1)
        let spacing: CGFloat = span - gaps >= CGFloat(fractions.count) ? 1 : 0
        let content = max(0, span - gaps * spacing)
        let total = fractions.reduce(0, +)
        let widths = fractions.map { total > 0 ? content * CGFloat($0 / total) : 0 }
        return (widths, spacing)
    }

    /// Remaining mode: the products fill the empty part of a bar `width`
    /// wide, right-aligned, after a fill the bar drew `fillWidth` wide (at
    /// least one bar-height). Lay the rows out heaviest at the far end, i.e.
    /// `layout(span:fractions:)` over the rows reversed.
    public static func trackSpan(width: CGFloat, usedPercent: Double, fillWidth: CGFloat) -> CGFloat {
        let raw = width * CGFloat(max(0, min(100, usedPercent))) / 100
        return max(0, min(raw, width - fillWidth))
    }

    /// Used mode: a thin strip under the fill, as long as the fill and never
    /// shorter than `minimum` (the bar's height, which every fill is at
    /// least as wide as), rows in order from the leading edge.
    public static func stripSpan(width: CGFloat, usedPercent: Double, minimum: CGFloat) -> CGFloat {
        let raw = width * CGFloat(max(0, min(100, usedPercent))) / 100
        return min(width, max(minimum, raw))
    }
}

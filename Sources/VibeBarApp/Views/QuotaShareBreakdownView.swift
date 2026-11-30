import SwiftUI
import VibeBarCore

/// Colours for the products a quota pool is split by.
///
/// The forecast already owns blue (Surplus), green (Enough), orange (Watch)
/// and red (At risk), and the Used-mode fill is teal, so products draw from
/// the one family left — violet to magenta — and two neutrals. A colour
/// follows its product, never its rank: Claude Code and Grok Build share the
/// first slot because they never appear in the same pool.
enum QuotaShareColors {
    private static let slots: [(light: Color, dark: Color)] = [
        (Color(red: 0.357, green: 0.294, blue: 0.769), Color(red: 0.553, green: 0.498, blue: 0.941)),  // violet
        (Color(red: 0.769, green: 0.345, blue: 0.624), Color(red: 0.847, green: 0.447, blue: 0.714)),  // magenta
        (Color(red: 0.557, green: 0.494, blue: 0.878), Color(red: 0.663, green: 0.612, blue: 0.941)),  // light violet
        (Color(red: 0.871, green: 0.549, blue: 0.741), Color(red: 0.914, green: 0.639, blue: 0.804)),  // pink
        (Color(red: 0.239, green: 0.247, blue: 0.322), Color(red: 0.816, green: 0.824, blue: 0.863)),  // graphite
        (Color(red: 0.541, green: 0.553, blue: 0.612), Color(red: 0.604, green: 0.616, blue: 0.675)),  // slate
        (Color(red: 0.725, green: 0.737, blue: 0.776), Color(red: 0.431, green: 0.443, blue: 0.502)),  // light gray
        (Color(red: 0.659, green: 0.624, blue: 0.569), Color(red: 0.561, green: 0.529, blue: 0.482))   // warm gray
    ]

    /// Fixed slots by product name, across providers.
    private static let slotByLabel: [String: Int] = [
        "claude code": 0, "grok build": 0,
        "cowork": 1, "grok bot": 1,
        "chats": 2, "api": 2,
        "imagine": 3,
        "chat": 4,
        "voice": 5,
        "cursor": 6, "other": 7
    ]

    /// One colour per row, in the breakdown's order. A product without a
    /// fixed slot takes the first slot no other row in this pool uses.
    static func colors(for rows: [QuotaShareBreakdown.Row], scheme: ColorScheme) -> [Color] {
        var used = Set(rows.compactMap { slotByLabel[$0.label.lowercased()] })
        return rows.map { row in
            let slot: Int
            if let fixed = slotByLabel[row.label.lowercased()] {
                slot = fixed
            } else {
                slot = (0..<slots.count).first { !used.contains($0) } ?? slots.count - 1
                used.insert(slot)
            }
            return scheme == .dark ? slots[slot].dark : slots[slot].light
        }
    }
}

/// The product layer drawn inside a quota bar in Remaining mode: the empty
/// part of the bar is exactly what has been used, so it is split by product,
/// heaviest at the far end, translucent. It sits in the bar's clipped group
/// right after the fill, under every forecast layer — the confidence band,
/// the time-pace tick and the median tick draw over it unchanged.
struct QuotaProductTrackLayer {
    let breakdown: QuotaShareBreakdown
    /// The bucket's used percent, 0…100: the span the products fill.
    let usedPercent: Double

    /// `fillWidth` is the fill as the bar actually drew it — at least one
    /// bar-height wide — so the products start after its rounded end rather
    /// than over it.
    @ViewBuilder
    func body(width: CGFloat, height: CGFloat, fillWidth: CGFloat, scheme: ColorScheme) -> some View {
        let colors = QuotaShareColors.colors(for: breakdown.rows, scheme: scheme)
        let raw = width * CGFloat(max(0, min(100, usedPercent))) / 100
        let span = max(0, min(raw, width - fillWidth))
        let reversed = Array(breakdown.rows.enumerated().reversed())
        let layout = QuotaShareSegments.layout(span: span, fractions: reversed.map(\.element.fraction))
        HStack(spacing: layout.spacing) {
            ForEach(Array(reversed.enumerated()), id: \.element.element.label) { position, entry in
                Rectangle()
                    .fill(colors[entry.offset].opacity(0.5))
                    .frame(width: layout.widths[position])
            }
        }
        .frame(width: span, height: height, alignment: .trailing)
        .frame(width: width, height: height, alignment: .trailing)
        .accessibilityHidden(true)
    }
}

/// Used mode keeps the quota bar exactly as it is and puts the product split
/// in a thin strip right under the fill, the same length as the fill.
struct QuotaProductStrip: View {
    let breakdown: QuotaShareBreakdown
    let usedPercent: Double
    /// The bar's height: every bar draws its fill at least that wide, so the
    /// strip does too, or it would shrink to a few pixels under a full cap.
    let barHeight: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let colors = QuotaShareColors.colors(for: breakdown.rows, scheme: colorScheme)
        GeometryReader { proxy in
            let raw = proxy.size.width * CGFloat(max(0, min(100, usedPercent))) / 100
            let span = min(proxy.size.width, max(barHeight, raw))
            let layout = QuotaShareSegments.layout(span: span, fractions: breakdown.rows.map(\.fraction))
            HStack(spacing: layout.spacing) {
                ForEach(Array(breakdown.rows.enumerated()), id: \.element.label) { index, row in
                    Rectangle()
                        .fill(colors[index])
                        .frame(width: layout.widths[index])
                }
            }
            .frame(width: span, alignment: .leading)
            .clipShape(Capsule(style: .continuous))
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }
}

/// The legend under the bar: one dot, name and whole-number share per
/// product, wrapping onto as many lines as the width needs.
struct QuotaShareLegend: View {
    let breakdown: QuotaShareBreakdown
    let fontSize: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let colors = QuotaShareColors.colors(for: breakdown.rows, scheme: colorScheme)
        FlowLegend(spacing: 12, lineSpacing: 3) {
            ForEach(Array(breakdown.rows.enumerated()), id: \.element.label) { index, row in
                HStack(spacing: 4) {
                    Circle().fill(colors[index]).frame(width: 6, height: 6)
                    Text(row.label)
                        .foregroundStyle(.secondary)
                    Text(row.isBelowOnePoint
                         ? L10n.Quota.UsedByProduct.belowOne
                         : L10n.Common.percent(value: row.points))
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                }
                .font(.system(size: fontSize))
                .accessibilityElement(children: .combine)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.Quota.UsedByProduct.title)
    }
}

/// The provider page's form of the split: a small table rather than the
/// Overview's one-line legend. Per product, in the legend's colours and
/// order:
///
/// - **Window** — points of the whole window it used, the figure the
///   Overview legend prints, so the two pages agree at a glance;
/// - **Share** — its part of what the pool has used, with a bar in its
///   colour, which is what the segments under the quota bar draw;
/// - **Local ledger**, a sub-line under the product — what this Mac logged
///   for it since the window began, only for a product that is exactly one
///   local harness (`QuotaProductHarnessTable`) and only when that figure is
///   honest (`QuotaProductLocalUsage`); otherwise nothing.
///
/// No per-product pace: a product has no allowance of its own inside the
/// pool, so a verdict per product would invent a budget. The pool's pace and
/// forecast sit right above.
struct QuotaShareTable: View {
    let breakdown: QuotaShareBreakdown
    /// Local figures by product label, as `QuotaShareBreakdown` spells it.
    let localUsage: [String: QuotaProductLocalUsage]
    let fontSize: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let colors = QuotaShareColors.colors(for: breakdown.rows, scheme: colorScheme)
        let headerSize = max(8, fontSize - 2)
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
            GridRow {
                header(L10n.Quota.UsedByProduct.title, size: headerSize)
                header(L10n.Workbench.Usage.Quota.Column.window, size: headerSize)
                    .gridColumnAlignment(.trailing)
                header(L10n.Workbench.Usage.Tools.share, size: headerSize)
            }
            ForEach(Array(breakdown.rows.enumerated()), id: \.element.label) { index, row in
                GridRow(alignment: .firstTextBaseline) {
                    HStack(spacing: 5) {
                        Circle().fill(colors[index]).frame(width: 6, height: 6)
                        Text(row.label)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(row.isBelowOnePoint
                         ? L10n.Quota.UsedByProduct.belowOne
                         : L10n.Common.percent(value: row.points))
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                    HStack(spacing: 5) {
                        shareBar(fraction: row.fraction, color: colors[index])
                        Text(Self.percentOfUsed(row.fraction))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .frame(minWidth: fontSize * 2.4, alignment: .trailing)
                    }
                }
                .font(.system(size: fontSize))
                .accessibilityElement(children: .combine)
                // What this Mac logged for the product, under its name —
                // a sub-line rather than a fourth column, which the card's
                // width cannot hold without truncating.
                if let local = localUsage[row.label] {
                    GridRow {
                        HStack(spacing: 4) {
                            Text(L10n.Workbench.Status.localLedger)
                                .foregroundStyle(.tertiary)
                            Text(Self.localText(local))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        .font(.system(size: max(8, fontSize - 1)))
                        .lineLimit(1)
                        .padding(.leading, 11)
                        .padding(.top, -3)
                        .gridCellColumns(3)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(.top, 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.Quota.UsedByProduct.title)
    }

    private func header(_ text: String, size: CGFloat) -> some View {
        Text(text)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(.tertiary)
            .textCase(.uppercase)
            .tracking(0.4)
            .lineLimit(1)
    }

    private func shareBar(fraction: Double, color: Color) -> some View {
        let width: CGFloat = 40
        return ZStack(alignment: .leading) {
            Capsule(style: .continuous).fill(Color.primary.opacity(0.08))
            Capsule(style: .continuous)
                .fill(color)
                .frame(width: max(2, width * CGFloat(max(0, min(1, fraction)))))
        }
        .frame(width: width, height: 4)
        .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
        .accessibilityHidden(true)
    }

    /// Whole percent of what was used; a product that drew something but
    /// rounds to zero reads "<1%", as in the legend.
    static func percentOfUsed(_ fraction: Double) -> String {
        let percent = Int((fraction * 100).rounded())
        return percent == 0 && fraction > 0 ? L10n.Quota.UsedByProduct.belowOne : L10n.Common.percent(value: percent)
    }

    static func localText(_ usage: QuotaProductLocalUsage) -> String {
        let tokens = L10n.Usage.Activity.tokensShort(tokens: UsageFormatting.compactTokens(usage.tokens))
        guard let cost = usage.costUSD else { return tokens }
        return "\(tokens) · \(UsageFormatting.compactUSD(Int64((cost * 1_000_000).rounded())))"
    }
}

/// Wraps its children onto as many lines as the width needs.
private struct FlowLegend: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                y += lineHeight + lineSpacing
                x = 0
                lineHeight = 0
            }
            x += size.width + spacing
            widest = max(widest, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: proposal.width ?? widest, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                y += lineHeight + lineSpacing
                x = bounds.minX
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

/// The ChatGPT Agentic page's Codex usage split, under the weekly row: what
/// chatgpt.com's Usage › Analytics reports per calendar day, summed over the
/// weekly window's days so far (or the last seven days when the window is
/// not known), as shares of what was used — by feature, by model and, when
/// the bucket's own "Used by product" table is not already drawn above, by
/// surface. Every row comes precomputed from `QuotaUsageBreakdown`; the view
/// only folds long lists and picks colours.
struct CodexUsageBreakdownSection: View {
    let breakdown: QuotaUsageBreakdown
    /// False when the bucket's share table above already lists the surfaces.
    let showsSurfaces: Bool
    let fontSize: CGFloat
    let now: Date

    static let rowLimit = 6

    var body: some View {
        if let period = breakdown.displayPeriod {
            VStack(alignment: .leading, spacing: 6) {
                Text(caption(for: period))
                    .font(.system(size: max(8, fontSize - 1)))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if showsSurfaces {
                    QuotaShareFractionTable(title: L10n.Quota.UsedByProduct.title,
                                            rows: QuotaUsageBreakdown.folded(period.surfaces, limit: Self.rowLimit),
                                            fontSize: fontSize)
                }
                QuotaShareFractionTable(title: L10n.Workbench.Sessions.Fact.source,
                                        rows: QuotaUsageBreakdown.folded(period.features, limit: Self.rowLimit),
                                        fontSize: fontSize)
                QuotaShareFractionTable(title: L10n.Workbench.Usage.Speed.byModel,
                                        rows: QuotaUsageBreakdown.folded(period.models, limit: Self.rowLimit),
                                        fontSize: fontSize)
            }
            .padding(.vertical, 2)
        }
    }

    /// "Daily · Nov 24 – Nov 30", plus the stale age when this is a kept copy.
    private func caption(for period: QuotaUsageBreakdown.Period) -> String {
        let kind = period.kind == .currentWindow ? L10n.Usage.Trend.granularityDaily : L10n.Cost.Timeframe.week
        var parts = [kind, Self.dayRange(period)]
        if breakdown.isStale {
            parts.append(L10n.Quota.Freshness.staleUpdatedAgo(
                age: QuotaFreshnessLabel.compactAge(max(0, now.timeIntervalSince(breakdown.fetchedAt)))))
        }
        return parts.joined(separator: " · ")
    }

    static func dayRange(_ period: QuotaUsageBreakdown.Period) -> String {
        let first = CodexUsageBreakdownSummarizer.noonUTC(of: period.firstDay)
        let last = CodexUsageBreakdownSummarizer.noonUTC(of: period.lastDay)
        switch (first, last) {
        case let (first?, last?) where period.firstDay != period.lastDay:
            return "\(AppLocale.string(first, template: "MMMd")) – \(AppLocale.string(last, template: "MMMd"))"
        case let (first?, _):
            return AppLocale.string(first, template: "MMMd")
        default:
            return period.firstDay
        }
    }
}

/// One dimension of a usage split as a small table: a dot and name per row
/// and its share of what was used, with a bar — `QuotaShareTable`'s Share
/// column on its own, for splits that have no window points.
struct QuotaShareFractionTable: View {
    let title: String
    let rows: [QuotaUsageBreakdown.Row]
    let fontSize: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if !rows.isEmpty {
            let colors = Self.colors(for: rows, scheme: colorScheme)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                GridRow {
                    Text(title)
                        .font(.system(size: max(8, fontSize - 2), weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .textCase(.uppercase)
                        .tracking(0.4)
                        .lineLimit(1)
                        .gridCellColumns(2)
                }
                ForEach(Array(rows.enumerated()), id: \.element.label) { index, row in
                    GridRow(alignment: .firstTextBaseline) {
                        HStack(spacing: 5) {
                            Circle().fill(colors[index]).frame(width: 6, height: 6)
                            Text(row.label)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(row.members.joined(separator: ", "))
                        HStack(spacing: 5) {
                            bar(fraction: row.fraction, color: colors[index])
                            Text(QuotaShareTable.percentOfUsed(row.fraction))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .frame(minWidth: fontSize * 2.4, alignment: .trailing)
                        }
                    }
                    .font(.system(size: fontSize))
                    .accessibilityElement(children: .combine)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(title)
        }
    }

    /// The share palette, by label, as the bucket's own split picks it.
    static func colors(for rows: [QuotaUsageBreakdown.Row], scheme: ColorScheme) -> [Color] {
        let shareRows = rows.map { QuotaShareBreakdown.Row(label: $0.label, points: 0, fraction: $0.fraction) }
        return QuotaShareColors.colors(for: shareRows, scheme: scheme)
    }

    private func bar(fraction: Double, color: Color) -> some View {
        let width: CGFloat = 40
        return ZStack(alignment: .leading) {
            Capsule(style: .continuous).fill(Color.primary.opacity(0.08))
            Capsule(style: .continuous)
                .fill(color)
                .frame(width: max(2, width * CGFloat(max(0, min(1, fraction)))))
        }
        .frame(width: width, height: 4)
        .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
        .accessibilityHidden(true)
    }
}

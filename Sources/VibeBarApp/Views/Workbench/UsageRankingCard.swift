import SwiftUI
import VibeBarCore

/// The top six projects or models by tokens, cost or requests, each a share
/// bar with its amounts, then one line for everything past them.
///
/// `Equatable` with only value inputs, so a snapshot that leaves this
/// ranking unchanged does not re-lay it out. All three orderings arrive in
/// the snapshot, so switching the metric is a state change and no read.
struct UsageRankingCard: View, Equatable {
    enum Kind: Equatable {
        case projects
        case models
    }

    let density: Theme.Density
    let kind: Kind
    let rankings: UsageDashboardSnapshot.RankingSet

    @State private var metric: UsageMetric = .tokens

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.density == rhs.density && lhs.kind == rhs.kind && lhs.rankings == rhs.rankings
    }

    private var ranking: UsageDashboardSnapshot.Ranking { rankings[metric] }

    private var title: String {
        kind == .projects ? L10n.Usage.Breakdown.projects : L10n.Usage.Breakdown.models
    }

    private var tint: Color {
        kind == .projects ? WorkbenchPorcelain.accent : .teal
    }

    var body: some View {
        CardShell(density: density, spacing: 12) {
            UsageCardHeader(density: density, title: title, subtitle: ranking.metricTotal > 0 ? total : nil) {
                UsagePillPicker(
                    options: UsageMetric.rankingOrder,
                    title: \.title,
                    selection: $metric,
                    accessibilityLabel: L10n.Workbench.Usage.Ranking.metricLabel
                )
            }
            if ranking.rows.isEmpty {
                UsageEmptyMessage(
                    density: density,
                    text: kind == .projects
                        ? L10n.Workbench.Usage.Ranking.emptyProjects
                        : L10n.Workbench.Usage.Ranking.emptyModels,
                    systemImage: kind == .projects ? "folder" : "cpu"
                )
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(ranking.rows) { row in
                        rankingRow(row)
                    }
                }
                if ranking.remainderCount > 0 {
                    Text(L10n.Workbench.Usage.Ranking.more(
                        count: ranking.remainderCount,
                        tokens: remainder
                    ))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                }
            }
            // Greedy tail: beside a taller card the surface stretches to the
            // row's height instead of stopping short of its neighbour.
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func rankingRow(_ row: UsageDashboardSnapshot.RankingRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: kind == .projects ? "folder" : "cpu")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 14)
                Text(row.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.id)
                Spacer(minLength: 8)
                Text(primary(row))
                    .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                Text(secondary(row))
                    .font(.system(size: 11, design: .rounded).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 50, alignment: .trailing)
            }
            HStack(spacing: 8) {
                Color.clear.frame(width: 14, height: 1)
                UsageShareBar(fraction: row.share, tint: tint.opacity(0.85), height: 5)
                Text(UsageDashboardFormat.percent(row.share))
                    .font(.system(size: 10, design: .rounded).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .frame(minWidth: 34, alignment: .trailing)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var total: String {
        switch metric {
        case .tokens: UsageDashboardFormat.tokens(ranking.totalTokens)
        case .cost: UsageFormatting.compactUSD(ranking.totalCostMicros)
        case .requests: L10n.Usage.requestCount(count: AppLocale.number(ranking.totalRequests))
        }
    }

    private var remainder: String {
        switch metric {
        case .tokens: UsageDashboardFormat.tokens(ranking.remainderTokens)
        case .cost: UsageFormatting.compactUSD(ranking.remainderCostMicros)
        case .requests: L10n.Usage.requestCount(count: AppLocale.number(ranking.remainderRequests))
        }
    }

    /// The ranked amount first, tokens (or cost, when ranking by tokens)
    /// beside it.
    private func primary(_ row: UsageDashboardSnapshot.RankingRow) -> String {
        switch metric {
        case .tokens: UsageDashboardFormat.tokens(row.tokens)
        case .cost: UsageDashboardFormat.cost(row.costMicros)
        case .requests: AppLocale.number(row.requests)
        }
    }

    private func secondary(_ row: UsageDashboardSnapshot.RankingRow) -> String {
        switch metric {
        case .tokens: UsageDashboardFormat.cost(row.costMicros)
        case .cost, .requests: UsageDashboardFormat.tokens(row.tokens)
        }
    }
}

extension UsageMetric {
    /// The order the pickers list the metrics in.
    static let rankingOrder: [UsageMetric] = [.tokens, .cost, .requests]

    var title: String {
        switch self {
        case .tokens: L10n.Usage.Tokens.title
        case .cost: L10n.Cost.title
        case .requests: L10n.Usage.Breakdown.requests
        }
    }

    func format(_ value: Double) -> String {
        switch self {
        case .tokens: UsageDashboardFormat.tokens(Int64(value.rounded()))
        case .cost: UsageFormatting.compactUSD(Int64(value.rounded()))
        case .requests: AppLocale.number(Int(value.rounded()))
        }
    }
}

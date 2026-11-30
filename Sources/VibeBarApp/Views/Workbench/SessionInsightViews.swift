import SwiftUI
import VibeBarCore

/// The strip above the session list: the status filter, the "Waiting for
/// me" group, and the work-mix and project-suggestion popovers.
///
/// Everything it draws was computed by `SessionInsightsController` off the
/// main actor; `body` only reads published values. It is absent while every
/// feature it serves is switched off.
struct SessionInsightBar: View {
    let density: Theme.Density
    @ObservedObject var insights: SessionInsightsController
    @State private var showsWaiting = true
    @State private var showsCategories = false
    @State private var showsSuggestions = false

    private var settings: ModelInsightSettings { insights.settings }

    var body: some View {
        if settings.sessionStatusEnabled || settings.workCategoriesEnabled || settings.projectAttributionEnabled {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if settings.sessionStatusEnabled { statusMenu }
                    if settings.workCategoriesEnabled { categoriesButton }
                    if settings.projectAttributionEnabled { suggestionsButton }
                    Spacer(minLength: 0)
                }
                if settings.sessionStatusEnabled, !insights.waiting.isEmpty { waitingGroup }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .onAppear { insights.pageAppeared() }
            .onDisappear { insights.pageDisappeared() }
        }
    }

    // MARK: Status

    private var statusMenu: some View {
        Menu {
            Button(SessionInsightStrings.statusAll) { insights.statusFilter = nil }
            Divider()
            filterButton(.needsMe, title: SessionInsightStrings.statusNeedsMe, systemImage: "person.crop.circle.badge.exclamationmark")
            ForEach(SessionAttentionState.allCases, id: \.self) { state in
                filterButton(.state(state), title: SessionInsightStrings.status(state), systemImage: SessionInsightStrings.statusSymbol(state))
            }
            filterButton(.uncertain, title: SessionInsightStrings.uncertain, systemImage: "questionmark.circle")
        } label: {
            Label(filterTitle, systemImage: "line.3.horizontal.decrease.circle")
                .font(.system(size: max(11, density.subtitleFontSize - 1)))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func filterButton(_ filter: SessionInsightsController.StatusFilter, title: String, systemImage: String) -> some View {
        let count = insights.statusCounts[filter] ?? 0
        return Button {
            insights.statusFilter = filter
        } label: {
            Label("\(title) (\(count))", systemImage: insights.statusFilter == filter ? "checkmark" : systemImage)
        }
    }

    private var filterTitle: String {
        switch insights.statusFilter {
        case nil: SessionInsightStrings.statusFilter
        case .needsMe: SessionInsightStrings.statusNeedsMe
        case let .state(state): SessionInsightStrings.status(state)
        case .uncertain: SessionInsightStrings.uncertain
        }
    }

    private var waitingGroup: some View {
        DisclosureGroup(isExpanded: $showsWaiting) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(insights.waiting.prefix(8)) { item in
                    SessionWaitingRow(density: density, item: item) { insights.select(item.summary) }
                }
            }
        } label: {
            Text(SessionInsightStrings.waitingGroup(count: insights.waiting.count))
                .font(.system(size: max(10, density.subtitleFontSize - 2), weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Popovers

    private var categoriesButton: some View {
        Button {
            showsCategories.toggle()
        } label: {
            Label(SessionInsightStrings.categoryButton, systemImage: "chart.pie")
                .font(.system(size: max(11, density.subtitleFontSize - 1)))
        }
        .buttonStyle(.borderless)
        .popover(isPresented: $showsCategories, arrowEdge: .bottom) {
            SessionWorkCategoryCard(insights: insights)
                .frame(width: 380)
                .padding(14)
                .vibeBarNoInitialFocus()
        }
    }

    private var suggestionsButton: some View {
        Button {
            showsSuggestions.toggle()
        } label: {
            Label(SessionInsightStrings.suggestionsButton(count: insights.suggestions.count), systemImage: "folder.badge.questionmark")
                .font(.system(size: max(11, density.subtitleFontSize - 1)))
        }
        .buttonStyle(.borderless)
        .popover(isPresented: $showsSuggestions, arrowEdge: .bottom) {
            ProjectSuggestionList(insights: insights)
                .frame(width: 420)
                .padding(14)
                .vibeBarNoInitialFocus()
        }
    }
}

private struct SessionWaitingRow: View {
    let density: Theme.Density
    let item: SessionInsightsController.WaitingItem
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 6) {
                Image(systemName: SessionInsightStrings.statusSymbol(item.verdict.state))
                    .foregroundStyle(item.verdict.state == .waitingApproval ? .orange : .accentColor)
                    .frame(width: 14)
                Text(SessionDisplayTitle.resolve(summary: item.summary, listingTitle: nil) ?? item.summary.sessionID)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Text(item.summary.effectiveHarness.displayName)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .font(.system(size: max(11, density.subtitleFontSize - 1)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(SessionInsightStrings.status(item.verdict.state) + " · "
              + (item.verdict.source == .model ? SessionInsightStrings.byModel : SessionInsightStrings.byRules))
    }
}

/// Spend and tokens by kind of work, over the sessions in the list.
struct SessionWorkCategoryCard: View {
    @ObservedObject var insights: SessionInsightsController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(SessionInsightStrings.categoryTitle)
                .font(.headline)
            if let report = insights.categoryReport, !report.rows.isEmpty {
                ForEach(report.rows) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(SessionInsightStrings.category(row.category))
                                .font(.system(size: 12, weight: .medium))
                            Spacer()
                            Text(Self.usd(row.costUSD) + (row.costIsLowerBound ? "+" : ""))
                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        }
                        ProgressView(value: report.totalCostUSD > 0 ? row.costUSD / report.totalCostUSD : 0)
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                        HStack(spacing: 8) {
                            Text(SessionInsightStrings.sessions(row.sessions))
                            Text(UsageFormatting.compactTokens(Int64(row.tokens)))
                            if row.estimated > 0 { Text(SessionInsightStrings.estimated(row.estimated)) }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
                Divider()
                Text(SessionInsightStrings.categoryCoverage(judged: insights.categoryCoverage.judged, total: insights.categoryCoverage.total))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if report.rows.contains(where: \.costIsLowerBound) {
                    Text(SessionInsightStrings.lowerBound)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Text(SessionInsightStrings.estimateNote)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(SessionInsightStrings.categoryEmpty)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    static func usd(_ value: Double) -> String {
        UsageFormatting.formatMicroUSD(Int64((value * 1_000_000).rounded()))
    }
}

/// Suggested projects for sessions started outside any project, each to
/// accept or ignore.
struct ProjectSuggestionList: View {
    @ObservedObject var insights: SessionInsightsController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(SessionInsightStrings.suggestionsTitle)
                .font(.headline)
            Text(SessionInsightStrings.suggestionsIntro)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if insights.suggestions.isEmpty {
                Text(SessionInsightStrings.noSuggestions)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(insights.suggestions) { item in row(item) }
                    }
                }
                .frame(maxHeight: 360)
            }
        }
    }

    private func row(_ item: SessionInsightsController.SuggestionItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(SessionDisplayTitle.resolve(summary: item.summary, listingTitle: nil) ?? item.summary.sessionID)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
            HStack(spacing: 4) {
                Text(item.suggestion.isUncertain
                     ? SessionInsightStrings.uncertain + " · " + item.suggestion.project.name
                     : SessionInsightStrings.probably(item.suggestion.project.name))
                    .font(.caption)
                Spacer()
                Button(SessionInsightStrings.ignore) { insights.ignore(item) }
                    .buttonStyle(.vibeBar)
                Button(SessionInsightStrings.accept) { insights.accept(item) }
                    .buttonStyle(.vibeBar)
                    .disabled(item.suggestion.isUncertain)
            }
            Text(SessionInsightStrings.reason(item.suggestion.reason))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }
}

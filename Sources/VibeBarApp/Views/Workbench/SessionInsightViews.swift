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
            Button(L10n.Workbench.Sessions.Insights.Status.all) { insights.statusFilter = nil }
            Divider()
            filterButton(.needsMe, title: L10n.Workbench.Sessions.Insights.Status.needsMe, systemImage: "person.crop.circle.badge.exclamationmark")
            ForEach(SessionAttentionState.allCases, id: \.self) { state in
                filterButton(.state(state), title: SessionInsightLabels.status(state), systemImage: SessionInsightLabels.statusSymbol(state))
            }
            filterButton(.uncertain, title: L10n.Workbench.Sessions.Insights.Status.uncertain, systemImage: "questionmark.circle")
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
        case nil: L10n.Workbench.Sessions.Insights.Status.filter
        case .needsMe: L10n.Workbench.Sessions.Insights.Status.needsMe
        case let .state(state): SessionInsightLabels.status(state)
        case .uncertain: L10n.Workbench.Sessions.Insights.Status.uncertain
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
            Text(L10n.Workbench.Sessions.Insights.Status.groupTitle(count: insights.waiting.count))
                .font(.system(size: max(10, density.subtitleFontSize - 2), weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Popovers

    private var categoriesButton: some View {
        Button {
            showsCategories.toggle()
        } label: {
            Label(L10n.Workbench.Sessions.Insights.Category.button, systemImage: "chart.pie")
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
            Label(L10n.Workbench.Sessions.Insights.Project.button(count: insights.suggestions.count), systemImage: "folder.badge.questionmark")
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
                Image(systemName: SessionInsightLabels.statusSymbol(item.verdict.state))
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
        .help(SessionInsightLabels.status(item.verdict.state) + " · "
              + (item.verdict.source == .model ? L10n.Workbench.Sessions.Insights.Status.byModel : L10n.Workbench.Sessions.Insights.Status.byRules))
    }
}

/// Spend and tokens by kind of work, over the sessions in the list.
struct SessionWorkCategoryCard: View {
    @ObservedObject var insights: SessionInsightsController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.Workbench.Sessions.Insights.Category.title)
                .font(.headline)
            if let report = insights.categoryReport, !report.rows.isEmpty {
                ForEach(report.rows) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(SessionInsightLabels.category(row.category))
                                .font(.system(size: 12, weight: .medium))
                            Spacer()
                            Text(Self.usd(row.costUSD) + (row.costIsLowerBound ? "+" : ""))
                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        }
                        ProgressView(value: report.totalCostUSD > 0 ? row.costUSD / report.totalCostUSD : 0)
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                        HStack(spacing: 8) {
                            Text(L10n.Workbench.Usage.Count.sessions(count: row.sessions))
                            Text(UsageFormatting.compactTokens(Int64(row.tokens)))
                            if row.estimated > 0 { Text(L10n.Workbench.Sessions.Insights.Category.estimated(count: row.estimated)) }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
                Divider()
                Text(L10n.Workbench.Sessions.Insights.Category.coverage(judged: insights.categoryCoverage.judged, total: insights.categoryCoverage.total))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if report.rows.contains(where: \.costIsLowerBound) {
                    Text(L10n.Workbench.Sessions.Insights.Category.lowerBound)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Text(L10n.Workbench.Sessions.Insights.Category.estimateNote)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(L10n.Workbench.Sessions.Insights.Category.empty)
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
            Text(L10n.Workbench.Sessions.Insights.Project.title)
                .font(.headline)
            Text(L10n.Workbench.Sessions.Insights.Project.intro)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if insights.suggestions.isEmpty {
                Text(L10n.Workbench.Sessions.Insights.Project.`none`)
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
                     ? L10n.Workbench.Sessions.Insights.Status.uncertain + " · " + item.suggestion.project.name
                     : L10n.Workbench.Sessions.Insights.Project.suggestion(project: item.suggestion.project.name))
                    .font(.caption)
                Spacer()
                Button(L10n.Workbench.Sessions.Insights.Project.ignore) { insights.ignore(item) }
                    .buttonStyle(.vibeBar)
                Button(L10n.Workbench.Sessions.Insights.Project.accept) { insights.accept(item) }
                    .buttonStyle(.vibeBar)
                    .disabled(item.suggestion.isUncertain)
            }
            Text(SessionInsightLabels.reason(item.suggestion.reason))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }
}

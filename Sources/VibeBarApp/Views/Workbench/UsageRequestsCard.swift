import SwiftUI
import VibeBarCore

/// The request log the previous page's Requests tab held: every ledger row in
/// the query, newest first, paged with the ledger's keyset cursor. The only
/// per-request view on the page — the cards above aggregate the same rows.
///
/// The search field narrows the log by model, harness, project and session
/// title (`UsageRequestSearchPlan`); its text lives in the field's own state
/// and reaches the model debounced, so typing re-renders the field and not
/// the rows. Export writes what the filters and the search select.
struct UsageRequestsCard: View {
    let density: Theme.Density
    let model: UsageStatsViewModel

    private static var timeFormatter: DateFormatter { AppLocale.dateFormatter(template: "MMMdHHmmss") }
    static let speedWidth: CGFloat = 76
    static let firstTokenWidth: CGFloat = 74

    var body: some View {
        CardShell(density: density, spacing: 8) {
            UsageCardHeader(density: density, title: L10n.Usage.Breakdown.requests) {
                HStack(spacing: 8) {
                    if model.requestTotal > 0 {
                        Text(model.isSearchingRequests
                            ? L10n.Workbench.Usage.Requests.matches(count: AppLocale.number(model.requestTotal))
                            : L10n.Usage.requestCount(count: AppLocale.number(model.requestTotal)))
                            .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    UsageRequestSearchField(model: model)
                    Toggle(isOn: Binding(get: { model.showsFailedOnly }, set: { model.setShowsFailedOnly($0) })) {
                        Label(L10n.Workbench.Usage.Requests.failedOnly, systemImage: "exclamationmark.triangle")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .tint(.red)
                    .help(L10n.Workbench.Usage.Requests.failedOnlyHelp)
                    if model.isExportingRequests {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Button {
                                model.cancelExport()
                            } label: {
                                Label(L10n.Workbench.Usage.Export.cancel, systemImage: "xmark.circle")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .buttonStyle(WorkbenchPillButtonStyle())
                            .help(L10n.Workbench.Usage.Export.running)
                        }
                    } else {
                        Button {
                            model.exportRequestsCSV()
                        } label: {
                            Label(L10n.Workbench.Usage.Export.button, systemImage: "square.and.arrow.up")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .buttonStyle(WorkbenchPillButtonStyle())
                        .disabled(!model.isLedgerAvailable)
                        .help(L10n.Workbench.Usage.Export.help)
                    }
                }
            }
            if let notice = model.requestNotice {
                Text(notice)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if model.showsFailedOnly, model.snapshot.hero.unlistedFailedRequests > 0 {
                Text(L10n.Workbench.Usage.Requests.failedUnlisted(
                    count: model.snapshot.hero.unlistedFailedRequests
                ))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            }
            if model.requestRows.isEmpty {
                if model.isLoadingRequests {
                    VStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        if model.isSearchingRequests {
                            Text(L10n.Workbench.Usage.Requests.searching)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 60)
                } else if model.isSearchingRequests, model.hasMoreRequests {
                    // The scan budget paused the search, it did not finish:
                    // say how far it got, not that nothing matches.
                    UsageEmptyMessage(density: density, text: searchPausedText, systemImage: "magnifyingglass")
                    moreButton
                } else if model.isSearchingRequests {
                    UsageEmptyMessage(density: density, text: L10n.Workbench.Usage.Requests.noMatches, systemImage: "magnifyingglass")
                } else if model.showsFailedOnly {
                    UsageEmptyMessage(density: density, text: L10n.Workbench.Usage.Requests.noFailed, systemImage: "checkmark.circle")
                } else {
                    UsageEmptyMessage(density: density, text: L10n.Usage.Table.emptyRequests, systemImage: "list.bullet.rectangle")
                }
            } else {
                header
                LazyVStack(spacing: 0) {
                    ForEach(model.requestRows) { row in
                        UsageRequestRowView(
                            row: row,
                            time: Self.timeFormatter.string(from: row.date),
                            sessionTitle: row.sessionId.flatMap { model.requestSessions[$0]?.title },
                            device: row.deviceID.flatMap { model.requestDeviceNames[$0] }
                        )
                        .equatable()
                    }
                }
                HStack {
                    Text(model.isSearchingRequests
                        ? L10n.Workbench.Usage.Requests.matches(count: AppLocale.number(model.requestRows.count))
                        : L10n.Workbench.Usage.Recent.showing(
                            shown: AppLocale.number(model.requestRows.count),
                            total: AppLocale.number(max(model.requestTotal, model.requestRows.count))
                        ))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    Spacer()
                    if model.hasMoreRequests { moreButton }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onAppear { model.loadRequestsIfNeeded() }
    }

    private var searchPausedText: String {
        if let date = model.searchedBackTo {
            return L10n.Workbench.Usage.Requests.searchedBackTo(date: Self.timeFormatter.string(from: date))
        }
        return L10n.Workbench.Usage.Requests.searchedRows(count: AppLocale.number(model.searchedRows))
    }

    private var moreButton: some View {
        Button {
            model.loadMoreRequests()
        } label: {
            Text(moreTitle)
                .font(.system(size: 11, weight: .semibold))
        }
        .buttonStyle(WorkbenchPillButtonStyle())
        .disabled(model.isLoadingRequests)
    }

    private var moreTitle: String {
        if model.isSearchingRequests {
            return model.isLoadingRequests ? L10n.Workbench.Usage.Requests.searching : L10n.Workbench.Usage.Requests.searchFurther
        }
        return model.isLoadingRequests
            ? L10n.Usage.Table.loadingMore
            : L10n.Usage.Table.loadMore(remaining: max(0, model.requestTotal - model.requestRows.count))
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(L10n.Usage.Table.Column.time).frame(width: 118, alignment: .leading)
            Text(L10n.Usage.Table.Column.harness).frame(width: 120, alignment: .leading)
            Text(L10n.Usage.Table.Column.model).frame(maxWidth: .infinity, alignment: .leading)
            Text(L10n.Usage.Tokens.input).frame(width: 62, alignment: .trailing)
            Text(L10n.Usage.Tokens.output).frame(width: 58, alignment: .trailing)
            Text(L10n.Usage.Mix.Flow.cache).frame(width: 74, alignment: .trailing)
            UsageHelpLabel(
                title: L10n.Usage.Table.Column.speed,
                help: [L10n.Usage.Table.speedHelp, L10n.Workbench.Usage.Requests.Speed.kindsHelp].joined(separator: "\n\n")
            )
            .frame(width: Self.speedWidth, alignment: .trailing)
            UsageHelpLabel(title: L10n.Usage.Table.Column.firstToken, help: L10n.Usage.Table.firstTokenHelp)
                .frame(width: Self.firstTokenWidth, alignment: .trailing)
            Text(L10n.Cost.title).frame(width: 64, alignment: .trailing)
        }
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundStyle(.tertiary)
        .lineLimit(1)
        .padding(.horizontal, 6)
    }
}

/// The search box. Its text is this view's state; the model hears about it
/// through `setRequestSearch`, which debounces.
private struct UsageRequestSearchField: View {
    let model: UsageStatsViewModel
    @State private var text = ""

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
            TextField(L10n.Workbench.Usage.Requests.searchPlaceholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .frame(width: 190)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.Common.clear)
            }
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 24)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.05)))
        .help(L10n.Workbench.Usage.Requests.searchHelp)
        .onAppear { text = model.appliedRequestSearch }
        .onChange(of: text) { _, value in model.setRequestSearch(value) }
    }
}

private struct UsageRequestRowView: View, Equatable {
    let row: UsageRequestRow
    let time: String
    let sessionTitle: String?
    /// Which device it ran on, while more than one is in view.
    let device: String?

    private var isFailed: Bool { row.status == .failed }

    private var speedText: String {
        guard let speed = row.outputTokensPerSecond else { return UsageDashboardFormat.speed(nil) }
        return (row.speedKind?.prefix ?? "") + UsageDashboardFormat.speed(speed)
    }

    private var speedHelp: String? {
        switch row.speedKind {
        case .measured: L10n.Workbench.Usage.Requests.Speed.measured
        case .estimated: L10n.Workbench.Usage.Requests.Speed.estimated
        case .lowerBound: L10n.Workbench.Usage.Requests.Speed.lowerBound
        case nil: nil
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(time)
                .foregroundStyle(.secondary)
                .frame(width: 118, alignment: .leading)
            HStack(spacing: 5) {
                HarnessBrandIconView(harness: row.harness, size: 11, brandColored: true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(row.harness.displayName)
                    if let device {
                        Text(device)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                            .help(device)
                    }
                }
                .lineLimit(1)
            }
            .frame(width: 120, alignment: .leading)
            if isFailed {
                Text(L10n.Workbench.Sessions.Step.failed)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(Color.red)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.red.opacity(0.12)))
                    .help(L10n.Workbench.Usage.Requests.failedOnlyHelp)
            }
            Text(UsageDashboardFormat.modelName(row.model))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(sessionTitle.map { row.model + "\n" + L10n.Workbench.Usage.Requests.sessionHelp(title: $0) } ?? row.model)
            Text(UsageDashboardFormat.tokens(row.freshInput)).frame(width: 62, alignment: .trailing)
            Text(UsageDashboardFormat.tokens(row.output)).frame(width: 58, alignment: .trailing)
            Text(UsageDashboardFormat.tokens(row.cacheRead + row.cacheCreation)).frame(width: 74, alignment: .trailing)
            Text(speedText)
                .foregroundStyle(row.speedKind == .measured ? Color.primary : Color.secondary)
                .frame(width: UsageRequestsCard.speedWidth, alignment: .trailing)
                .help(speedHelp ?? "")
            Text(UsageDashboardFormat.firstToken(milliseconds: row.firstTokenMs))
                .foregroundStyle(row.firstTokenMs == nil ? Color.secondary : Color.primary)
                .frame(width: UsageRequestsCard.firstTokenWidth, alignment: .trailing)
            Text(isFailed ? "—" : (row.costMicros.map(UsageFormatting.compactUSD) ?? L10n.Usage.Table.unpriced))
                .foregroundStyle(isFailed ? Color.secondary : (row.costMicros == nil ? Color.orange : Color.primary))
                .frame(width: 64, alignment: .trailing)
        }
        .font(.system(size: 11, design: .rounded).monospacedDigit())
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(isFailed ? RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.red.opacity(0.06)) : nil)
    }
}

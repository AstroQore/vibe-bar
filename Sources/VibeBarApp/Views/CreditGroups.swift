import SwiftUI
import VibeBarCore

/// The small capitals over a group of quota rows ("DUET"), and over a group
/// of balances.
struct QuotaGroupHeading: View {
    let title: String
    let density: Theme.Density

    var body: some View {
        Text(title)
            .font(.system(size: max(9, density.subtitleFontSize - 1), weight: .semibold))
            .foregroundStyle(.tertiary)
            .textCase(.uppercase)
            .tracking(0.4)
    }
}

/// One named group inside a quota card: separator, heading, rows.
struct QuotaGroupSection<Content: View>: View {
    let title: String
    let density: Theme.Density
    /// Off for the first thing under a card's own header.
    var showsSeparator = true
    /// The spacing of the stack this section sits in. The section makes up
    /// the difference, so groups are equally far apart in every card.
    var parentSpacing: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: density.bucketGroupSpacing) {
            if showsSeparator {
                Divider()
                    .opacity(0.18)
                    .padding(.vertical, 1)
            }
            VStack(alignment: .leading, spacing: density.bucketRowSpacing) {
                QuotaGroupHeading(title: title, density: density)
                content
            }
        }
        .padding(.top, showsSeparator ? density.bucketGroupSpacing - parentSpacing : 0)
    }
}

/// A figure without a total: a wallet balance, a spend against its cap.
struct CreditAmountRow: View {
    let label: String
    let value: String
    let density: Theme.Density
    var isCompact = false

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
            Spacer()
            Text(value)
                .fontWeight(.semibold)
                .monospacedDigit()
        }
        .font(.system(size: density.bucketTitleFontSize - (isCompact ? 2 : 1)))
    }
}

/// A line of small print inside a balance group.
struct CreditCaption: View {
    let text: String
    let density: Theme.Density

    var body: some View {
        Text(text)
            .font(.system(size: density.resetCountdownFontSize).monospacedDigit())
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// API platform balances: one group per account, its balance first, then its
/// grants. A grant with a total goes to `row`, the card's own quota row, so
/// it is drawn as the windows above it are.
struct APICreditGroups<Row: View, Footer: View>: View {
    let credits: APICredits
    let density: Theme.Density
    /// Off on misc cards, whose rows carry no forecast.
    let tracksForecast: Bool
    var isCompact = false
    var showsFirstSeparator = true
    let parentSpacing: CGFloat
    @ViewBuilder let row: (CreditQuotaRow) -> Row
    /// Status lines about the whole reading, under the last group.
    @ViewBuilder let footer: Footer

    @EnvironmentObject private var settingsStore: SettingsStore
    @State private var prepared: APICreditDisplayCache.Reading?
    @State private var expanded = false

    private struct RefreshKey: Equatable {
        let credits: APICredits
        let tracksForecast: Bool
    }

    var body: some View {
        let hidesMoney = settingsStore.settings.costData.privacyModeEnabled
        let reading = prepared
            ?? APICreditDisplayCache.shared.preparedReading(for: credits, tracksForecast: tracksForecast)
        let rows = reading?.displayed(hidesMoney: hidesMoney)
        let groups = (expanded ? rows?.expanded : rows?.collapsed) ?? []
        let saysNoData = rows != nil && groups.isEmpty && !hidesMoney && credits.source == .consoleSession
        VStack(alignment: .leading, spacing: parentSpacing) {
            if saysNoData {
                section(L10n.Quota.Wallet.apiBalance, isFirst: true) {
                    CreditCaption(text: L10n.Common.noData, density: density)
                    footer
                }
            }
            ForEach(groups) { group in
                section(title(of: group), isFirst: group.id == groups.first?.id) {
                    ForEach(group.rows) { content($0) }
                    if group.id == groups.last?.id {
                        if let more = rows?.more, !more.isEmpty { moreButton(count: more.count) }
                        footer
                    }
                }
            }
        }
        // With nothing to say, take back the gap the parent stack leaves.
        .padding(.top, groups.isEmpty && !saysNoData ? -parentSpacing : 0)
        .task(id: RefreshKey(credits: credits, tracksForecast: tracksForecast)) { await prepare() }
    }

    private func section<Content: View>(
        _ title: String, isFirst: Bool, @ViewBuilder content: () -> Content
    ) -> some View {
        QuotaGroupSection(title: title, density: density, showsSeparator: !isFirst || showsFirstSeparator,
                          parentSpacing: parentSpacing, content: content)
    }

    private func title(of group: APICreditDisplayCache.Group) -> String {
        guard let number = group.accountNumber else { return L10n.Quota.Wallet.apiBalance }
        return L10n.Workbench.Usage.Quota.Column.account + " " + AppLocale.number(number)
            + " · " + L10n.Quota.Wallet.apiBalance
    }

    private func moreButton(count: Int) -> some View {
        Button(expanded ? L10n.Workbench.Sessions.Message.showLess : L10n.Quota.Grant.more(count: count)) {
            expanded.toggle()
        }
        .buttonStyle(.link)
        .font(.system(size: density.resetCountdownFontSize))
    }

    @ViewBuilder
    private func content(_ item: APICreditDisplayCache.Row) -> some View {
        switch item.content {
        case .quota(let quota):
            row(quota)
        case .amount(let amount):
            VStack(alignment: .leading, spacing: 3) {
                let label = amount.kind?.localizedTitle ?? L10n.Quota.Misc.creditBalance
                CreditAmountRow(label: amount.currency.map { label + " · " + $0 } ?? label,
                                value: figure(amount.amount, unit: amount.unit),
                                density: density, isCompact: isCompact)
                if let breakdown = amount.breakdown {
                    CreditCaption(text: L10n.Quota.Wallet.parts(
                        paid: figure(breakdown.paid, unit: amount.unit),
                        granted: figure(breakdown.granted, unit: amount.unit)
                    ), density: density)
                }
                if amount.isPending {
                    CreditCaption(text: L10n.Quota.Window.notStartedShort, density: density)
                } else if let expiry = ResetCountdownFormatter.expiryStatus(expiresAt: amount.expiresAt) {
                    CreditCaption(text: expiry.label, density: density)
                }
            }
        }
    }

    private func figure(_ value: Decimal, unit: String) -> String {
        let value = NSDecimalNumber(decimal: value).doubleValue
        return unit == APICreditWallet.creditsUnit ? AppLocale.quantity(value) : AppLocale.currency(value, code: unit)
    }

    private func prepare() async {
        while !Task.isCancelled {
            let updated = await APICreditDisplayCache.shared.prepareReading(
                for: credits, tracksForecast: tracksForecast, now: Date()
            )
            guard !Task.isCancelled else { return }
            if prepared !== updated { prepared = updated }
            guard let nextChange = updated.nextChangeAt else { return }
            do {
                try await Task.sleep(for: .seconds(max(1, nextChange.timeIntervalSinceNow)))
            } catch {
                return
            }
        }
    }
}

extension APICreditGroups where Footer == EmptyView {
    init(
        credits: APICredits, density: Theme.Density, tracksForecast: Bool, isCompact: Bool = false,
        showsFirstSeparator: Bool = true, parentSpacing: CGFloat, @ViewBuilder row: @escaping (CreditQuotaRow) -> Row
    ) {
        self.init(credits: credits, density: density, tracksForecast: tracksForecast, isCompact: isCompact,
                  showsFirstSeparator: showsFirstSeparator, parentSpacing: parentSpacing, row: row) { EmptyView() }
    }
}

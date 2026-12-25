import SwiftUI
import VibeBarCore

struct APICreditRows: View {
    let credits: APICredits
    let density: Theme.Density
    var isCompact = false

    @Environment(\.locale) private var locale
    @EnvironmentObject private var settingsStore: SettingsStore
    @State private var reading: APICreditDisplayCache.Reading

    init(credits: APICredits, density: Theme.Density, isCompact: Bool = false) {
        self.credits = credits
        self.density = density
        self.isCompact = isCompact
        _reading = State(initialValue: APICreditDisplayCache.shared.reading(
            for: credits, locale: AppLocale.current, now: Date()
        ))
    }

    private struct RefreshKey: Equatable {
        let credits: APICredits
        let locale: Locale
    }

    var body: some View {
        if !settingsStore.settings.costData.privacyModeEnabled {
            VStack(alignment: .leading, spacing: max(4, density.bucketRowSpacing - 2)) {
                if reading.rows.isEmpty, credits.source == .consoleSession {
                    Text(L10n.Common.noData)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(reading.rows) { row in
                    CreditAmountRow(label: walletLabel(for: row),
                                    value: amountText(for: row), density: density,
                                    isCompact: isCompact, isWarning: row.expiresSoon)
                    if let expiry = row.grant?.expiresAt {
                        Text(L10n.Quota.ResetCredits.expiresAt(when: AppLocale.string(expiry, template: "yMMMd")))
                            .font(.system(size: density.resetCountdownFontSize))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .task(id: RefreshKey(credits: credits, locale: locale)) { await updateRows() }
        }
    }

    private func walletLabel(for row: APICreditCardProjection.Row) -> String {
        let label = rowLabel(for: row)
        guard let number = row.walletNumber else { return label }
        let account = L10n.Workbench.Usage.Quota.Column.account + " " + AppLocale.number(number)
        return account + " · " + label
    }

    private func rowLabel(for row: APICreditCardProjection.Row) -> String {
        if let name = row.grant?.name { return name }
        guard credits.source == .consoleSession, let kind = row.grant?.kind else {
            return L10n.Quota.Misc.creditBalance
        }
        switch kind {
        case .promotional, .subscriptionGrant: return L10n.ResetJournal.creditGranted
        case .purchased: return L10n.Quota.Misc.creditBalance + " · " + L10n.Quota.Mode.remaining
        case .monthly: return L10n.Quota.Group.monthly
        case .other: return L10n.Quota.Group.other
        }
    }

    private func amountText(for row: APICreditCardProjection.Row) -> String {
        let style = reading.amountStyle
        var value = row.amount.formatted(style)
        if let limit = row.grant?.limit { value += " / " + limit.formatted(style) }
        if row.unit != "credits" { value += " " + row.unit }
        if row.isPending { value += " · " + L10n.Quota.Window.notStartedShort }
        return value
    }

    private func updateRows() async {
        while !Task.isCancelled {
            let updated = APICreditDisplayCache.shared.reading(for: credits, locale: AppLocale.current, now: Date())
            if reading !== updated { reading = updated }
            guard let nextChange = reading.nextChangeAt else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, nextChange.timeIntervalSinceNow)))
            } catch {
                return
            }
        }
    }
}

import SwiftUI
import VibeBarCore

struct APICreditRows: View {
    let credits: APICredits
    let density: Theme.Density
    var isCompact = false

    @Environment(\.locale) private var locale
    @EnvironmentObject private var settingsStore: SettingsStore
    @State private var rows: [DisplayRow] = []

    private struct RefreshKey: Equatable {
        let credits: APICredits
        let locale: Locale
    }

    private struct DisplayRow: Identifiable {
        let id: String
        let label: String
        let value: String
        let warning: Bool
    }

    var body: some View {
        if !settingsStore.settings.costData.privacyModeEnabled {
            VStack(alignment: .leading, spacing: max(4, density.bucketRowSpacing - 2)) {
                ForEach(rows) { row in
                    CreditAmountRow(label: row.label, value: row.value, density: density,
                                    isCompact: isCompact, isWarning: row.warning)
                }
            }
            .task(id: RefreshKey(credits: credits, locale: locale)) { await updateRows() }
        }
    }

    private func updateRows() async {
        while !Task.isCancelled {
            let projection = APICreditCardProjection(credits: credits, now: Date())
            let amountStyle = Decimal.FormatStyle.number.precision(.fractionLength(0...9)).locale(AppLocale.current)
            rows = projection.rows.map { row in
                let unit = row.unit == "credits" ? "" : " " + row.unit
                var value = row.amount.formatted(amountStyle)
                if let limit = row.grant?.limit {
                    value += " / " + limit.formatted(amountStyle)
                }
                value += unit
                if row.isPending { value += " · " + L10n.Quota.Window.notStartedShort }
                if let expiry = row.grant?.expiresAt {
                    value += " · " + L10n.Quota.ResetCredits.expiresAt(when: AppLocale.string(expiry, template: "yMMMd"))
                }
                return DisplayRow(id: row.id, label: row.grant?.name ?? L10n.Quota.Misc.creditBalance,
                                  value: value, warning: row.expiresSoon)
            }
            guard let nextChange = projection.nextChangeAt else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, nextChange.timeIntervalSinceNow)))
            } catch {
                return
            }
        }
    }
}

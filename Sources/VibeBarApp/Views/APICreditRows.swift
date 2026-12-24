import SwiftUI
import VibeBarCore

struct APICreditRows: View {
    let credits: APICredits
    let density: Theme.Density
    var isCompact = false

    @Environment(\.locale) private var locale
    @EnvironmentObject private var settingsStore: SettingsStore
    @State private var rendered: APICreditDisplayCache.Reading

    init(credits: APICredits, density: Theme.Density, isCompact: Bool = false) {
        self.credits = credits
        self.density = density
        self.isCompact = isCompact
        _rendered = State(initialValue: APICreditDisplayCache.shared.reading(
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
                if rendered.rows.isEmpty, credits.source == .consoleSession {
                    Text(L10n.Common.noData)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(rendered.rows) { row in
                    CreditAmountRow(label: row.label, value: row.value, density: density,
                                    isCompact: isCompact, isWarning: row.warning)
                }
            }
            .task(id: RefreshKey(credits: credits, locale: locale)) { await updateRows() }
        }
    }

    private func updateRows() async {
        while !Task.isCancelled {
            let updated = APICreditDisplayCache.shared.reading(for: credits, locale: AppLocale.current, now: Date())
            if rendered !== updated { rendered = updated }
            guard let nextChange = rendered.nextChangeAt else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, nextChange.timeIntervalSinceNow)))
            } catch {
                return
            }
        }
    }
}

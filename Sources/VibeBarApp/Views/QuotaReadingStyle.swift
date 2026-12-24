import SwiftUI
import VibeBarCore

extension AppEnvironment {
    /// How the reading held for an account should look now. Dictionary
    /// lookups only; the synced copy is consulted just for a local reading
    /// that is already old.
    func quotaReading(
        accountId: String?,
        needsAction: Bool = false,
        now: Date
    ) -> QuotaReadingAppearance {
        guard let accountId else { return .current }
        let staleAfter = TimeInterval(settingsStore.settings.quotaStaleAfterSeconds)
        func resolve(_ date: Date?) -> QuotaReadingAppearance {
            .resolve(lastSuccessAt: date, staleAfter: staleAfter, needsAction: needsAction, now: now)
        }
        let updated = quotaService.lastUpdatedByAccount[accountId]
        let reading = resolve(updated)
        guard reading.isStale, let updated,
              let synced = syncedQuota(accountID: accountId)?.fetchedAt, synced > updated
        else { return reading }
        return resolve(synced)
    }

    /// The providers in `events` whose reading is past the stale threshold.
    func staleTools(in events: [UpcomingResetEvent], now: Date) -> Set<ToolType> {
        Set(events.map(\.tool)).filter {
            quotaReading(accountId: account(for: $0)?.id, now: now).isStale
        }
    }
}

extension View {
    func quotaReading(_ appearance: QuotaReadingAppearance) -> some View {
        saturation(appearance.saturation).opacity(appearance.opacity)
    }

    /// A mini window's reading: neutral once stale, with the age in the
    /// tooltip because a cell has no room for a freshness line.
    /// `detail` goes on its own line below that.
    func miniQuotaReading(tool: ToolType, help: String, detail: String? = nil, now: Date) -> some View {
        modifier(MiniQuotaReadingModifier(tool: tool, help: help, detail: detail, now: now))
    }
}

private struct MiniQuotaReadingModifier: ViewModifier {
    let tool: ToolType
    let help: String
    let detail: String?
    /// The layout's clock tick: a new date is what makes an ageing reading
    /// turn neutral without waiting for the next quota update.
    let now: Date

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settingsStore: SettingsStore
    @EnvironmentObject private var quotaService: QuotaService

    func body(content: Content) -> some View {
        let reading = environment.quotaReading(accountId: environment.account(for: tool)?.id, now: now)
        let status = reading.note.map { "\(help) · \($0)" } ?? help
        content
            .quotaReading(reading)
            .help(detail.map { "\(status)\n\($0)" } ?? status)
    }
}

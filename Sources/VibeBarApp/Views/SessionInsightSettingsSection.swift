import SwiftUI
import VibeBarCore

/// The model layer's applications in Settings → Models: one switch per
/// feature (all off by default), what each may send and under which data
/// class, the turn-end notification switch, and the per-feature daily cap.
///
/// Writes go straight to `settingsStore.settings.modelEndpoints.insights`;
/// today's counts are read once on appear, never from `body`.
struct SessionInsightSettingsSection: View {
    let density: Theme.Density
    let insights: SessionInsightsController?
    @EnvironmentObject private var settingsStore: SettingsStore
    @State private var todayCounts: [InsightPurpose: Int] = [:]

    private static let features: [InsightPurpose] = [.sessionStatus, .workCategory, .skillOverlap, .projectAttribution, .memoryJudge]

    var body: some View {
        SettingsSectionCard(title: L10n.Settings.Models.Insights.title, density: density) {
            Text(L10n.Settings.Models.Insights.intro)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Self.features, id: \.self) { purpose in
                featureRow(purpose)
                if purpose == .sessionStatus { notificationRow }
                Divider()
            }
            HStack {
                Text(L10n.Settings.Models.Insights.dailyCap)
                    .font(.caption)
                Spacer()
                Stepper(
                    value: $settingsStore.settings.modelEndpoints.insights.dailyRequestLimitPerPurpose,
                    in: ModelInsightSettings.dailyRequestLimitRange,
                    step: 10
                ) {
                    Text("\(settingsStore.settings.modelEndpoints.insights.dailyRequestLimitPerPurpose)")
                        .font(.caption.monospacedDigit())
                }
                .controlSize(.small)
                .fixedSize()
            }
        }
        .task {
            guard let insights else { return }
            todayCounts = await insights.client.todayCounts()
        }
    }

    private func featureRow(_ purpose: InsightPurpose) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(SessionInsightLabels.feature(purpose), isOn: binding(purpose))
                .toggleStyle(.switch)
                .controlSize(.small)
            HStack(spacing: 6) {
                Text(modelState(purpose))
                if let count = todayCounts[purpose], count > 0 {
                    Text("·")
                    Text(L10n.Settings.Models.Insights.today(count: count))
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            Text(SessionInsightLabels.sends(purpose))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var notificationRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(L10n.Settings.Models.Insights.notifications, isOn: $settingsStore.settings.modelEndpoints.insights.turnEndNotificationsEnabled)
                .toggleStyle(.switch)
                .controlSize(.small)
            Text(L10n.Settings.Models.Insights.notificationsNote)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 12)
    }

    /// A plain settings read: the switch, the route and the data class.
    private func modelState(_ purpose: InsightPurpose) -> String {
        let env = ModelGatewayEnvironment(
            settings: settingsStore.settings.modelEndpoints,
            privacyModeEnabled: settingsStore.settings.costData.privacyModeEnabled
        )
        return env.allowsDecision(for: purpose) ? L10n.Settings.Models.Insights.modelReady : L10n.Settings.Models.Insights.rulesOnly
    }

    private func binding(_ purpose: InsightPurpose) -> Binding<Bool> {
        let keyPath: WritableKeyPath<ModelInsightSettings, Bool>
        switch purpose {
        case .sessionStatus: keyPath = \.sessionStatusEnabled
        case .workCategory: keyPath = \.workCategoriesEnabled
        case .skillOverlap: keyPath = \.skillDiagnosticsEnabled
        case .projectAttribution: keyPath = \.projectAttributionEnabled
        case .memoryJudge, .memoryEmbed: keyPath = \.memoryModelEnabled
        }
        return Binding(
            get: { settingsStore.settings.modelEndpoints.insights[keyPath: keyPath] },
            set: { settingsStore.settings.modelEndpoints.insights[keyPath: keyPath] = $0 }
        )
    }
}

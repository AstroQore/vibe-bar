import SwiftUI
import VibeBarCore

/// Settings pane for quota alerts.
///
/// Every control writes `AppSettings.quotaAlerts` only when the user changes
/// it — steppers per click, text fields through `DebouncedSettingsTextField`
/// — so nothing here writes settings per keystroke or per refresh. The
/// "already said" record is not a setting and never appears here.
struct QuotaAlertsSettingsSection: View {
    let density: Theme.Density
    @ObservedObject var notifier: QuotaAlertNotifier
    @EnvironmentObject private var settingsStore: SettingsStore
    @EnvironmentObject private var environment: AppEnvironment

    private var alerts: QuotaAlertSettings { settingsStore.settings.quotaAlerts }

    var body: some View {
        VStack(alignment: .leading, spacing: density.interSectionSpacing) {
            SettingsSectionCard(title: QuotaAlertStrings.sectionTitle, density: density) {
                Text(QuotaAlertStrings.intro)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle(QuotaAlertStrings.enable, isOn: enabledBinding)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(DemoMode.isEnabled)

                permissionRow

                Text(QuotaAlertStrings.firstLook)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                if DemoMode.isEnabled {
                    Text(QuotaAlertStrings.demoMode)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                if settingsStore.settings.costData.privacyModeEnabled {
                    Text(QuotaAlertStrings.privacyMode)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            SettingsSectionCard(title: QuotaAlertStrings.usageThreshold, density: density) {
                Toggle(QuotaAlertStrings.notify, isOn: binding(\.usageThresholdsEnabled))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                HStack(spacing: 8) {
                    Text(QuotaAlertStrings.thresholds)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    DebouncedSettingsTextField(prompt: "80, 95", value: thresholdsBinding)
                        .frame(maxWidth: 160)
                }
                .disabled(!alerts.usageThresholdsEnabled)
                Text(QuotaAlertStrings.thresholdsDetail)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .disabled(!alerts.enabled)

            SettingsSectionCard(title: QuotaAlertStrings.unusedBeforeReset, density: density) {
                Toggle(QuotaAlertStrings.notify, isOn: binding(\.unusedBeforeResetEnabled))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                Group {
                    Stepper(
                        QuotaAlertStrings.hoursBeforeReset(alerts.unusedBeforeResetLeadHours),
                        value: binding(\.unusedBeforeResetLeadHours),
                        in: QuotaAlertSettings.leadHoursRange,
                        step: 6
                    )
                    Stepper(
                        QuotaAlertStrings.minimumUnused(alerts.unusedBeforeResetMinimumRemainingPercent),
                        value: binding(\.unusedBeforeResetMinimumRemainingPercent),
                        in: 10...95,
                        step: 5
                    )
                }
                .font(.caption)
                .controlSize(.small)
                .disabled(!alerts.unusedBeforeResetEnabled)
            }
            .disabled(!alerts.enabled)

            SettingsSectionCard(title: QuotaAlertStrings.resetCredits, density: density) {
                Toggle(QuotaAlertStrings.notify, isOn: binding(\.resetCreditExpiryEnabled))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                Stepper(
                    QuotaAlertStrings.hoursBeforeExpiry(alerts.resetCreditExpiryLeadHours),
                    value: binding(\.resetCreditExpiryLeadHours),
                    in: QuotaAlertSettings.leadHoursRange,
                    step: 12
                )
                .font(.caption)
                .controlSize(.small)
                .disabled(!alerts.resetCreditExpiryEnabled)
            }
            .disabled(!alerts.enabled)

            SettingsSectionCard(title: QuotaAlertStrings.lowBalance, density: density) {
                Toggle(QuotaAlertStrings.notify, isOn: binding(\.lowBalanceEnabled))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                HStack(spacing: 8) {
                    Text(QuotaAlertStrings.lowBalanceAmount(
                        UsageFormatting.formatMicroUSD(Int64((alerts.lowBalanceThresholdUSD * 1_000_000).rounded()))
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    DebouncedSettingsTextField(prompt: "5", value: balanceBinding)
                        .frame(maxWidth: 90)
                }
                .disabled(!alerts.lowBalanceEnabled)
                Text(QuotaAlertStrings.lowBalanceDetail)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .disabled(!alerts.enabled)

            SettingsSectionCard(title: QuotaAlertStrings.mute, density: density) {
                Text(QuotaAlertStrings.muteDetail)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                ForEach(alertTools, id: \.self) { tool in
                    Toggle(tool.displayName, isOn: mutedBinding(tool))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }
            .disabled(!alerts.enabled)
        }
        .onAppear { notifier.refreshAuthorizationStatus() }
    }

    // MARK: - Permission

    @ViewBuilder
    private var permissionRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(QuotaAlertStrings.permission)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 128, alignment: .leading)
            Text(permissionText)
                .font(.caption)
                .foregroundStyle([.denied, .requestFailed].contains(notifier.authorization) ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
                .fixedSize(horizontal: false, vertical: true)
        }
        if [.denied, .requestFailed].contains(notifier.authorization) {
            Button(QuotaAlertStrings.openNotificationSettings) {
                notifier.openSystemNotificationSettings()
            }
            .controlSize(.small)
        }
    }

    private var permissionText: String {
        switch notifier.authorization {
        case .checking: QuotaAlertStrings.permissionChecking
        case .unavailable: QuotaAlertStrings.permissionUnavailable
        case .notDetermined: QuotaAlertStrings.permissionNotAsked
        case .denied: QuotaAlertStrings.permissionDenied
        case .allowed: QuotaAlertStrings.permissionAllowed
        case .requestFailed: QuotaAlertStrings.permissionRequestFailed
        }
    }

    // MARK: - Bindings

    /// Turning alerts on is the one moment permission is requested.
    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { settingsStore.settings.quotaAlerts.enabled },
            set: { newValue in
                guard settingsStore.settings.quotaAlerts.enabled != newValue else { return }
                settingsStore.settings.quotaAlerts.enabled = newValue
                if newValue { notifier.requestAuthorizationIfNeeded() }
            }
        )
    }

    private func binding<Value: Equatable>(_ keyPath: WritableKeyPath<QuotaAlertSettings, Value>) -> Binding<Value> {
        Binding(
            get: { settingsStore.settings.quotaAlerts[keyPath: keyPath] },
            set: { newValue in
                guard settingsStore.settings.quotaAlerts[keyPath: keyPath] != newValue else { return }
                var updated = settingsStore.settings.quotaAlerts
                updated[keyPath: keyPath] = newValue
                // Through the initializer, so clamping and ordering apply.
                settingsStore.settings.quotaAlerts = QuotaAlertSettings(
                    enabled: updated.enabled,
                    usageThresholdsEnabled: updated.usageThresholdsEnabled,
                    usageThresholds: updated.usageThresholds,
                    unusedBeforeResetEnabled: updated.unusedBeforeResetEnabled,
                    unusedBeforeResetLeadHours: updated.unusedBeforeResetLeadHours,
                    unusedBeforeResetMinimumRemainingPercent: updated.unusedBeforeResetMinimumRemainingPercent,
                    resetCreditExpiryEnabled: updated.resetCreditExpiryEnabled,
                    resetCreditExpiryLeadHours: updated.resetCreditExpiryLeadHours,
                    lowBalanceEnabled: updated.lowBalanceEnabled,
                    lowBalanceThresholdUSD: updated.lowBalanceThresholdUSD,
                    mutedTools: updated.mutedTools
                )
            }
        )
    }

    private var thresholdsBinding: Binding<String> {
        Binding(
            get: { settingsStore.settings.quotaAlerts.usageThresholds.map(String.init).joined(separator: ", ") },
            set: { text in
                let parsed = text
                    .split(whereSeparator: { $0 == "," || $0 == " " || $0 == "，" })
                    .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                let normalized = QuotaAlertSettings.normalizedThresholds(parsed)
                guard normalized != settingsStore.settings.quotaAlerts.usageThresholds else { return }
                settingsStore.settings.quotaAlerts.usageThresholds = normalized
            }
        )
    }

    private var balanceBinding: Binding<String> {
        Binding(
            get: {
                let value = settingsStore.settings.quotaAlerts.lowBalanceThresholdUSD
                return value == value.rounded() ? String(Int(value)) : String(value)
            },
            set: { text in
                let cleaned = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "$", with: "")
                guard let value = Double(cleaned), value.isFinite, value >= 0,
                      value != settingsStore.settings.quotaAlerts.lowBalanceThresholdUSD
                else { return }
                settingsStore.settings.quotaAlerts.lowBalanceThresholdUSD = value
            }
        )
    }

    private func mutedBinding(_ tool: ToolType) -> Binding<Bool> {
        Binding(
            get: { !settingsStore.settings.quotaAlerts.isMuted(tool) },
            set: { enabled in
                guard settingsStore.settings.quotaAlerts.isMuted(tool) == enabled else { return }
                settingsStore.settings.quotaAlerts.setMuted(tool, !enabled)
            }
        )
    }

    /// Providers with an account on this Mac, in a stable order. Computed
    /// from the account list, not from quotas, so it does not move on refresh.
    private var alertTools: [ToolType] {
        let tools = Set(environment.accountStore.accounts.map(\.tool))
        return ToolType.allCases.filter { tools.contains($0) }
    }
}

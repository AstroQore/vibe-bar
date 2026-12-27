import SwiftUI
import VibeBarCore

/// The devices of the sync group on the popover's Devices page: one card
/// each, this Mac first. Empty while this Mac is in no group.
struct DeviceSyncDeviceCards: View {
    let density: Theme.Density
    @ObservedObject var model: DeviceSyncModel

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        if model.presentation.isMember {
            VStack(alignment: .leading, spacing: density.interSectionSpacing) {
                if !settingsStore.settings.costData.privacyModeEnabled {
                    HStack(spacing: 0) {
                        DeviceSyncIndicator(model: model, fontSize: max(10, density.subtitleFontSize - 1)) {
                            environment.showSettings(.page(.remote))
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.bottom, -density.interSectionSpacing / 2)
                }
                notice
                cards
            }
        }
    }

    @ViewBuilder
    private var notice: some View {
        if settingsStore.settings.costData.privacyModeEnabled {
            DeviceSyncNotice(
                systemImage: "pause.circle", tint: .secondary,
                title: L10n.Settings.DeviceSync.Paused.title,
                detail: L10n.Settings.DeviceSync.Paused.detail
            )
        } else if let issue = DeviceSyncIssue(model.presentation.status.local), issue != .catchingUp {
            DeviceSyncIssueNotice(issue: issue) {
                Button(L10n.Common.openSettings) { environment.showSettings(.page(.remote)) }
                    .buttonStyle(.vibeBar)
                    .foregroundStyle(Color.accentColor)
            }
        }
    }

    @ViewBuilder
    private var cards: some View {
        let devices = model.devicesWithUsage
        if devices.count > 1 {
            ColumnMasonryLayout(columns: 2, spacing: density.interSectionSpacing) {
                ForEach(devices) { device in
                    card(device)
                        .overviewMasonryItem(id: device.id, phase: .auxiliary)
                }
            }
        } else {
            ForEach(devices) { device in
                card(device)
                    .frame(maxWidth: 720, alignment: .leading)
            }
        }
    }

    private func card(_ device: DeviceSyncDevice) -> some View {
        DeviceSyncDeviceCard(
            density: density,
            device: device,
            totals: model.presentation.usage[device.id],
            isIncluded: !model.presentation.preferences.excludedCostDevices.contains(device.id),
            setIncluded: { model.setDevice(device.id, includedInCostTotal: $0) }
        )
        .equatable()
    }
}

private struct DeviceSyncDeviceCard: View, Equatable {
    let density: Theme.Density
    let device: DeviceSyncDevice
    let totals: DeviceUsageTotals?
    let isIncluded: Bool
    let setIncluded: (Bool) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.density == rhs.density && lhs.device == rhs.device && lhs.totals == rhs.totals
            && lhs.isIncluded == rhs.isIncluded
    }

    var body: some View {
        CardShell(density: density) {
            header
            Divider().opacity(0.25)
            HStack(alignment: .top, spacing: 0) {
                period(L10n.Cost.Timeframe.today, totals?.unavailablePeriods.contains(.today) == true ? nil : totals?.today)
                separator
                period(L10n.Cost.Timeframe.week, totals?.unavailablePeriods.contains(.week) == true ? nil : totals?.last7Days)
                separator
                period(L10n.Cost.Timeframe.month, totals?.unavailablePeriods.contains(.month) == true ? nil : totals?.last30Days)
            }
            // This Mac is always counted and is being looked at right now.
            if !device.isLocal {
                Divider().opacity(0.2)
                footer
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            DeviceSyncIcon(platform: device.platform, size: 26)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(device.name)
                        .font(.system(size: density.titleFontSize, weight: .semibold))
                        .lineLimit(1)
                        .help(device.name)
                    if device.isLocal { DeviceSyncLocalTag() }
                    if let role = device.roleLabel { DeviceSyncRoleTag(text: role) }
                }
                if let detail = device.detail {
                    Text(detail)
                        .font(.system(size: max(9, density.subtitleFontSize - 1)))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            DeviceSyncStatusLabel(
                status: device.status, fontSize: max(9, density.subtitleFontSize - 1), showsCapsule: true
            )
        }
    }

    private func period(_ title: String, _ metrics: UsageSummaryMetrics?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: max(8, density.subtitleFontSize - 2), weight: .semibold))
                .textCase(.uppercase)
                .tracking(0.4)
                .foregroundStyle(.tertiary)
            Text(metrics.map { $0.costMicros.map(UsageFormatting.compactUSD) ?? UsageFormatting.compactUSD(0) } ?? "—")
                .font(.system(size: density.bucketTitleFontSize, weight: .semibold, design: .rounded).monospacedDigit())
            Text(metrics.map { L10n.Usage.Activity.tokensShort(tokens: $0.realTotalTokens.formatted(Self.tokens)) } ?? "—")
                .font(.system(size: max(8, density.subtitleFontSize - 2), design: .rounded).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private static var tokens: IntegerFormatStyle<Int64> {
        .number.notation(.compactName).locale(AppLocale.current)
    }

    private var separator: some View {
        Divider()
            .frame(height: 40)
            .padding(.horizontal, 6)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let lastSeen = device.lastSeen {
                DeviceSyncLastSeen(date: lastSeen, fontSize: max(9, density.subtitleFontSize - 1))
            }
            Spacer(minLength: 8)
            Toggle(L10n.Popover.Machines.includeInTotals, isOn: Binding(get: { isIncluded }, set: setIncluded))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: max(9, density.subtitleFontSize - 1)))
                .fixedSize()
                .help(L10n.Popover.Devices.includeHelp)
        }
    }
}

import SwiftUI
import VibeBarCore

/// The memory engine's switches, shown inside Settings → MCP because both
/// gate what agents may do over the socket. Binding itself lives on the
/// Workbench Memory page, where the vault's state is visible.
struct MemorySettingsSection: View {
    let density: Theme.Density
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        SettingsSectionCard(title: L10n.Settings.Memory.title, density: density) {
            if settingsStore.settings.memory.binding == nil {
                Text(L10n.Settings.Memory.openPage).font(.caption).foregroundStyle(.secondary)
            }
            Toggle(L10n.Settings.Memory.allowWrite, isOn: $settingsStore.settings.memory.allowWriteTools)
                .toggleStyle(.switch)
                .controlSize(.small)
            Text(L10n.Settings.Memory.allowWriteDetail).font(.caption2).foregroundStyle(.secondary)
            Toggle(L10n.Settings.Memory.dailyBrief, isOn: $settingsStore.settings.memory.dailyBrief)
                .toggleStyle(.switch)
                .controlSize(.small)
            Text(L10n.Settings.Memory.dailyBriefDetail).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

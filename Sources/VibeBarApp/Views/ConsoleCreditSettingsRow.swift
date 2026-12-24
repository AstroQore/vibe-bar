import SwiftUI
import VibeBarCore

struct ConsoleCreditSettingsRow: View {
    let provider: ConsoleCreditProvider

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settingsStore: SettingsStore
    @State private var sessionToken = ""

    private var enabled: Binding<Bool> {
        Binding(
            get: { settingsStore.settings.enabledConsoleCredits.contains(provider) },
            set: { enabled in
                if enabled {
                    settingsStore.settings.enabledConsoleCredits.insert(provider)
                } else {
                    sessionToken = ""
                    settingsStore.settings.enabledConsoleCredits.remove(provider)
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(L10n.Quota.Misc.creditBalance, isOn: enabled)
            if enabled.wrappedValue {
                credentialControls
                if let error = environment.consoleCreditErrors[provider] {
                    Text(error.userFacingMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .disabled(DemoMode.isEnabled)
    }

    @ViewBuilder
    private var credentialControls: some View {
        let isRefreshing = environment.consoleCreditTasks[provider] != nil
        if provider == .openAI {
            HStack {
                SecureField("", text: $sessionToken)
                    .accessibilityLabel(L10n.Quota.Misc.creditBalance)
                    .onSubmit(submitSession)
                Button(L10n.Common.refresh, action: submitSession)
                    .disabled(sessionToken.isEmpty)
            }
            .disabled(isRefreshing)
        } else {
            Button {
                environment.refreshConsoleCredits(provider, allowKeychainPrompt: true)
            } label: {
                Label(L10n.Onboarding.Cookies.importFromBrowser, systemImage: "safari")
            }
            .disabled(isRefreshing)
        }
        if isRefreshing {
            ProgressView().controlSize(.small)
        }
    }

    private func submitSession() {
        environment.refreshConsoleCredits(.openAI, sessionToken: sessionToken)
        sessionToken = ""
    }
}

struct ConsoleCreditResultRows: View {
    let provider: ConsoleCreditProvider
    let density: Theme.Density

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        if settingsStore.settings.enabledConsoleCredits.contains(provider),
           !settingsStore.settings.costData.privacyModeEnabled {
            if let wallets = environment.consoleCreditWallets[provider] {
                ForEach(wallets.indices, id: \.self) { index in
                    if index > 0 { Divider().opacity(0.25) }
                    APICreditRows(credits: wallets[index], density: density)
                }
            }
            if let error = environment.consoleCreditErrors[provider] {
                Text(error.userFacingMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct ProviderConsoleCreditRows: View {
    let tool: ToolType
    let density: Theme.Density

    var body: some View {
        if tool == .claude {
            ConsoleCreditResultRows(provider: .anthropic, density: density)
        } else if tool == .codex {
            ConsoleCreditResultRows(provider: .openAI, density: density)
        }
    }
}

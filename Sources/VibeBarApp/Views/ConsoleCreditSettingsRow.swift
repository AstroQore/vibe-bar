import SwiftUI
import VibeBarCore

struct ConsoleCreditSettingsRow: View {
    let provider: ConsoleCreditProvider

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settingsStore: SettingsStore
    @State private var sessionToken = ""
    @State private var credentialError: CredentialError?

    private enum CredentialError {
        case sessionRequired, save, clear

        var message: String {
            switch self {
            case .sessionRequired: consoleCreditFailureMessage(.requiresConsoleSession)
            case .save: L10n.Error.keychainSave
            case .clear: L10n.Error.keychainRemove
            }
        }
    }

    private var enabled: Binding<Bool> {
        Binding(
            get: { settingsStore.settings.enabledConsoleCredits.contains(provider) },
            set: { enabled in
                if enabled {
                    settingsStore.settings.enabledConsoleCredits.insert(provider)
                } else {
                    sessionToken = ""
                    credentialError = nil
                    settingsStore.settings.enabledConsoleCredits.remove(provider)
                    environment.resetConsoleCredits(provider)
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(L10n.Quota.Misc.creditBalance, isOn: enabled)
            if enabled.wrappedValue {
                credentialControls
                if let message = credentialError?.message
                    ?? environment.consoleCreditReadings[provider]?.failure.map(consoleCreditFailureMessage) {
                    consoleCreditCaption(message)
                }
            }
        }
        .disabled(DemoMode.isEnabled)
    }

    @ViewBuilder
    private var credentialControls: some View {
        let isRefreshing = environment.consoleCreditTasks[provider] != nil
        if provider == .openAI {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    SecureField(consoleSessionLabel, text: $sessionToken, prompt: Text(OpenAIConsoleCredentialStore.sessionPrefix))
                        .onSubmit(saveSession)
                    Button(L10n.Common.save, action: saveSession)
                        .disabled(sessionToken.isEmpty)
                    Button(L10n.Common.clear, action: clearSession)
                    Button(L10n.Common.refresh) {
                        credentialError = nil
                        environment.refreshConsoleCredits(.openAI)
                    }
                    .disabled(isRefreshing)
                }
                consoleCreditCaption(
                    consoleSessionLabel + " · " + L10n.Settings.RouteHealth.savedInKeychain
                )
            }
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

    private func saveSession() {
        guard !sessionToken.isEmpty else { return }
        defer { sessionToken = "" }
        do {
            try OpenAIConsoleCredentialStore.write(sessionToken)
            credentialError = nil
            environment.resetConsoleCredits(.openAI)
            environment.refreshConsoleCredits(.openAI)
        } catch is APICreditReadFailure {
            credentialError = .sessionRequired
        } catch {
            credentialError = .save
        }
    }

    private func clearSession() {
        sessionToken = ""
        do {
            try OpenAIConsoleCredentialStore.clear()
            credentialError = nil
            environment.resetConsoleCredits(.openAI)
        } catch {
            credentialError = .clear
        }
    }
}

struct ConsoleCreditResultRows: View {
    let provider: ConsoleCreditProvider
    let density: Theme.Density

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        if settingsStore.settings.enabledConsoleCredits.contains(provider) {
            let reading = environment.consoleCreditReadings[provider]
            if let credits = reading?.credits {
                wallets(credits, stale: reading?.failure != nil)
            } else if reading?.failure == nil, environment.consoleCreditTasks[provider] == nil {
                consoleCreditCaption(L10n.Common.Updated.never)
            }
            if let failure = reading?.failure {
                consoleCreditCaption(consoleCreditFailureMessage(failure))
            }
        }
    }

    @ViewBuilder
    private func wallets(_ credits: APICredits, stale: Bool) -> some View {
        if let coverage = credits.organizations {
            if coverage.total == 0 {
                consoleCreditCaption(
                    L10n.Workbench.Usage.Quota.Column.account + " · " + AppLocale.number(0) + " · " + L10n.Common.noData
                )
            }
            if coverage.denied > 0 || coverage.failed > 0 {
                consoleCreditCaption(L10n.Workbench.Usage.Quota.countPartial)
            }
            if coverage.denied > 0 {
                consoleCreditCaption(L10n.Error.credentialRejected + " · " + AppLocale.number(coverage.denied))
            }
        }
        ForEach(credits.wallets.indices, id: \.self) { index in
            let wallet = credits.wallets[index]
            if index > 0 { Divider().opacity(0.25) }
            if let coverage = credits.organizations, coverage.total > 1 {
                consoleCreditCaption(
                    L10n.Workbench.Usage.Quota.Column.account + " " + AppLocale.number(coverage.walletNumbers[index])
                )
            }
            APICreditRows(credits: APICredits(wallets: [wallet], source: credits.source), density: density)
                .id(wallet)
            let updated = L10n.Workbench.Status.updated(time: AppLocale.string(wallet.observedAt, template: "yMMMdjm"))
            consoleCreditCaption(stale ? L10n.Popover.Machines.Freshness.stale + " · " + updated : updated)
        }
    }
}

private func consoleCreditCaption(_ message: String) -> some View {
    Text(message)
        .font(.caption)
        .foregroundStyle(.secondary)
}

private var consoleSessionLabel: String {
    L10n.Usage.Tokens.title + " (" + OpenAIConsoleCredentialStore.sessionPrefix + ")"
}

private func consoleCreditFailureMessage(_ failure: APICreditReadFailure) -> String {
    switch failure {
    case .noCredential: L10n.Error.noAccountFound
    case .requiresConsoleSession: L10n.Error.credentialRejected + " · " + consoleSessionLabel
    case .vaultUnavailable: L10n.Settings.Models.Reason.credentialUnavailable
    case .browserUnavailable: L10n.Settings.Browsers.cookieStoreUnavailable
    case .sessionExpired: L10n.Error.needsReLogin
    case .denied: L10n.Error.credentialRejected
    case .decodingFailed: L10n.Error.parseFailure
    case .temporarilyUnavailable: L10n.Error.network
    case .rateLimited: L10n.Error.rateLimited
    case let .accessProtection(status): QuotaError.accessProtection(status).userFacingMessage
    case let .httpStatus(status): QuotaError.httpStatus(status).userFacingMessage
    case let .exitRegionBlocked(country, allowed):
        QuotaError.exitRegionBlocked(country: country, allowed: allowed).userFacingMessage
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

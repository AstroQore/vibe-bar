import SwiftUI
import VibeBarCore

/// How the app gets at a developer platform's balance. A provider lists the
/// ways it can be signed in to, and the row offers a control for each.
private enum ConsoleSignIn {
    /// A session token the person pastes, kept in the Keychain.
    case pastedToken
    /// The session of a browser already signed in to the console.
    case browserImport
}

private extension ConsoleCreditProvider {
    /// In the order they are offered. Pasting is OpenAI's fallback, for a
    /// browser whose localStorage cannot be read.
    var signIns: [ConsoleSignIn] {
        switch self {
        case .openAI: [.browserImport, .pastedToken]
        case .anthropic, .googleCloud: [.browserImport]
        }
    }
}

/// The sign-in controls of one API-credits source, inside its row.
struct ConsoleCreditControls: View {
    let provider: ConsoleCreditProvider

    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        let isRefreshing = environment.consoleCreditTasks[provider] != nil
        VStack(alignment: .leading, spacing: 10) {
            ForEach(provider.signIns, id: \.self) { signIn in
                switch signIn {
                case .pastedToken:
                    OpenAIPlatformTokenField()
                case .browserImport:
                    Button {
                        environment.refreshConsoleCredits(provider, importingFromBrowser: true)
                    } label: {
                        Label(L10n.Onboarding.Cookies.importFromBrowser, systemImage: "safari")
                    }
                    .disabled(isRefreshing)
                }
            }
            if isRefreshing {
                ProgressView().controlSize(.small)
            } else if let failure = environment.consoleCreditReadings[provider]?.failure {
                consoleCreditCaption(message(for: failure))
            }
        }
        .disabled(DemoMode.isEnabled)
    }

    private func message(for failure: APICreditReadFailure) -> String {
        switch (provider, failure) {
        case (.openAI, .noCredential): L10n.Settings.Cookies.Import.noSession(site: OpenAIConsoleCredentialStore.site)
        case (.googleCloud, .noCredential): L10n.Settings.Cookies.Import.noSession(site: GoogleCloudCreditReader.site)
        case (.googleCloud, .sessionExpired): L10n.Settings.Sources.platformSessionExpired(site: GoogleCloudCreditReader.site)
        default: consoleCreditFailureMessage(failure)
        }
    }
}

/// The OpenAI Platform session token. Not an API key: an API key cannot read
/// the organization's balance.
private struct OpenAIPlatformTokenField: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var token = ""
    @State private var error: CredentialError?

    private enum CredentialError {
        case tokenRequired, save, clear

        var message: String {
            switch self {
            case .tokenRequired: consoleCreditFailureMessage(.requiresConsoleSession)
            case .save: L10n.Error.keychainSave
            case .clear: L10n.Error.keychainRemove
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.Settings.Sources.platformToken)
                .font(.system(size: 12, weight: .medium))
            HStack {
                SecureField(
                    L10n.Settings.Sources.platformToken, text: $token,
                    prompt: Text(verbatim: OpenAIConsoleCredentialStore.sessionPrefix)
                )
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .onSubmit(save)
                Button(L10n.Common.save, action: save)
                    .disabled(token.isEmpty)
                Button(L10n.Common.clear, action: clear)
                Button(L10n.Common.refresh) {
                    error = nil
                    environment.refreshConsoleCredits(.openAI)
                }
                .disabled(environment.consoleCreditTasks[.openAI] != nil)
            }
            consoleCreditCaption(L10n.Settings.Sources.platformTokenHelp(prefix: OpenAIConsoleCredentialStore.sessionPrefix))
            if let error { consoleCreditCaption(error.message) }
        }
        // Switched off, the field forgets a half-typed token.
        .onDisappear { token = "" }
    }

    private func save() {
        guard !token.isEmpty else { return }
        defer { token = "" }
        do {
            try OpenAIConsoleCredentialStore.write(token)
            error = nil
            environment.resetConsoleCredits(.openAI)
            environment.refreshConsoleCredits(.openAI)
        } catch is APICreditReadFailure {
            error = .tokenRequired
        } catch {
            self.error = .save
        }
    }

    private func clear() {
        token = ""
        do {
            try OpenAIConsoleCredentialStore.clear()
            error = nil
            environment.resetConsoleCredits(.openAI)
        } catch {
            self.error = .clear
        }
    }
}

/// A developer platform's balance on its company's card.
struct ConsoleCreditResultRows<Row: View>: View {
    let provider: ConsoleCreditProvider
    let density: Theme.Density
    /// Tick from the card's clock.
    let now: Date
    /// The card's own quota row, for a grant with a total.
    @ViewBuilder let row: (CreditQuotaRow) -> Row

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        if settingsStore.displayVisibility.showsAPICredits(provider) {
            let reading = environment.consoleCreditReadings[provider]
            let title = DisplayItemCatalog.item(provider)?.name ?? L10n.Quota.Wallet.apiBalance
            if let credits = reading?.credits {
                APICreditGroups(credits: credits, title: title, density: density, tracksForecast: true,
                                parentSpacing: density.cardSpacing, now: now,
                                notes: notes(credits, failure: reading?.failure), row: row)
            } else if let status = reading?.failure.map(consoleCreditFailureMessage)
                ?? (environment.consoleCreditTasks[provider] == nil ? L10n.Common.Updated.never : nil) {
                QuotaGroupSection(title: title, density: density, parentSpacing: density.cardSpacing) {
                    CreditCaption(text: status, density: density)
                }
            }
        }
    }

    /// What the reading covers and how old it is, under the last balance.
    private func notes(_ credits: APICredits, failure: APICreditReadFailure?) -> [String] {
        var notes: [String] = []
        if let coverage = credits.organizations {
            if coverage.total == 0 {
                notes.append(L10n.Workbench.Usage.Quota.Column.account + " · " + AppLocale.number(0) + " · " + L10n.Common.noData)
            }
            if coverage.denied > 0 || coverage.failed > 0 {
                notes.append(L10n.Workbench.Usage.Quota.countPartial)
            }
            if coverage.denied > 0 {
                notes.append(L10n.Error.credentialRejected + " · " + AppLocale.number(coverage.denied))
            }
        }
        if let updatedAt = credits.wallets.first?.observedAt {
            let updated = L10n.Workbench.Status.updated(time: AppLocale.string(updatedAt, template: "yMMMdjm"))
            notes.append(failure != nil ? L10n.Popover.Machines.Freshness.stale + " · " + updated : updated)
        }
        if let failure { notes.append(consoleCreditFailureMessage(failure)) }
        return notes
    }
}

private func consoleCreditCaption(_ message: String) -> some View {
    Text(message)
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
}

func consoleCreditFailureMessage(_ failure: APICreditReadFailure) -> String {
    switch failure {
    case .noCredential: L10n.Error.noAccountFound
    case .requiresConsoleSession: L10n.Error.credentialRejected + " · " + L10n.Settings.Sources.platformToken
    case .vaultUnavailable: L10n.Settings.Models.Reason.credentialUnavailable
    case .browserUnavailable: L10n.Settings.Browsers.cookieStoreUnavailable
    case .sessionExpired: L10n.Error.needsReLogin
    case .browserSignInNeeded: L10n.Settings.Sources.platformSessionExpired(site: OpenAIConsoleCredentialStore.site)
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

extension ConsoleCreditProvider {
    /// The subscription source whose company card carries this balance.
    var tool: ToolType {
        switch self {
        case .openAI: .codex
        case .anthropic: .claude
        case .googleCloud: .gemini
        }
    }
}

/// The API balance of the company behind `tool`, on an Overview card.
struct ProviderConsoleCreditRows: View {
    let tool: ToolType
    let density: Theme.Density
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        if let provider = ConsoleCreditProvider.allCases.first(where: { $0.tool == tool }),
           settingsStore.displayVisibility.showsAPICredits(provider) {
            // These rows sit outside the quota rows' clock, so the group owns
            // one, on the same schedule and paused with the popover.
            PageClock(interval: 30) { now in
                ConsoleCreditResultRows(provider: provider, density: density, now: now) { credit in
                    ProviderBucketRow(tool: tool, credit: credit, mode: settingsStore.displayMode, density: density, now: now)
                }
            }
        }
    }
}

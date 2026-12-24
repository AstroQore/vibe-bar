import Foundation
import VibeBarCore

extension AppEnvironment {
    func refreshConsoleCredits(
        _ provider: ConsoleCreditProvider, allowKeychainPrompt: Bool = false, sessionToken: String? = nil
    ) {
        guard !DemoMode.isEnabled,
              settingsStore.settings.enabledConsoleCredits.contains(provider),
              consoleCreditTasks[provider] == nil else { return }

        consoleCreditTasks[provider] = Task.detached(priority: .utility) { [weak self] in
            let result: Result<APICredits, APICreditReadFailure>
            let access = ConsoleBrowserCreditAccess(allowKeychainPrompt: allowKeychainPrompt)
            switch provider {
            case .anthropic:
                result = await AnthropicConsoleCreditReader().readCredits(using: access)
            case .typeSafe:
                result = await TypeSafeConsoleCreditReader().readCredits(using: access)
            case .openAI:
                result = await OpenAIConsoleCreditReader().readCredits(using: sessionToken ?? "")
            }
            await self?.finishConsoleCreditRefresh(provider, result: result)
        }
    }

    private func finishConsoleCreditRefresh(
        _ provider: ConsoleCreditProvider, result: Result<APICredits, APICreditReadFailure>
    ) {
        guard !Task.isCancelled, settingsStore.settings.enabledConsoleCredits.contains(provider) else { return }
        consoleCreditTasks[provider] = nil
        switch result {
        case let .success(credits):
            // Keep the wallet groups distinct without using billing account identifiers.
            consoleCreditWallets[provider] = credits.wallets.map {
                APICredits(wallets: [$0], source: credits.source, topupURL: credits.topupURL)
            }
            consoleCreditErrors[provider] = nil
        case let .failure(failure):
            consoleCreditErrors[provider] = switch failure {
            case .noCredential: .noCredential
            case .sessionExpired: .needsLogin
            case .denied: .credentialRejected("")
            case .decodingFailed: .parseFailure("")
            case .temporarilyUnavailable: .network("")
            case .rateLimited: .rateLimited
            }
        }
    }

    func applyConsoleCreditSettings(_ enabled: Set<ConsoleCreditProvider>) {
        for provider in ConsoleCreditProvider.allCases where !enabled.contains(provider) {
            consoleCreditTasks.removeValue(forKey: provider)?.cancel()
            consoleCreditWallets.removeValue(forKey: provider)
            consoleCreditErrors.removeValue(forKey: provider)
        }
    }
}

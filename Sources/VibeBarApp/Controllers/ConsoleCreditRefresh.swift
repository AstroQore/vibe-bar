import Foundation
import VibeBarCore

extension AppEnvironment {
    func refreshConsoleCredits(_ provider: ConsoleCreditProvider, allowKeychainPrompt: Bool = false) {
        guard !DemoMode.isEnabled,
              settingsStore.settings.enabledConsoleCredits.contains(provider),
              consoleCreditTasks[provider] == nil else { return }

        consoleCreditTasks[provider] = Task.detached(priority: .utility) { [weak self] in
            let access = ConsoleBrowserCreditAccess(allowKeychainPrompt: allowKeychainPrompt)
            let observation = switch provider {
            case .anthropic: await AnthropicConsoleCreditReader().readObservation(using: access)
            case .typeSafe: await TypeSafeConsoleCreditReader().readObservation(using: access)
            case .openAI: await OpenAIConsoleCreditReader().readStoredObservation()
            }
            await self?.finishConsoleCreditRefresh(provider, observation: observation)
        }
    }

    private func finishConsoleCreditRefresh(
        _ provider: ConsoleCreditProvider, observation: ConsoleCreditObservation
    ) {
        guard !Task.isCancelled, settingsStore.settings.enabledConsoleCredits.contains(provider) else { return }
        consoleCreditTasks[provider] = nil
        consoleCreditReadings[provider, default: ConsoleCreditReading()].record(observation)
    }

    func resetConsoleCredits(_ provider: ConsoleCreditProvider) {
        consoleCreditTasks.removeValue(forKey: provider)?.cancel()
        consoleCreditReadings.removeValue(forKey: provider)
    }

    func applyConsoleCreditSettings(_ enabled: Set<ConsoleCreditProvider>) {
        for provider in ConsoleCreditProvider.allCases where !enabled.contains(provider) {
            resetConsoleCredits(provider)
        }
    }
}

import Foundation
import VibeBarCore

extension AppEnvironment {
    func refreshEnabledConsoleCredits(automatically: Bool = false) {
        let settings = settingsStore.settings
        let now = Date()
        for provider in settings.enabledConsoleCredits {
            if automatically,
               consoleCreditReadings[provider]?.isDueForAutomaticRefresh(
                   intervalSeconds: settings.refreshIntervalSeconds, now: now
               ) == false {
                continue
            }
            refreshConsoleCredits(provider)
        }
    }

    func refreshConsoleCredits(_ provider: ConsoleCreditProvider, allowKeychainPrompt: Bool = false) {
        guard !DemoMode.isEnabled,
              settingsStore.settings.enabledConsoleCredits.contains(provider),
              consoleCreditTasks[provider] == nil else { return }

        let startedAt = Date()
        consoleCreditTasks[provider] = Task.detached(priority: .utility) { [weak self] in
            let access = ConsoleBrowserCreditAccess(allowKeychainPrompt: allowKeychainPrompt)
            let decision = await ExitRegionGuard.shared.evaluate(.console(provider))
            let observation = if let refusal = ConsoleCreditObservation.refusal(decision) {
                refusal
            } else {
                switch provider {
                case .anthropic: await AnthropicConsoleCreditReader().readObservation(using: access)
                case .typeSafe: await TypeSafeConsoleCreditReader().readObservation(using: access)
                case .openAI: await OpenAIConsoleCreditReader().readStoredObservation()
                }
            }
            await self?.finishConsoleCreditRefresh(provider, observation: observation, startedAt: startedAt)
        }
    }

    private func finishConsoleCreditRefresh(
        _ provider: ConsoleCreditProvider, observation: ConsoleCreditObservation, startedAt: Date
    ) {
        guard !Task.isCancelled, settingsStore.settings.enabledConsoleCredits.contains(provider) else { return }
        consoleCreditTasks[provider] = nil
        consoleCreditReadings[provider, default: ConsoleCreditReading()].record(observation, startedAt: startedAt)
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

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

    /// `importingFromBrowser` is the person pressing Import from Browser.
    func refreshConsoleCredits(_ provider: ConsoleCreditProvider, importingFromBrowser: Bool = false) {
        guard !DemoMode.isEnabled,
              settingsStore.settings.enabledConsoleCredits.contains(provider),
              consoleCreditTasks[provider] == nil else { return }

        let startedAt = Date()
        consoleCreditTasks[provider] = Task.detached(priority: .utility) { [weak self] in
            let access = ConsoleBrowserCreditAccess(allowKeychainPrompt: importingFromBrowser)
            let observation = await ExitRegionGuard.shared.run(
                .console(provider), refused: ConsoleCreditObservation.refused
            ) {
                switch provider {
                case .anthropic: await AnthropicConsoleCreditReader().readObservation(using: access)
                case .openAI where importingFromBrowser: await OpenAIConsoleCreditReader().importObservation()
                case .openAI: await OpenAIConsoleCreditReader().readStoredObservation()
                case .googleCloud: await GoogleCloudCreditReader().readObservation(using: access)
                }
            }
            if !Task.isCancelled, case let .success(credits) = observation.result {
                await APICreditForecastStore.shared.observe(credits)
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

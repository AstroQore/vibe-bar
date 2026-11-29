import Combine
import CoreGraphics
import Foundation
import VibeBarCore

/// App-lifetime glue for the opt-in daily skill update check.
///
/// With `AppSettings.skillsPeriodicUpdateCheck` off — the default — this
/// holds no timer and makes no request. With it on, a slow loop asks
/// `SkillPeriodicUpdateChecker` every few minutes whether a check is due; the
/// checker only goes online when 24 hours (plus jitter) have passed since the
/// last check of any kind *and* the Mac has been idle for a while, so the
/// download never competes with the user. Results land in `SkillsService`,
/// where the Skills page picks them up the next time it polls. Nothing here
/// updates a skill.
@MainActor
final class SkillUpdateCheckDriver {
    /// How often the loop asks whether a check is due. Coarse on purpose:
    /// the interval it enforces is a day.
    nonisolated static let tickInterval: Duration = .seconds(10 * 60)
    /// Seconds without keyboard or mouse input that count as idle.
    nonisolated static let idleThreshold: TimeInterval = 3 * 60

    private let checker: SkillPeriodicUpdateChecker
    private var loop: Task<Void, Never>?
    private var cancellable: AnyCancellable?

    init(service: SkillsService, settings: SettingsStore) {
        checker = SkillPeriodicUpdateChecker(
            check: { _ = await service.checkForUpdates() },
            lastCheckedAt: { await service.lastUpdateCheck().checkedAt },
            isIdle: { Self.userIsIdle() }
        )
        cancellable = settings.$settings
            .map(\.skillsPeriodicUpdateCheck)
            .removeDuplicates()
            .sink { [weak self] isOn in self?.apply(isOn) }
    }

    func stop() {
        cancellable = nil
        apply(false)
    }

    private func apply(_ isOn: Bool) {
        let checker = self.checker
        loop?.cancel()
        loop = nil
        Task { await checker.setEnabled(isOn) }
        guard isOn else { return }
        loop = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: Self.tickInterval)
                } catch {
                    return
                }
                await checker.tick()
            }
        }
    }

    /// System-wide input idle time. Reads a counter; no event tap, no
    /// permission prompt.
    nonisolated static func userIsIdle() -> Bool {
        guard let anyInput = CGEventType(rawValue: UInt32.max) else { return false }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        return idle >= idleThreshold
    }
}

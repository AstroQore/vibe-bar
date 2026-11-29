import AppKit
import CryptoKit
import Foundation
import UserNotifications
import VibeBarCore

/// Delivers quota alerts as macOS notifications.
///
/// What is due is decided in Core (`QuotaAlertEvaluator`, through the
/// `QuotaAlertStateStore` actor that also keeps the "already said" record);
/// this class only turns alerts into notification requests and owns the
/// permission dance:
///
/// - Permission is asked **once, and only when the user turns alerts on** in
///   Settings (`requestAuthorizationIfNeeded`). Launch never asks; reading the
///   current status (`refreshAuthorizationStatus`) never prompts.
/// - A refusal is final from here: the Settings pane shows it and links to
///   System Settings, and nothing asks again.
/// - `UNUserNotificationCenter` is only touched when the process runs from an
///   `.app` bundle with a bundle identifier — `swift run`, `swift test` and a
///   bare executable have none, and the framework traps without one — and
///   never in demo mode.
///
/// Notification text carries the provider, the window and the numbers; never
/// an email, an account id or a token. A tool with several accounts names
/// the account through `EmailMasker`'s masked label only.
@MainActor
final class QuotaAlertNotifier: NSObject, ObservableObject {
    enum Authorization: Equatable {
        case checking
        case unavailable
        case notDetermined
        case denied
        case allowed
        /// The request itself failed and macOS still has no answer on
        /// record — what an app the system will not register for
        /// notifications sees (for example a build it does not accept).
        case requestFailed
    }

    @Published private(set) var authorization: Authorization = .checking

    /// Opens the popover when a notification is clicked. Set by the
    /// environment once the status item exists.
    var openPopover: (() -> Void)?

    private let store: QuotaAlertStateStore
    private var evaluation: Task<Void, Never>?
    private var pendingEvaluation: (@MainActor () -> Input?)?

    struct Input {
        let snapshots: [QuotaAlertSnapshot]
        let settings: QuotaAlertSettings
        let maxReadingAge: TimeInterval
        let hidesSpendFigures: Bool
    }

    init(store: QuotaAlertStateStore = QuotaAlertStateStore()) {
        self.store = store
        super.init()
    }

    /// Whether this process can use the notification center at all.
    nonisolated static var isAvailable: Bool {
        guard !DemoMode.isEnabled else { return false }
        let bundle = Bundle.main
        return bundle.bundleURL.pathExtension == "app" && bundle.bundleIdentifier != nil
    }

    /// Installs the click handler. Setting a delegate never prompts.
    func install() {
        guard Self.isAvailable else {
            authorization = .unavailable
            return
        }
        UNUserNotificationCenter.current().delegate = self
    }

    /// Reads the current permission without asking for it.
    func refreshAuthorizationStatus() {
        guard Self.isAvailable else {
            authorization = .unavailable
            return
        }
        Task { @MainActor [weak self] in
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            self?.authorization = Self.map(settings.authorizationStatus)
        }
    }

    /// The one place permission is requested: the user just turned alerts on.
    func requestAuthorizationIfNeeded() {
        guard Self.isAvailable else {
            authorization = .unavailable
            return
        }
        Task { @MainActor [weak self] in
            let center = UNUserNotificationCenter.current()
            let current = await center.notificationSettings().authorizationStatus
            guard current == .notDetermined else {
                self?.authorization = Self.map(current)
                return
            }
            var failed = false
            do {
                _ = try await center.requestAuthorization(options: [.alert, .sound])
            } catch {
                failed = true
                SafeLog.warn("Notification permission request failed: \(SafeLog.sanitize(error.localizedDescription))")
            }
            let after = await center.notificationSettings().authorizationStatus
            self?.authorization = failed && after == .notDetermined ? .requestFailed : Self.map(after)
        }
    }

    func openSystemNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? "com.astroqore.VibeBar"
        let candidates = [
            "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)",
            "x-apple.systempreferences:com.apple.preference.notifications",
        ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
        }
    }

    /// Evaluate after a refresh. Evaluations never overlap: one arriving while
    /// another runs replaces whatever was waiting, and `input` is read only
    /// when its turn comes, so a burst of refreshes costs one pass over the
    /// latest numbers.
    func scheduleEvaluation(_ input: @escaping @MainActor () -> Input?) {
        guard Self.isAvailable else { return }
        pendingEvaluation = input
        guard evaluation == nil else { return }
        evaluation = Task { @MainActor [weak self] in
            while let self, let next = self.pendingEvaluation {
                self.pendingEvaluation = nil
                guard let input = next() else { continue }
                let alerts = await self.store.evaluate(
                    snapshots: input.snapshots,
                    settings: input.settings,
                    maxReadingAge: input.maxReadingAge,
                    hidesSpendFigures: input.hidesSpendFigures
                )
                if !alerts.isEmpty { await self.deliver(alerts) }
            }
            self?.evaluation = nil
        }
    }

    private func deliver(_ alerts: [QuotaAlert]) async {
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        authorization = Self.map(status)
        guard status == .authorized || status == .provisional else { return }
        let now = Date()
        for alert in alerts {
            let content = UNMutableNotificationContent()
            let text = QuotaAlertContent.make(alert, now: now)
            content.title = text.title
            content.body = text.body
            content.userInfo = ["tool": alert.tool.rawValue]
            let request = UNNotificationRequest(
                identifier: Self.requestIdentifier(alert),
                content: content,
                trigger: nil
            )
            do {
                try await center.add(request)
            } catch {
                SafeLog.warn("Posting a quota alert failed: \(SafeLog.sanitize(error.localizedDescription))")
            }
        }
    }

    /// The state key holds an account id; the notification center stores
    /// request identifiers, so it gets a digest instead.
    private static func requestIdentifier(_ alert: QuotaAlert) -> String {
        let digest = SHA256.hash(data: Data(alert.identifier.utf8))
        return "quota-alert." + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private static func map(_ status: UNAuthorizationStatus) -> Authorization {
        switch status {
        case .authorized, .provisional, .ephemeral: .allowed
        case .denied: .denied
        case .notDetermined: .notDetermined
        @unknown default: .denied
        }
    }
}

extension QuotaAlertNotifier: UNUserNotificationCenterDelegate {
    /// A menu-bar app is often "active"; show the banner anyway.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        await MainActor.run { [weak self] in
            self?.openPopover?()
        }
    }
}

/// The words of one notification. Localized at delivery, from the alert's
/// data; nothing here ever holds an email or an account id.
enum QuotaAlertContent {
    struct Text: Equatable {
        let title: String
        let body: String
    }

    static func make(_ alert: QuotaAlert, now: Date) -> Text {
        let provider = [alert.tool.displayName, alert.accountLabel]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        let window = windowLabel(alert)
        switch alert.kind {
        case .usageThreshold:
            let percent = Int((alert.usedPercent ?? 0).rounded(.down))
            var body = QuotaAlertStrings.usageThresholdBody(threshold: alert.threshold ?? percent)
            if let reset = ResetCountdownFormatter.stringWithAbsoluteTime(from: alert.resetAt, now: now) {
                body += " " + L10n.Quota.Reset.`in`(when: reset)
            }
            return Text(
                title: QuotaAlertStrings.usageThresholdTitle(provider: provider, window: window, percent: percent),
                body: body
            )
        case .unusedBeforeReset:
            let unused = Int((100 - (alert.usedPercent ?? 0)).rounded(.down))
            var body = QuotaAlertStrings.unusedBeforeResetBody(percent: unused)
            if let reset = ResetCountdownFormatter.stringWithAbsoluteTime(from: alert.resetAt, now: now) {
                body += " " + L10n.Quota.Reset.`in`(when: reset)
            }
            return Text(title: QuotaAlertStrings.unusedBeforeResetTitle(provider: provider, window: window), body: body)
        case .resetCreditsExpiring:
            let when = ResetCountdownFormatter.string(from: alert.resetAt, now: now) ?? ""
            return Text(
                title: QuotaAlertStrings.resetCreditsTitle(provider: provider),
                body: QuotaAlertStrings.resetCreditsBody(count: alert.creditCount ?? 1, when: when)
            )
        case .lowBalance:
            let body: String
            if let balance = alert.balanceUSD, let threshold = alert.balanceThresholdUSD {
                body = QuotaAlertStrings.lowBalanceBody(
                    amount: UsageFormatting.formatMicroUSD(Int64((balance * 1_000_000).rounded())),
                    threshold: UsageFormatting.formatMicroUSD(Int64((threshold * 1_000_000).rounded()))
                )
            } else {
                body = QuotaAlertStrings.lowBalanceBodyPrivate
            }
            return Text(title: QuotaAlertStrings.lowBalanceTitle(provider: provider), body: body)
        }
    }

    private static func windowLabel(_ alert: QuotaAlert) -> String {
        let title = alert.bucketTitle.map(QuotaGroupLabelLocalizer.displayComposed) ?? ""
        guard let group = alert.bucketGroupTitle, !group.isEmpty else { return title }
        return [QuotaGroupLabelLocalizer.display(group), title].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

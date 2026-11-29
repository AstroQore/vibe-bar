import Foundation
import VibeBarCore

/// Copy for quota alerts, window-size estimates and not-started windows that
/// the pinned `vibe-bar-i18n` catalogue does not have keys for yet.
///
/// Strings belong in that catalogue (`AGENTS.md` § 7.2) and this file is the
/// stop-gap until its keys are tagged and the pin is bumped: each member
/// names the catalogue key it is meant to become, carries the English and
/// Simplified Chinese text, and follows `AppLocalization`'s resolved
/// language on every read — nothing here is stored, so a language change
/// applies at once. When the keys land, replace each member's call sites
/// with the `L10n` member it names and delete this file. It is deliberately
/// not in `Scripts/lint_localization.py`'s manifest: every literal in it is
/// already paired, and the call sites hold no literal.
/// The compact countdown every tight surface draws for a bucket: the short
/// "Not started" for a window that has not begun, otherwise the countdown to
/// `QuotaBucket.countdownResetAt`. Nil when there is no reset to count to.
enum QuotaCountdownText {
    static func compact(for bucket: QuotaBucket?, now: Date) -> String? {
        guard let bucket else { return nil }
        if bucket.notStarted { return QuotaAlertStrings.notStartedShort }
        return ResetCountdownFormatter.string(from: bucket.countdownResetAt, now: now)
    }
}

enum QuotaAlertStrings {
    private static var isChinese: Bool { AppLocalization.resolvedLanguageCode == "zh-Hans" }

    private static func pick(_ english: String, _ chinese: String) -> String {
        isChinese ? chinese : english
    }

    // MARK: Not-started windows — quota.window.*

    /// quota.window.notStarted
    static var notStarted: String { pick("Not started · starts on first use", "未开始 · 首次使用后开始计时") }
    /// quota.window.notStartedShort — the mini window's and other tight
    /// surfaces' form of `notStarted`.
    static var notStartedShort: String { pick("Not started", "未开始") }
    /// quota.window.notStartedHelp
    static var notStartedHelp: String {
        pick(
            "This window has not begun. It starts counting at your next request, so there is no reset to count down to.",
            "该窗口尚未开始，会在你下一次请求时开始计时，因此没有可倒数的重置时间。"
        )
    }

    // MARK: Window-size estimate — quota.capacity.*

    /// quota.capacity.estimate — {tokens} {cost}
    static func capacityEstimate(tokens: String, cost: String) -> String {
        pick(
            "Whole window ≈ \(tokens) tokens · ≈ \(cost) (this Mac's usage only)",
            "本窗口约 ≈ \(tokens) tokens · ≈ \(cost)（仅按本机用量估算）"
        )
    }
    /// quota.capacity.estimateTokensOnly — {tokens}
    static func capacityEstimateTokensOnly(tokens: String) -> String {
        pick(
            "Whole window ≈ \(tokens) tokens (this Mac's usage only)",
            "本窗口约 ≈ \(tokens) tokens（仅按本机用量估算）"
        )
    }
    /// quota.capacity.help
    static var capacityHelp: String {
        pick(
            "Requests this Mac logged since the window began, divided by the share of the window used, at API list prices. Use on the web, in the desktop app, in cloud tasks or on other machines draws on the same allowance unseen, so the real window is at least this large.",
            "按窗口开始以来本机记录的请求量除以已用比例估算，花费按 API 列表价折算。网页端、桌面应用、云端任务或其他电脑的用量也消耗同一额度但这里看不到，所以实际窗口至少有这么大。"
        )
    }

    // MARK: Notifications — quota.alert.*

    /// quota.alert.usageThreshold.title — {provider} {window} {percent}
    static func usageThresholdTitle(provider: String, window: String, percent: Int) -> String {
        pick("\(provider): \(window) \(percent)% used", "\(provider)：\(window) 已用 \(percent)%")
    }
    /// quota.alert.usageThreshold.body — {threshold}
    static func usageThresholdBody(threshold: Int) -> String {
        pick("Past your \(threshold)% alert.", "已超过你设置的 \(threshold)% 提醒线。")
    }
    /// quota.alert.unusedBeforeReset.title — {provider} {window}
    static func unusedBeforeResetTitle(provider: String, window: String) -> String {
        pick("\(provider): \(window) renews soon", "\(provider)：\(window) 即将重置")
    }
    /// quota.alert.unusedBeforeReset.body — {percent}
    static func unusedBeforeResetBody(percent: Int) -> String {
        pick("\(percent)% of it is still unused.", "仍有 \(percent)% 未使用。")
    }
    /// quota.alert.resetCredits.title — {provider}
    static func resetCreditsTitle(provider: String) -> String {
        pick("\(provider): reset credits expiring", "\(provider)：重置券即将过期")
    }
    /// quota.alert.resetCredits.body — {count} {when}
    static func resetCreditsBody(count: Int, when: String) -> String {
        pick(
            "Reset credits expiring soon: \(count). The first lapses in \(when).",
            "即将过期的重置券：\(count) 张，最早一张 \(when) 后过期。"
        )
    }
    /// quota.alert.lowBalance.title — {provider}
    static func lowBalanceTitle(provider: String) -> String {
        pick("\(provider): balance low", "\(provider)：余额偏低")
    }
    /// quota.alert.lowBalance.body — {amount} {threshold}
    static func lowBalanceBody(amount: String, threshold: String) -> String {
        pick("Balance \(amount), at or below your \(threshold) alert.", "余额 \(amount)，已不高于你设置的 \(threshold)。")
    }
    /// quota.alert.lowBalance.bodyPrivate
    static var lowBalanceBodyPrivate: String {
        pick("The balance is at or below the amount you set.", "余额已不高于你设置的金额。")
    }

    // MARK: Settings — settings.quotaAlerts.*

    /// settings.section.quotaAlerts
    static var sectionTitle: String { pick("Quota Alerts", "额度提醒") }
    /// settings.quotaAlerts.intro
    static var intro: String {
        pick(
            "Optional macOS notifications when a quota needs attention. They are checked after each refresh, each is sent once per window cycle, and numbers kept from a failed refresh never send one.",
            "额度需要注意时，可选地通过 macOS 通知提醒你。每次刷新后检查，每个窗口周期只提醒一次；刷新失败时保留的旧数据不会触发提醒。"
        )
    }
    /// settings.quotaAlerts.enable
    static var enable: String { pick("Send quota alerts", "发送额度提醒") }
    /// settings.quotaAlerts.firstLook
    static var firstLook: String {
        pick(
            "Turning alerts on records what is already past a threshold without notifying.",
            "打开提醒时，已越过阈值的窗口只静默记录，不补发通知。"
        )
    }
    /// settings.quotaAlerts.permission
    static var permission: String { pick("Permission", "通知权限") }
    /// settings.quotaAlerts.permissionAllowed
    static var permissionAllowed: String { pick("Allowed", "已允许") }
    /// settings.quotaAlerts.permissionDenied
    static var permissionDenied: String {
        pick("Off for Vibe Bar in System Settings. No alerts can be shown.", "Vibe Bar 的通知已在系统设置中关闭，无法显示提醒。")
    }
    /// settings.quotaAlerts.permissionNotAsked
    static var permissionNotAsked: String {
        pick("Not asked yet. Turning alerts on asks macOS once.", "尚未请求。打开提醒时会向 macOS 请求一次。")
    }
    /// settings.quotaAlerts.permissionUnavailable
    static var permissionUnavailable: String {
        pick(
            "Notifications are unavailable here: Vibe Bar is not running from its app bundle.",
            "此处无法使用通知：Vibe Bar 不是以 .app 应用包运行的。"
        )
    }
    /// settings.quotaAlerts.permissionRequestFailed
    static var permissionRequestFailed: String {
        pick(
            "macOS did not register Vibe Bar for notifications. Check System Settings › Notifications; no alerts can be shown until it is listed and allowed there.",
            "macOS 没有为 Vibe Bar 注册通知。请检查「系统设置 › 通知」；在那里出现并被允许之前，无法显示提醒。"
        )
    }
    /// settings.quotaAlerts.permissionChecking
    static var permissionChecking: String { pick("Checking…", "正在检查…") }
    /// settings.quotaAlerts.openNotificationSettings
    static var openNotificationSettings: String { pick("Open Notification Settings…", "打开通知设置…") }
    /// settings.quotaAlerts.demoMode
    static var demoMode: String { pick("Demo mode never sends notifications.", "演示模式下不会发送通知。") }
    /// settings.quotaAlerts.privacyMode
    static var privacyMode: String {
        pick("With privacy mode on, alerts leave out dollar amounts.", "隐私模式开启时，提醒中不含金额。")
    }

    /// settings.quotaAlerts.notify
    static var notify: String { pick("Notify", "提醒") }
    /// settings.quotaAlerts.usageThreshold
    static var usageThreshold: String { pick("When a window reaches a threshold", "窗口用量达到阈值时") }
    /// settings.quotaAlerts.thresholds
    static var thresholds: String { pick("Thresholds (% used)", "阈值（已用 %）") }
    /// settings.quotaAlerts.thresholdsDetail
    static var thresholdsDetail: String {
        pick(
            "Up to four, separated by commas. A read past two at once sends only the higher.",
            "最多四个，用逗号分隔。一次越过两个阈值时只提醒较高的那个。"
        )
    }
    /// settings.quotaAlerts.unusedBeforeReset
    static var unusedBeforeReset: String {
        pick("Before a weekly or longer window renews with much unused", "周及更长窗口重置前仍有大量剩余时")
    }
    /// settings.quotaAlerts.hoursBeforeReset — {hours}
    static func hoursBeforeReset(_ hours: Int) -> String {
        pick("Within \(hours) h of the reset", "重置前 \(hours) 小时内")
    }
    /// settings.quotaAlerts.minimumUnused — {percent}
    static func minimumUnused(_ percent: Int) -> String {
        pick("At least \(percent)% unused", "剩余至少 \(percent)%")
    }
    /// settings.quotaAlerts.resetCredits
    static var resetCredits: String { pick("Before reset credits expire", "重置券过期前") }
    /// settings.quotaAlerts.hoursBeforeExpiry — {hours}
    static func hoursBeforeExpiry(_ hours: Int) -> String {
        pick("Within \(hours) h of expiry", "过期前 \(hours) 小时内")
    }
    /// settings.quotaAlerts.lowBalance
    static var lowBalance: String { pick("When a balance falls to an amount", "余额低于设定金额时") }
    /// settings.quotaAlerts.lowBalanceAmount — {amount}
    static func lowBalanceAmount(_ amount: String) -> String {
        pick("At or below \(amount)", "不高于 \(amount)")
    }
    /// settings.quotaAlerts.lowBalanceDetail
    static var lowBalanceDetail: String {
        pick(
            "For providers that report a dollar balance: Codex credits, OpenRouter, Ollama.",
            "适用于报告美元余额的服务商：Codex 额度、OpenRouter、Ollama。"
        )
    }
    /// settings.quotaAlerts.mute
    static var mute: String { pick("Alerts by provider", "按服务商") }
    /// settings.quotaAlerts.muteDetail
    static var muteDetail: String {
        pick(
            "A provider switched off here is still tracked, so switching it back on does not send a backlog.",
            "这里关闭的服务商仍会静默记录，重新打开时不会补发积压的提醒。"
        )
    }
}

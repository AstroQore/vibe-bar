import Foundation

/// Wording of the source switches that the pinned catalogue does not carry
/// yet. Each entry names the key that replaces it; once a release of
/// `vibe-bar-i18n` has them, every body becomes that key and this file goes.
/// Until then an entry uses an existing sentence that is true here, and is
/// nil where there is none.
public enum SourceSwitchCopy {
    /// `settings.sources.subscriptionQuota`
    public static var subscriptionQuota: String { L10n.Onboarding.Welcome.Quotas.title }

    /// `quota.credits.subscription`
    public static var subscriptionCredits: String {
        L10n.Onboarding.Step.Subscriptions.title + " · " + L10n.Quota.Misc.creditBalance
    }

    /// `quota.empty.hidden`
    public static var turnedOff: String { L10n.Common.off }

    /// `settings.provider.show`
    public static var showProvider: String { L10n.Settings.Sidebar.enableProvider }

    /// `settings.provider.hide`
    public static var hideProvider: String { L10n.Settings.Sidebar.disableProvider }

    /// `settings.sources.title`
    public static var sourcesTitle: String { L10n.Settings.usageSource }

    /// `settings.sources.help`
    public static var sourcesHelp: String? { nil }

    /// `settings.sources.readWhileOn`
    public static var readWhileOn: String? { nil }

    /// `settings.sources.sharedSignIn`
    public static func sharedSignIn(source: String) -> String { L10n.Settings.planFollows(provider: source) }

    /// `settings.sources.notReported`
    public static var notReported: String { L10n.Common.noData }

    /// `settings.sources.savedLayoutsOnly`
    public static var savedLayoutsOnly: String? { nil }

    /// `settings.sources.hideInLayouts`
    public static var hideInLayouts: String { L10n.Settings.Sidebar.disableProvider }

    /// `settings.sources.platformToken`
    public static var platformToken: String { "OpenAI Platform · " + OpenAIConsoleCredentialStore.sessionPrefix + "…" }

    /// `settings.sources.platformTokenHelp`
    public static var platformTokenHelp: String { L10n.Settings.RouteHealth.savedInKeychain }

    /// `settings.sources.cursorSession`
    public static var cursorSession: String { "cursor.com" }

    /// `settings.sources.cursorSessionHelp`
    public static var cursorSessionHelp: String? { nil }

    /// The reworded `cost.spaceXAI.empty`, which names Grok Build.
    public static var spaceXAICostEmpty: String { L10n.Cost.noUsageYet }
}

extension DisplayItem {
    /// What the source is called, in Settings and beside its figures.
    public var name: String {
        switch id {
        case .chatGPTQuota, .claudeQuota: SourceSwitchCopy.subscriptionQuota
        case .chatGPTCredits, .claudeCredits: SourceSwitchCopy.subscriptionCredits
        case .openAIAPICredits, .anthropicAPICredits, .googleAPICredits: L10n.Quota.Wallet.apiBalance
        case .claudeDuet: "Duet"
        // One switch for the family, named after the product it became.
        case .grokAll: ToolType.cursor.quotaSubProviderName()
        default: tools.first?.quotaSubProviderName() ?? id.rawValue
        }
    }
}

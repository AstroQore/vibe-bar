import Foundation

/// The account selection used by scheduled refreshes and device sync.
public enum QuotaAccountPolicy {
    public static func candidates(_ accounts: [AccountIdentity], settings: AppSettings) -> [AccountIdentity] {
        let dedicated = ToolType.dedicatedCardProviders.compactMap { tool in
            accounts.first { $0.tool == tool }
        }
        let misc = settings.visibleMiscProviderInstances.compactMap { instance in
            let id = AccountStore.miscAccountId(forInstanceID: instance.id)
            return accounts.first { $0.id == id }
        }
        return dedicated + misc
    }

    public static func automaticallyPolled(_ candidates: [AccountIdentity], grok: AccountQuota?) -> [AccountIdentity] {
        XSubscriptionPolicy.automaticallyPolledAccounts(candidates, grok: grok)
    }

    public static func publishableAccountIDs(_ accounts: [AccountIdentity], settings: AppSettings,
                                             grok: AccountQuota?) -> Set<String> {
        Set(automaticallyPolled(candidates(accounts, settings: settings), grok: grok)
            .filter(hasUsableSource).map(\.id))
    }

    private static func hasUsableSource(_ account: AccountIdentity) -> Bool {
        // Most Misc page identities carry a placeholder source even when
        // their adapters have credentials. These two report their real state.
        account.source != .notConfigured || (account.tool.isMiscPageProvider
            && account.tool != .openCodeGo && account.tool != .vercelTokenPass)
    }
}

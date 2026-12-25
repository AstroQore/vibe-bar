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
        Set(automaticallyPolled(candidates(accounts, settings: settings), grok: grok).map(\.id))
    }
}

/// The application takes one local reading of both quota accounts and pool
/// membership before handing either to the asynchronous sync pass.
public struct DeviceSyncQuotaInput {
    public let accounts: [DeviceSyncLocalQuota]
    public let sharedPool: DeviceSyncQuotaSharedPool?

    public init(accounts local: [DeviceSyncLocalQuota] = [], settings: AppSettings = .default) {
        let grok = local.first { $0.identity.tool == .grok }
        let cursor = local.first { $0.identity.tool == .cursor }
        let eligible = QuotaAccountPolicy.publishableAccountIDs(local.map(\.identity), settings: settings,
                                                               grok: grok?.snapshot)
        // TypeSafe is local until the wire vocabulary and peer viewers can represent it.
        accounts = local.filter { $0.identity.tool != .typeSafe }
            .map { $0.withPublicationEligibility(eligible.contains($0.identity.id)) }
        func failed(_ account: DeviceSyncLocalQuota) -> Bool {
            account.state == .refreshFailed || account.state == .needsSignIn
        }
        sharedPool = DeviceSyncQuotaSharedPool.spaceXAI(
            grok: grok.map { ($0.identity.id, $0.snapshot, failed($0)) },
            cursor: cursor.map { ($0.identity.id, $0.snapshot, failed($0), $0.identity.source != .notConfigured) })
    }
}

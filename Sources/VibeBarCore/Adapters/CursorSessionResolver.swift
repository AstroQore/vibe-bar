import Foundation

struct CursorSessionResolutionPlan: Sendable {
    let preferred: MiscCookieResolver.Resolution?
    let fallbacks: [MiscCookieResolver.Resolution]
    /// Cursor.app is signed in but stores its token encrypted, so it gave
    /// no `preferred` session (`CursorAppStoredSession.encrypted`).
    var appSessionEncrypted: Bool = false

    var isEmpty: Bool { preferred == nil && fallbacks.isEmpty }

    /// The error for a plan with nothing left to try: the specific
    /// encrypted-token state when that is why, otherwise "no account".
    var exhaustedError: QuotaError {
        appSessionEncrypted ? .cursorSessionEncrypted : .noCredential
    }
}

/// Resolves one Cursor account without mixing identities.
///
/// Automatic mode prefers Cursor.app's active session. Browser/manual cookie
/// slots remain a fallback for machines where Cursor.app is absent or logged
/// out, and preserve the existing `misc-cursor` Keychain account during the
/// move from the Misc page into the SpaceXAI provider family.
enum CursorSessionResolver {
    /// Still built by `AccountStore.miscAccountId` even though Cursor is no
    /// longer a Misc-page provider. The value (`misc-cursor`) is the account
    /// id already written into `accounts.json`, the Keychain items, the fill
    /// timeline, the forecast timeline, and the subscription history — the
    /// helper is a naming accident, not a claim about the tier. Renaming it
    /// would orphan every one of those caches, so it stays as-is; the tier
    /// question is answered by `ToolType.supportsDedicatedCard`, not here.
    static let stableAccountID = AccountStore.miscAccountId(for: .cursor)

    static func plan(
        account: AccountIdentity? = nil,
        homeDirectory: String = RealHomeDirectory.path,
        now: Date = Date()
    ) -> CursorSessionResolutionPlan {
        let fallbacks: [MiscCookieResolver.Resolution]
        if let account {
            fallbacks = MiscCookieResolver.resolveAll(for: CursorQuotaAdapter.cookieSpec, account: account)
        } else {
            fallbacks = MiscCookieResolver.resolveAll(
                for: CursorQuotaAdapter.cookieSpec,
                instanceID: ToolType.cursor.rawValue
            )
        }

        let stored = (try? CursorAppAuthStore(homeDirectory: homeDirectory).loadStoredSession(now: now)) ?? .unavailable
        if case .usable(let session) = stored,
           let header = try? session.cookieHeader() {
            let preferred = MiscCookieResolver.Resolution(
                slotID: nil,
                header: header,
                sourceLabel: "Cursor.app"
            )
            return CursorSessionResolutionPlan(
                preferred: preferred,
                fallbacks: fallbacks.filter { $0.header != header }
            )
        }
        return CursorSessionResolutionPlan(
            preferred: nil,
            fallbacks: fallbacks,
            appSessionEncrypted: stored == .encrypted
        )
    }

    static func accountIdentity(
        homeDirectory: String = RealHomeDirectory.path,
        now: Date = Date()
    ) -> AccountIdentity {
        let appSession = try? CursorAppAuthStore(homeDirectory: homeDirectory).loadSession(now: now)
        let identity = appSession?.identity
        let hasCookieFallback = MiscCookieSlotStore.hasAnySlot(for: .cursor)
        let source: CredentialSource = appSession != nil
            ? .cliDetected
            : (hasCookieFallback ? .browserCookie : .notConfigured)
        return AccountIdentity(
            id: stableAccountID,
            tool: .cursor,
            email: identity?.email,
            alias: "Cursor",
            source: source,
            allowsWebFallback: hasCookieFallback,
            allowsCLIFallback: appSession != nil,
            allowsOAuthFallback: false,
            createdAt: now,
            updatedAt: now
        )
    }
}

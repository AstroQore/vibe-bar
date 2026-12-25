import Foundation

public enum QuotaError: Error, Equatable, Hashable, Sendable {
    case noCredential
    case needsLogin
    /// The key we hold was rejected by the provider (typically HTTP
    /// 401/403 on an API-key, PAT, or AK/SK path).
    ///
    /// Distinct from `.needsLogin`, which means "the browser session
    /// expired — sign in again": on a key provider there is no session to
    /// refresh, only a credential to replace, and telling the user to
    /// re-login sends them to the wrong control entirely. The associated
    /// message names the field and the fix; it is provider copy, never a
    /// credential value.
    case credentialRejected(String)
    case network(String)
    case accessProtection(Int)
    case httpStatus(Int)
    case rateLimited
    case openCodeGoSubscriptionRequired
    /// Cursor.app is signed in, but stores its token encrypted at rest
    /// (Cursor 3.32+). Quota refresh leaves the encrypted token to the
    /// explicit account-events probe. Quota can still use Cursor browser
    /// cookies or the shared pool through Grok on The X Subscription.
    case cursorSessionEncrypted
    /// `ExitRegionGuard` sent the provider nothing: its hosts are reached
    /// from `country`, or could not say from where (nil), and the person
    /// allows only `allowed`.
    case exitRegionBlocked(country: String?, allowed: [String])
    case parseFailure(String)
    case notImplemented
    case unknown(String)

    public var userFacingMessage: String {
        switch self {
        case .noCredential:    return L10n.Error.noAccountFound
        case .needsLogin:      return L10n.Error.needsReLogin
        case .credentialRejected(let m):
            // The payload is the provider's own copy, so it stays as it
            // arrived: translating it here would mean inventing a Chinese
            // sentence for text this build has never seen.
            return m.isEmpty ? L10n.Error.credentialRejected : m
        case .network(let m):
            return m.isEmpty
                ? L10n.Error.network
                : L10n.Error.networkWithReason(reason: m)
        case .accessProtection: return L10n.Error.consoleAccessProtection
        case let .httpStatus(status):
            return L10n.Settings.Models.Error.http(status: status)
        case .rateLimited:     return L10n.Error.rateLimited
        case .openCodeGoSubscriptionRequired: return L10n.Error.openCodeGoSubscriptionRequired
        // Stop-gap copy until the catalogue has `error.cursorSessionEncrypted`
        // ("Cursor stores its sign-in encrypted — import cursor.com cookies,
        // or use the X Subscription pool."): the existing settings line says
        // the actionable half.
        case .cursorSessionEncrypted: return L10n.Settings.cursorNoSession
        case let .exitRegionBlocked(country, allowed):
            let allowed = allowed.joined(separator: ", ")
            return country.map { L10n.Error.ExitRegion.blocked(country: $0, allowed: allowed) }
                ?? L10n.Error.ExitRegion.unknown(allowed: allowed)
        // The adapter's own diagnosis is the whole point of the payload:
        // "no Coding Plan subscription on this account" is actionable in a
        // way "Response format changed" never was. Only a genuinely empty
        // message falls back to the generic line.
        case .parseFailure(let m):
            return m.isEmpty ? L10n.Error.parseFailure : m
        case .notImplemented:  return L10n.Error.notImplemented
        case .unknown(let m):
            return m.isEmpty
                ? L10n.Error.unknown
                : L10n.Error.unknownDetail(reason: m)
        }
    }

    /// The same text, safe to hand to `os_log`.
    ///
    /// `userFacingMessage` can carry a payload an adapter lifted verbatim
    /// out of a provider response, and `os_log` lines written at
    /// `.public` are readable outside this process and end up in
    /// sysdiagnose bundles.
    ///
    /// Both redactors run, because neither is sufficient alone:
    /// `SafeLog.sanitize` masks 20+ character token runs but an address
    /// splits at the `@` into two shorter ones, so `EmailMasker` has to go
    /// first. The pair is deliberately aggressive here — it also eats
    /// dotted hostnames, which a log line can afford to lose.
    public var logSafeMessage: String {
        if case .exitRegionBlocked = self { return Self.exitRegionSummary }
        return SafeLog.sanitize(ProviderDiagnosticRedactor.maskEmails(in: userFacingMessage))
    }

    /// The projection for the MCP surface, where the reader is an agent
    /// rather than the person whose machine this is.
    ///
    /// Same concern as `logSafeMessage`, different trade-off: an agent
    /// acting on "no Coding Plan subscription — set up the Agent Plan
    /// card" needs the actionable half of the message intact, so this
    /// masks addresses and opaque identifiers without flattening ordinary
    /// hostnames, and caps the length so a provider stack trace cannot
    /// flood the agent's context.
    public var agentFacingMessage: String {
        if case .exitRegionBlocked = self { return Self.exitRegionSummary }
        return ProviderDiagnosticRedactor.redact(userFacingMessage)
    }

    /// Where this Mac's traffic comes out stays on its own screen: logs and
    /// agents hear that the check refused, not which country it saw.
    private static let exitRegionSummary = "Not refreshed: the exit region check did not pass."

    /// True when the failure is about *which credential we hold* rather
    /// than about the response. Drives the cached-quota grace period in
    /// `QuotaService` and the silent cookie re-import in
    /// `MiscCookieAutoImporter`.
    public var isCredentialState: Bool {
        switch self {
        case .noCredential, .needsLogin, .credentialRejected, .cursorSessionEncrypted:
            return true
        case .network, .accessProtection, .httpStatus, .rateLimited, .exitRegionBlocked, .openCodeGoSubscriptionRequired, .parseFailure, .notImplemented, .unknown:
            return false
        }
    }
}

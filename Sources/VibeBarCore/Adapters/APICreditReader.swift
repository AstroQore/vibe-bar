import Foundation

public enum APICreditReadFailure: Error, Equatable, Sendable {
    case accessProtection(Int), httpStatus(Int)
    case noCredential, requiresConsoleSession, vaultUnavailable, browserUnavailable, sessionExpired, denied, decodingFailed, temporarilyUnavailable, rateLimited
    /// The browser's sign-in, or the session imported from it, is no longer
    /// accepted. Signing in there and importing again fixes it.
    case browserSignInNeeded
    /// `ExitRegionGuard` refused the read; the console was sent nothing.
    case exitRegionBlocked(country: String?, allowed: [String])
}

/// Reads one billing account using a provider-specific credential reference.
/// Resolve it inside the reader and preserve the last observation on failure.
///
/// Future attachment points:
/// - OpenAI Platform: an organization section on the OpenAI/Codex card.
/// - Anthropic Console: an API organization section on the Claude card.
/// - TypeSafe: its own misc provider, with one wallet set per organization.
/// - Google Cloud: a billing-account section on the Google company card,
///   beside Gemini and AntiGravity. Projects sharing a billing account share
///   its wallets. Attach to Gemini's account extras only for a verified
///   one-to-one binding.
public protocol APICreditReader: Sendable {
    associatedtype CredentialHandle: Sendable

    func readCredits(using credential: CredentialHandle) async -> Result<APICredits, APICreditReadFailure>
}

import CryptoKit
import Foundation

// The hosted Vibe Bar relay's control plane: the address it lives at, the
// PKCE pair a native sign-in uses, the callback it ends with, and the
// shapes its answers come in. Pure and tested; the HTTP client is in
// `ControlPlaneClient`, the web sheet in the App target.

/// A control-plane address: a bare `https` origin. Its canonical text also
/// names the Keychain entry of the sign-in made there, so a token issued by
/// one control plane is never offered to another.
public struct ControlPlaneOrigin: Sendable, Equatable, Hashable {
    /// AstroQore's hosted control plane.
    public static let `default` = ControlPlaneOrigin(canonical: "https://vibebar.aqor.io")

    /// `scheme://host[:port]`, lower case, no trailing slash.
    public let text: String
    public var url: URL { URL(string: text)! }

    private init(canonical: String) { text = canonical }

    /// Accepts what a person types: a missing scheme means `https`, and a
    /// trailing slash is forgiven. Refused: any other scheme, user names or
    /// passwords, a path, a query or a fragment. `allowLoopback` (tests only)
    /// also accepts `http://127.0.0.1:<port>`.
    public init(_ text: String, allowLoopback: Bool = false) throws {
        var address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { throw ControlPlaneError.invalidAddress }
        if !address.contains("://") { address = "https://" + address }
        guard let components = URLComponents(string: address),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.path.isEmpty || components.path == "/",
              components.query == nil, components.fragment == nil,
              host.range(of: #"\A[a-z0-9.-]+\z"#, options: .regularExpression) != nil,
              components.port.map({ (1...65535).contains($0) }) ?? true
        else { throw ControlPlaneError.invalidAddress }
        let loopback = allowLoopback && scheme == "http" && host == "127.0.0.1" && components.port != nil
        guard scheme == "https" || loopback else { throw ControlPlaneError.invalidAddress }
        self.text = "\(scheme)://\(host)" + (components.port.map { ":\($0)" } ?? "")
    }
}

/// RFC 7636 proof key. The verifier stays in this process until the code
/// exchange; only the challenge goes into the sign-in address.
public struct ControlPlanePKCE: Sendable, Equatable {
    public let verifier: String

    public var challenge: String { Self.challenge(for: verifier) }

    /// 32 random bytes, which encode to the 43-character minimum.
    public init() {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "no system randomness")
        verifier = Self.base64URL(Data(bytes))
    }

    public init(verifier: String) throws {
        guard verifier.range(of: #"\A[A-Za-z0-9._~-]{43,128}\z"#, options: .regularExpression) != nil else {
            throw ControlPlaneError.invalidRequest
        }
        self.verifier = verifier
    }

    /// `BASE64URL(SHA256(ASCII(verifier)))`, unpadded: the S256 method.
    public static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Why the control plane ended a sign-in with `?error=`. Only these words
/// are recognised; anything else is `unknown` and is never shown as text.
public enum ControlPlaneSignInFailure: String, Sendable, Equatable {
    case badRequest = "bad_request"
    case stateMismatch = "state_mismatch"
    case accessDenied = "access_denied"
    case notConfigured = "not_configured"
    case exchange, profile, unavailable, unknown
}

/// The address a native sign-in returns to: `vibebar://auth/callback` with
/// exactly one of `code` or `error`. Everything else is refused, so a page
/// cannot smuggle a second parameter or a code of the wrong shape through.
public enum ControlPlaneCallback: Sendable, Equatable {
    case code(String)
    case failure(ControlPlaneSignInFailure)

    public static let scheme = "vibebar"

    public init(_ url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == Self.scheme,
              components.host?.lowercased() == "auth", components.path == "/callback",
              components.user == nil, components.password == nil, components.port == nil,
              components.fragment == nil,
              let items = components.queryItems, items.count == 1, let value = items[0].value
        else { throw ControlPlaneError.invalidCallback }
        switch items[0].name {
        case "code":
            guard value.range(of: #"\A[A-Za-z0-9_-]{43}\z"#, options: .regularExpression) != nil else {
                throw ControlPlaneError.invalidCallback
            }
            self = .code(value)
        case "error":
            self = .failure(ControlPlaneSignInFailure(rawValue: value) ?? .unknown)
        default:
            throw ControlPlaneError.invalidCallback
        }
    }
}

/// A platform token and whose it is. Kept in the credential vault behind
/// `ControlPlaneCredentialStore`; never in settings, a file or a log.
public struct ControlPlaneSession: Codable, Sendable, Equatable {
    public let token: String
    /// The GitHub user name, for "Signed in as".
    public let handle: String
    public let expiresAt: Date?
    /// The control plane's id for the account, when it sent one: what tells
    /// two sign-ins apart (`OfficialRelayCreation.Owner`). Absent from a
    /// session stored by an earlier build.
    public let userID: String?
    /// The hosted-relay creation this sign-in left unfinished: its request
    /// id, not a secret, kept beside the token so a closed sheet resumes it
    /// (`OfficialRelayPendingCreation`). Absent from a session stored by an
    /// earlier build, and gone with the token on sign-out.
    public var pendingCreation: OfficialRelayPendingCreation?

    public init(token: String, handle: String, expiresAt: Date?, userID: String? = nil,
                pendingCreation: OfficialRelayPendingCreation? = nil) {
        self.token = token
        self.handle = handle
        self.expiresAt = expiresAt
        self.userID = userID
        self.pendingCreation = pendingCreation
    }

    private enum CodingKeys: String, CodingKey {
        case token, handle, expiresAt = "expires_at", userID = "user_id", pendingCreation = "pending_creation"
    }
}

/// One relay node the control plane offers.
public struct ControlPlaneRegion: Sendable, Equatable, Identifiable {
    /// What a creation request names.
    public let id: String
    /// The geographic label.
    public let region: String
    public let name: String
    public let relay: SyncRelayOrigin
    public let isDefault: Bool

    public init(id: String, region: String, name: String, relay: SyncRelayOrigin, isDefault: Bool) {
        self.id = id
        self.region = region
        self.name = name
        self.relay = relay
        self.isDefault = isDefault
    }
}

/// A group the account already belongs to, from `409 workspace_exists`.
public struct ControlPlaneWorkspaceSummary: Sendable, Equatable {
    public let id: String
    public let name: String
    public let role: String
    public let region: String?
}

/// What `POST /api/v2/bootstrap` sends: two public keys, the region, the
/// creation's request id. No name, no usage, no private key.
public struct ControlPlaneBootstrapRequest: Sendable, Equatable {
    public let signing: String
    public let agreement: String
    public let region: String?
    public let requestID: UUID
    public let createNew: Bool

    public init(signing: String, agreement: String, region: String?, requestID: UUID, createNew: Bool) {
        self.signing = signing
        self.agreement = agreement
        self.region = region
        self.requestID = requestID
        self.createNew = createNew
    }
}

/// The first device's relay credential and the relay it is for.
public struct ControlPlaneFirstDevice: Sendable {
    public let credential: SyncFirstDeviceCredential
    public let relay: SyncRelayOrigin

    public init(credential: SyncFirstDeviceCredential, relay: SyncRelayOrigin) {
        self.credential = credential
        self.relay = relay
    }
}

public enum ControlPlaneError: Error, Sendable, Equatable {
    case invalidAddress, invalidCallback
    case signInFailed(ControlPlaneSignInFailure)
    case signInCancelled
    case unauthorized, invalidGrant, invalidRequest, rateLimited
    case workspaceExists([ControlPlaneWorkspaceSummary])
    case workspaceLimit
    /// `403 access_closed`: the hosted relay is not open to this account
    /// yet (early access). Final: nothing was created, and asking again
    /// changes nothing until the account is let in.
    case accessClosed
    /// The node id the request is already bound to.
    case regionMismatch(String)
    case unknownRegion, workspaceSuspended, pendingReconciliation, tokenConflict, forbidden, notFound
    case unavailable(retryAfter: Duration?)
    /// No HTTP answer at all: the request may or may not have arrived.
    case network
    case invalidResponse
    case httpStatus(Int)
    /// The control plane offers no region to create a group in.
    case noRegions
    /// The credential vault did not delete the platform token: it is still
    /// on this Mac, so it is still shown as signed in.
    case keychain
}

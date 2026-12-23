import Foundation

/// The hosted relay's control-plane API, and nothing else: sign-in start
/// address, code exchange, sign-out, the region list and first-device
/// bootstrap (`docs/device-sync-official-relay.md`).
///
/// One request per call; retrying is the caller's decision
/// (`OfficialRelayBootstrapAttempt`). The live transport stores no cookie,
/// caches nothing, follows no redirect — a redirect would move the platform
/// token or the one-time code to a host nobody chose — sends the bare
/// `VibeBar` user agent, and stops reading an answer past `maximumBody`.
public struct ControlPlaneClient: Sendable {
    public static let maximumBody = 1 << 20
    /// The most regions a control plane may offer; the rest are ignored.
    public static let maximumRegions = 32

    public struct Response: Sendable {
        public let status: Int
        public let body: Data
        public let retryAfter: String?

        public init(status: Int, body: Data, retryAfter: String? = nil) {
            self.status = status
            self.body = body
            self.retryAfter = retryAfter
        }
    }

    public typealias Transport = @Sendable (URLRequest) async throws -> Response

    public let origin: ControlPlaneOrigin
    private let allowLoopback: Bool
    private let transport: Transport

    public init(origin: ControlPlaneOrigin, allowLoopback: Bool = false, transport: Transport? = nil) {
        self.origin = origin
        self.allowLoopback = allowLoopback
        if let transport {
            self.transport = transport
        } else {
            self.transport = { try await Self.receive($0, session: Self.liveSession) }
        }
    }

    /// One session for every live client: a client is made per action, and a
    /// session per client would never be invalidated.
    private static let liveSession = makeSession()

    public static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 40
        return URLSession(configuration: config, delegate: RemoteNoRedirectDelegate(), delegateQueue: nil)
    }

    /// Where the web sheet starts. Carries only the PKCE challenge.
    public func signInURL(challenge: String) -> URL {
        var components = URLComponents(url: origin.url, resolvingAgainstBaseURL: false)!
        components.path = "/api/v1/auth/github/start"
        components.queryItems = [.init(name: "client", value: "native"), .init(name: "code_challenge", value: challenge),
                                 .init(name: "code_challenge_method", value: "S256")]
        return components.url!
    }

    public func exchange(code: String, verifier: String) async throws -> ControlPlaneSession {
        let body = try Self.json(["code": code, "code_verifier": verifier])
        let object = try await send("/api/v1/auth/token", method: "POST", body: body, expect: 200)
        guard let value = object as? [String: Any], let token = value["token"] as? String,
              token.range(of: #"\A[A-Za-z0-9_-]{16,256}\z"#, options: .regularExpression) != nil,
              let user = value["user"] as? [String: Any] else { throw ControlPlaneError.invalidResponse }
        let handle = (user["handle"] as? String) ?? (user["displayName"] as? String) ?? ""
        let expires = (value["expires_at"] as? String).flatMap { try? Date($0, strategy: .iso8601) }
            ?? (value["expires_at"] as? String).flatMap(Self.fractionalDate)
        let id = (user["id"] as? String) ?? (user["id"] as? NSNumber).map(\.stringValue)
        return ControlPlaneSession(token: token, handle: String(handle.prefix(64)), expiresAt: expires,
                                   userID: id.flatMap { $0.isEmpty ? nil : String($0.prefix(64)) })
    }

    /// Revokes the token on the server. A missing or unknown token is not an
    /// error there either.
    public func logout(token: String) async throws {
        _ = try await send("/api/v1/auth/logout", method: "POST", token: token, expect: 204)
    }

    /// The nodes a group can be created on, at most `maximumRegions`.
    /// Entries whose relay address is not an acceptable origin are dropped
    /// rather than offered.
    public func regions() async throws -> [ControlPlaneRegion] {
        let object = try await send("/api/v2/regions", method: "GET", expect: 200)
        guard let list = object as? [[String: Any]] else { throw ControlPlaneError.invalidResponse }
        return list.prefix(Self.maximumRegions).compactMap { entry in
            guard let id = entry["id"] as? String, id.range(of: #"\A[a-z0-9]+(?:-[a-z0-9]+)*\z"#, options: .regularExpression) != nil,
                  let address = entry["relay_url"] as? String,
                  let relay = try? SyncRelayOrigin(address, allowLoopback: allowLoopback) else { return nil }
            let name = (entry["name"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(64)) } ?? id
            return ControlPlaneRegion(id: id, region: String(((entry["region"] as? String) ?? "").prefix(64)), name: name,
                                      relay: relay, isDefault: (entry["default"] as? Bool) == true)
        }
    }

    public func bootstrap(token: String, request: ControlPlaneBootstrapRequest) async throws -> ControlPlaneFirstDevice {
        var fields: [String: Any] = ["signing": request.signing, "agreement": request.agreement,
                                     "request_id": request.requestID.uuidString.lowercased()]
        if let region = request.region { fields["region"] = region }
        if request.createNew { fields["new"] = true }
        let object = try await send("/api/v2/bootstrap", method: "POST", token: token, body: try Self.json(fields), expect: 201)
        guard let value = object as? [String: Any], let workspace = value["workspace"] as? String,
              let device = value["device"] as? String, let bearer = value["token"] as? String,
              let address = value["relay_url"] as? String,
              let relay = try? SyncRelayOrigin(address, allowLoopback: allowLoopback),
              let credential = try? SyncFirstDeviceCredential(workspace: workspace, device: device, bearer: bearer)
        else { throw ControlPlaneError.invalidResponse }
        return ControlPlaneFirstDevice(credential: credential, relay: relay)
    }

    private func send(_ path: String, method: String, token: String? = nil, body: Data? = nil, expect: Int) async throws -> Any? {
        var components = URLComponents(url: origin.url, resolvingAgainstBaseURL: false)!
        components.path = path
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("VibeBar", forHTTPHeaderField: "User-Agent")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let response: Response
        do { response = try await transport(request) }
        catch is CancellationError { throw CancellationError() }
        catch let error as ControlPlaneError { throw error }
        catch {
            try Task.checkCancellation()
            throw ControlPlaneError.network
        }
        try Task.checkCancellation()
        guard response.body.count <= Self.maximumBody else { throw ControlPlaneError.invalidResponse }
        let object = response.body.isEmpty ? nil : try? JSONSerialization.jsonObject(with: response.body)
        guard response.status == expect else {
            throw Self.error(response.status, object as? [String: Any], retryAfter: response.retryAfter)
        }
        return object
    }

    static func error(_ status: Int, _ body: [String: Any]?, retryAfter: String?) -> ControlPlaneError {
        let code = body?["error"] as? String
        switch (status, code) {
        case (400, "invalid_grant"): return .invalidGrant
        case (400, "unknown_region"): return .unknownRegion
        case (400, _): return .invalidRequest
        case (401, _): return .unauthorized
        case (403, "workspace_limit"): return .workspaceLimit
        case (403, "access_closed"): return .accessClosed
        case (403, "workspace_suspended"): return .workspaceSuspended
        case (403, _): return .forbidden
        case (404, _): return .notFound
        case (409, "workspace_exists"):
            let list = (body?["workspaces"] as? [[String: Any]] ?? []).prefix(32).compactMap { entry -> ControlPlaneWorkspaceSummary? in
                guard let id = entry["id"] as? String else { return nil }
                return ControlPlaneWorkspaceSummary(id: id, name: String(((entry["name"] as? String) ?? "").prefix(96)),
                                                    role: (entry["role"] as? String) ?? "", region: entry["region"] as? String)
            }
            return .workspaceExists(Array(list))
        case (409, "region_mismatch"): return .regionMismatch(String(((body?["region"] as? String) ?? "").prefix(64)))
        case (409, "token_conflict"): return .tokenConflict
        case (429, _): return .rateLimited
        case (503, "pending_reconciliation"): return .pendingReconciliation
        case (500...599, _): return .unavailable(retryAfter: retryDelay(retryAfter))
        default: return .httpStatus(status)
        }
    }

    /// A sanity ceiling, not a policy: a `Retry-After` over a day is read as
    /// a day, so a broken header cannot park the sheet for months. Every
    /// shorter wait is kept whole — the person's Retry waits out all of it
    /// (`OfficialRelayBootstrapAttempt.notBefore`) — and only a wait of at
    /// most `OfficialRelayBootstrapAttempt.maximumAutomaticWait` is retried
    /// automatically.
    static let maximumRetryAfter: Int64 = 86_400

    /// `Retry-After` as delay seconds or an HTTP date, capped at
    /// `maximumRetryAfter`.
    static func retryDelay(_ header: String?, now: Date = Date()) -> Duration? {
        guard let text = header?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        if let seconds = Int64(text) {
            return seconds >= 0 ? .seconds(min(seconds, maximumRetryAfter)) : nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: text) else { return nil }
        let seconds = max(0, date.timeIntervalSince(now).rounded(.up))
        return .seconds(Int64(min(seconds, Double(maximumRetryAfter))))
    }

    private static func json(_ fields: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
    }

    private static func fractionalDate(_ text: String) -> Date? {
        try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    private static func receive(_ request: URLRequest, session: URLSession) async throws -> Response {
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw ControlPlaneError.invalidResponse }
        var data = Data()
        for try await byte in stream {
            guard data.count < maximumBody else {
                stream.task.cancel()
                throw ControlPlaneError.invalidResponse
            }
            data.append(byte)
        }
        return Response(status: http.statusCode, body: data, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
    }
}

/// The platform token, in the credential vault, under the control plane it
/// was issued by.
public protocol ControlPlaneCredentialStoring: Sendable {
    func read(_ origin: ControlPlaneOrigin) throws -> ControlPlaneSession?
    func write(_ session: ControlPlaneSession, for origin: ControlPlaneOrigin) throws
    func delete(_ origin: ControlPlaneOrigin) throws
}

/// Its own entry in the existing credential vault (same Keychain item and
/// access level as every other Vibe Bar secret), account = the origin.
public struct ControlPlaneCredentialStore: ControlPlaneCredentialStoring {
    public static let service = "com.astroqore.VibeBar.control-plane"

    public init() {}

    public func read(_ origin: ControlPlaneOrigin) throws -> ControlPlaneSession? {
        guard !DemoMode.isEnabled else { return nil }
        do {
            let data = try VibeBarCredentialVault.readData(service: Self.service, account: origin.text)
            return try JSONDecoder().decode(ControlPlaneSession.self, from: data)
        } catch KeychainStore.KeychainError.itemNotFound {
            return nil
        }
    }

    public func write(_ session: ControlPlaneSession, for origin: ControlPlaneOrigin) throws {
        guard !DemoMode.isEnabled else { return }
        try VibeBarCredentialVault.writeData(service: Self.service, account: origin.text, data: JSONEncoder().encode(session))
    }

    public func delete(_ origin: ControlPlaneOrigin) throws {
        do { try VibeBarCredentialVault.delete(service: Self.service, account: origin.text) }
        catch KeychainStore.KeychainError.itemNotFound {}
    }
}

/// Shows the control plane's sign-in page and returns the address it ended
/// on. The App implements it with `ASWebAuthenticationSession`; tests with a
/// loopback request.
public protocol ControlPlaneWebAuthenticating: Sendable {
    func authenticate(_ url: URL, callbackScheme: String) async throws -> URL
}

/// One lock per control plane, shared by every `ControlPlaneAccount` in the
/// process, so each change to that control plane's vault entry — the
/// sign-in's write, a pending creation's conditional write or clear, a
/// sign-out's delete — runs whole before the next begins. A conditional
/// write re-reads under it, so one that started before a delete can never
/// put the entry back after it. Held only across synchronous vault calls,
/// never across a network request.
final class ControlPlaneSessionLocks: @unchecked Sendable {
    static let shared = ControlPlaneSessionLocks()

    private let lock = NSLock()
    private var locks: [String: NSLock] = [:]

    func withLock<T>(_ origin: ControlPlaneOrigin, _ body: () throws -> T) rethrows -> T {
        let entry = lock.withLock {
            if let existing = locks[origin.text] { return existing }
            let created = NSLock()
            locks[origin.text] = created
            return created
        }
        return try entry.withLock(body)
    }
}

/// Sign-in and sign-out against one control plane. Stateless: the vault
/// entry is the state, and every change to it goes through
/// `ControlPlaneSessionLocks` for its origin.
public struct ControlPlaneAccount: Sendable {
    public let client: ControlPlaneClient
    private let store: any ControlPlaneCredentialStoring

    public init(client: ControlPlaneClient, store: any ControlPlaneCredentialStoring) {
        self.client = client
        self.store = store
    }

    public func session() throws -> ControlPlaneSession? { try store.read(client.origin) }

    /// Fresh PKCE pair, web sheet, callback check, code exchange, vault.
    /// The GitHub token never reaches this process: the control plane
    /// keeps it and hands out its own.
    @discardableResult
    public func signIn(using authenticator: any ControlPlaneWebAuthenticating) async throws -> ControlPlaneSession {
        let pkce = ControlPlanePKCE()
        let returned = try await authenticator.authenticate(client.signInURL(challenge: pkce.challenge),
                                                            callbackScheme: ControlPlaneCallback.scheme)
        try Task.checkCancellation()
        switch try ControlPlaneCallback(returned) {
        case let .failure(reason):
            throw ControlPlaneError.signInFailed(reason)
        case let .code(code):
            var session = try await client.exchange(code: code, verifier: pkce.verifier)
            try serialized {
                // The same account signing in again keeps the creation it
                // left unfinished here; anyone else starts without one.
                if let pending = (try? store.read(client.origin))?.pendingCreation,
                   pending.belongs(to: .init(origin: client.origin, session: session)) {
                    session.pendingCreation = pending
                }
                try store.write(session, for: client.origin)
            }
            return session
        }
    }

    /// Keeps `pending` (nil removes it) in this control plane's vault entry,
    /// but only while the sign-in whose `token` it was made under is still
    /// the one stored: after a sign-out there is nothing to attach it to,
    /// and nothing is written. Returns whether it is now stored. The read
    /// and the write run under this origin's lock, so a sign-out cannot fall
    /// between them. A Keychain call: callers on the main actor run it
    /// detached.
    @discardableResult
    public func recordPendingCreation(_ pending: OfficialRelayPendingCreation?, token: String) throws -> Bool {
        try serialized {
            guard var session = try store.read(client.origin), session.token == token else { return false }
            guard session.pendingCreation != pending else { return true }
            session.pendingCreation = pending
            try store.write(session, for: client.origin)
            return true
        }
    }

    /// Removes the kept creation record when it produced `group`, whose
    /// roster this Mac published: the id has done its work, and a later
    /// creation must not resume it. A record for another group, or for none
    /// yet, is left alone. Under this origin's lock; a Keychain call, so
    /// callers on the main actor run it detached.
    public func forgetCreation(of group: String) throws {
        try serialized {
            guard var session = try store.read(client.origin),
                  session.pendingCreation?.created(group: group) == true else { return }
            session.pendingCreation = nil
            try store.write(session, for: client.origin)
        }
    }

    /// `recordPendingCreation` for the write that must succeed before a
    /// request id is first sent: throws `.keychain` when the vault refused
    /// it and `.unauthorized` when the stored sign-in is no longer the one
    /// whose `token` it was made under (or there is none), instead of
    /// returning. A Keychain call.
    public func keepPendingCreation(_ pending: OfficialRelayPendingCreation, token: String) throws {
        let written: Bool
        do { written = try recordPendingCreation(pending, token: token) }
        catch { throw ControlPlaneError.keychain }
        guard written else { throw ControlPlaneError.unauthorized }
    }

    /// Revokes the token on the server when it can and `revoke` allows, and
    /// deletes it here whatever the server said. Throws `.keychain` when the
    /// vault kept it: then this Mac is still signed in and must say so.
    /// Callers on the main actor run it detached: the vault read and delete
    /// are Keychain calls.
    public func signOut(revoke: Bool = true) async throws {
        if revoke, let session = try? store.read(client.origin) {
            try? await client.logout(token: session.token)
        }
        do { try serialized { try store.delete(client.origin) } }
        catch { throw ControlPlaneError.keychain }
    }

    /// Deletes the vault entry first and returns the token it held, for
    /// `revoke(_:)` to send afterwards: the revocation then never touches the
    /// vault again, so a sign-in made here while it is still on its way keeps
    /// its own token. Throws `.keychain` when the vault kept the entry. A
    /// Keychain call: callers on the main actor run it detached.
    public func forgetLocally() throws -> String? {
        try serialized {
            let token = (try? store.read(client.origin))?.token
            do { try store.delete(client.origin) }
            catch { throw ControlPlaneError.keychain }
            return token
        }
    }

    /// Revokes a token already forgotten here (best effort).
    public func revoke(_ token: String) async {
        try? await client.logout(token: token)
    }

    /// The server no longer accepts the token (401).
    public func forget() { serialized { try? store.delete(client.origin) } }

    private func serialized<T>(_ body: () throws -> T) rethrows -> T {
        try ControlPlaneSessionLocks.shared.withLock(client.origin, body)
    }
}

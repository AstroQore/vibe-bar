import Foundation

public enum SyncRelayError: Error, Equatable, Sendable {
    case headConflict(current: SyncJSON?)
    case rosterConflict, staleGeneration, staleLast
    case pairingLimit, pairingUnavailable, joinMissing, slotTaken, pairingExpired
    case deviceExists, tokenConflict, rotationPending, challengeUnavailable, bootstrapExists
    case unauthorized, forbidden, notFound, invalidRequest, methodNotAllowed
    /// The operator paused the workspace. Data, keys and credentials stay
    /// valid; every request is refused until it is resumed.
    case workspaceSuspended
    case recordTooLarge, rosterTooLarge, requestTooLarge, storagePressure
    case rateLimited, rateLimitedFor(Duration), unavailable, invalidResponse, httpStatus(Int)

    case unavailableFor(Duration)

    package var isLinkFailure: Bool {
        switch self {
        case .unavailable, .unavailableFor, .invalidResponse, .forbidden, .notFound,
             .storagePressure, .httpStatus(300...399), .httpStatus(408), .httpStatus(500...599):
            return true
        default: return false
        }
    }

    package var minimumWait: Duration? {
        switch self {
        case .workspaceSuspended: return Self.suspensionRetry
        case let .unavailableFor(delay): return delay
        default: return rateLimitDelay
        }
    }

    public var rateLimitDelay: Duration? {
        switch self {
        case .rateLimited: return .zero
        case let .rateLimitedFor(delay): return delay
        default: return nil
        }
    }

    /// The shortest wait before asking a suspended workspace again. The
    /// regular backoff grows from there to its five-minute ceiling.
    public static let suspensionRetry: Duration = .seconds(15)
}

public struct SyncFeedPage: Sendable {
    public enum Kind: String, Sendable { case roster, keyPacket = "key_packet", head, record }

    public struct Change: Sendable {
        public let kind: Kind
        public let object: SyncJSON

        public init(kind: Kind, object: SyncJSON) {
            self.kind = kind
            self.object = object
        }
    }

    public let changes: [Change]
    public let next: String
    public let drained: Bool

    public init(_ value: SyncJSON) throws {
        try value.shape(["changes", "next_after", "drained"])
        next = try value["next_after"]!.nonempty()
        guard next.utf8.count <= 128 else { throw SyncRelayError.invalidResponse }
        guard let drained = value["drained"]!.boolean else { throw SyncRelayError.invalidResponse }
        self.drained = drained
        var previous = (Int64(0), Int64(0))
        changes = try value["changes"]!.list("invalid_changes").map { change in
            try change.shape(["type", "sequence", "ordinal", "object"])
            let position = (try change["sequence"]!.integer(1), try change["ordinal"]!.integer())
            guard position > previous, let kind = Kind(rawValue: change["type"]?.text ?? "") else {
                throw SyncRelayError.invalidResponse
            }
            previous = position
            return Change(kind: kind, object: change["object"]!)
        }
    }
}

public struct SyncFirstDeviceCredential: Sendable {
    public let workspace: String
    public let device: String
    public let token: Data

    public init(canonicalJSON: Data) throws {
        let value = try SyncJSON.parse(canonicalJSON)
        try value.shape(["workspace", "device", "token"])
        workspace = try value["workspace"]!.uuid()
        device = try value["device"]!.uuid()
        token = try SyncCrypto.binary(value["token"], 32)
    }

    public init(workspace: String, device: String, token: Data) {
        self.workspace = workspace
        self.device = device
        self.token = token
    }

    /// The management CLI's credential file is ordinary JSON.
    public init(workspace: String, device: String, bearer: String) throws {
        self.workspace = try SyncJSON.string(workspace).uuid()
        self.device = try SyncJSON.string(device).uuid()
        token = try SyncCrypto.binary(.string(bearer), 32)
    }
}

public struct SyncRelayClient: Sendable {
    public static let maximum = 4 << 20
    public let origin: SyncRelayOrigin
    public struct Response: Sendable {
        public let status: Int
        public let body: Data
        public var retryAfter: String?

        public init(status: Int, body: Data, retryAfter: String? = nil) {
            self.status = status
            self.body = body
            self.retryAfter = retryAfter
        }
    }

    public typealias Transport = @Sendable (URLRequest) async throws -> Response
    private let transport: Transport
    private let attempts: Int
    private let mayTransport: @Sendable () -> Bool

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
        public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    public init(origin: SyncRelayOrigin, attempts: Int = 5, transport: Transport? = nil) {
        self.init(origin: origin, attempts: attempts, transport: transport, mayTransport: { true })
    }

    init(origin: SyncRelayOrigin, attempts: Int, transport: Transport?, mayTransport: @escaping @Sendable () -> Bool) {
        self.mayTransport = mayTransport
        self.origin = origin
        self.attempts = max(1, attempts)
        if let transport {
            self.transport = transport
            return
        }
        self.transport = Self.liveTransport()
    }

    package static func liveTransport(resourceTimeout: TimeInterval = 60) -> Transport {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 35
        config.timeoutIntervalForResource = resourceTimeout
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        return { try await Self.receive($0, session: session) }
    }

    public func changes(_ workspace: String, token: Data, after: String, wait: Int = 25, limit: Int = 200) async throws -> SyncFeedPage {
        let query = [URLQueryItem(name: "after", value: after), .init(name: "limit", value: String(limit)),
                     .init(name: "wait", value: String(wait))]
        return try await SyncFeedPage(workspaceRequest(workspace, "changes", method: "GET", token: token, query: query, retry: false))
    }

    public func commits(_ workspace: String, token: Data, bytes: Data) async throws -> SyncJSON {
        try await commits(workspace, token: token, bytes: bytes, retry: true)
    }

    package func commits(_ workspace: String, token: Data, bytes: Data, retry: Bool,
                         beforeTransport: (() async throws -> Void)? = nil) async throws -> SyncJSON {
        try await workspaceRequest(workspace, "commits", token: token, body: bytes, retry: retry, beforeTransport: beforeTransport)
    }

    public func roster(_ workspace: String, token: Data, bytes: Data) async throws -> SyncJSON {
        try await workspaceRequest(workspace, "roster", token: token, body: bytes)
    }

    public func pairings(_ workspace: String, token: Data, id: Data) async throws -> SyncJSON {
        let body = try SyncJSON.object(["pairing": .string(SyncCrypto.b64(id))]).encoded()
        return try await workspaceRequest(workspace, "pairings", token: token, body: body)
    }

    public func approvals(_ workspace: String, token: Data, bytes: Data) async throws -> SyncJSON {
        try await workspaceRequest(workspace, "approvals", token: token, body: bytes)
    }

    public func rotate(_ workspace: String, token: Data, replacement: Data) async throws -> SyncJSON {
        let body = try SyncJSON.object(["token": .string(SyncCrypto.tokenHash(replacement))]).encoded()
        return try await workspaceRequest(workspace, "token", token: token, body: body)
    }

    public func join(_ id: Data, sealed: SyncJSON) async throws {
        let receipt = try await send("/v2/pairings/\(SyncCrypto.b64(id))/join", method: "PUT", body: sealed.encoded(), status: 201)
        try receipt.shape(["accepted"])
        try syncRequire(receipt["accepted"] == .bool(true), "invalid_response")
    }

    public func slot(_ id: Data, _ slot: SyncPairing.Slot) async throws -> SyncJSON {
        try await send("/v2/pairings/\(SyncCrypto.b64(id))/\(slot.rawValue)", method: "GET")
    }

    public func challenge(_ workspace: String) async throws -> Data {
        let result = try await send("/v2/recovery/challenge", body: SyncJSON.object(["workspace": .string(workspace)]).encoded(),
                                    status: 201)
        try result.shape(["challenge", "expires"])
        _ = try result["expires"]!.integer(1)
        return try SyncCrypto.binary(result["challenge"], 32)
    }

    public func recover(_ proof: SyncJSON) async throws -> SyncJSON {
        try await send("/v2/recovery", body: proof.encoded(), status: 201)
    }

    public func provisionFirstDevice(workspace: String, draft: SyncBootstrapDraft, adminBearer: String,
                              device: String? = nil, sourceMaxBytes: Int64? = nil) async throws -> SyncFirstDeviceCredential {
        try syncRequire(origin.url.host == "127.0.0.1", "admin_requires_loopback")
        _ = try SyncJSON.string(workspace).uuid()
        if let device { _ = try SyncJSON.string(device).uuid() }
        let body = SyncJSON.object(["workspace": .string(workspace), "signing": .string(draft.signingPublicKey),
                                    "agreement": .string(draft.agreementPublicKey)])
            .setting("device", device.map(SyncJSON.string))
            .setting("source_max_bytes", sourceMaxBytes.map(SyncJSON.int))
        let result = try await send("/admin/v1/v2/devices", adminBearer: adminBearer, body: body.encoded(), status: 201)
        try result.shape(["workspace", "device", "token"])
        try syncRequire(result["workspace"] == .string(workspace), "invalid_receipt")
        if let device { try syncRequire(result["device"] == .string(device), "invalid_receipt") }
        return try SyncFirstDeviceCredential(canonicalJSON: result.encoded())
    }

    private func workspaceRequest(_ workspace: String, _ route: String, method: String = "POST", token: Data,
                                  query: [URLQueryItem] = [], body: Data? = nil, retry: Bool = true,
                                  beforeTransport: (() async throws -> Void)? = nil) async throws -> SyncJSON {
        let validated = try SyncJSON.string(workspace).uuid()
        return try await send("/v2/workspaces/\(validated)/\(route)", method: method, token: token, query: query, body: body, retry: retry, beforeTransport: beforeTransport)
    }

    private func send(_ path: String, method: String = "POST", token: Data? = nil, adminBearer: String? = nil,
                      query: [URLQueryItem] = [], body: Data? = nil, status: Int = 200, retry: Bool = true,
                      beforeTransport: (() async throws -> Void)? = nil) async throws -> SyncJSON {
        var components = URLComponents(url: origin.url, resolvingAgainstBaseURL: false)!
        components.path = path
        if !query.isEmpty {
            let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            components.percentEncodedQueryItems = query.map {
                .init(name: $0.name, value: $0.value?.addingPercentEncoding(withAllowedCharacters: unreserved))
            }
        }
        guard let url = components.url else { throw SyncRelayError.invalidRequest }
        // Allow the normal 25 s long poll. Catch-up asks for no wait
        // and holds the engine permit, so bound its idle time more tightly.
        let immediate = query.contains(URLQueryItem(name: "wait", value: "0"))
        var request = URLRequest(url: url, timeoutInterval: immediate ? 15 : 35)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token {
            try syncRequire(token.count == 32, "token_length")
            request.setValue("Bearer " + SyncCrypto.b64(token), forHTTPHeaderField: "Authorization")
        } else if let adminBearer {
            request.setValue("Bearer " + adminBearer, forHTTPHeaderField: "Authorization")
        }
        if let body {
            try syncRequire(body.count <= Self.maximum, "request_size")
            request.httpBody = body
            request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let requestAttempts = retry ? attempts : 1
        for attempt in 0..<requestAttempts {
            try Task.checkCancellation()
            guard mayTransport() else { throw CancellationError() }
            // The hook journals the attempt and makes its final cancellation
            // check. After it returns, enter transport without a second gate.
            try await beforeTransport?()
            var retryAfter: Duration?
            var receivedResponse = false
            do {
                let response = try await transport(request)
                receivedResponse = true
                // A completed policy response survives concurrent poll cancellation.
                if response.status == 429 || response.status == 503 {
                    retryAfter = Self.retryDelay(response.retryAfter)
                    if response.status == 429 {
                        throw retryAfter.map(SyncRelayError.rateLimitedFor) ?? .rateLimited
                    }
                    if method == "GET", let retryAfter {
                        throw SyncRelayError.unavailableFor(retryAfter)
                    }
                    throw SyncRelayError.unavailable
                }
                if response.status != status { throw Self.error(response.status, response.body) }
                try Task.checkCancellation()
                guard response.body.count <= Self.maximum else { throw SyncRelayError.invalidResponse }
                do { return try SyncJSON.parse(response.body) }
                catch { throw SyncRelayError.invalidResponse }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if let relay = error as? SyncRelayError, relay == .unauthorized || relay.minimumWait != nil {
                    throw relay
                }
                try Task.checkCancellation()
                let retryable = (error as? URLError).map {
                    switch $0.code {
                    case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed,
                         .notConnectedToInternet, .resourceUnavailable: return true
                    default: return false
                    }
                } ?? false
                let relay = error as? SyncRelayError
                guard (retryable || relay == .unavailable), attempt + 1 < requestAttempts else {
                    let failure = relay ?? .unavailable
                    if SyncJoinRequest.distinguishInterruption, !receivedResponse, failure == .unavailable {
                        throw SyncJoinRequest.Interrupted(underlying: failure)
                    }
                    throw failure
                }
                let backoff = min(8.0, 0.25 * pow(2, Double(attempt))) * Double.random(in: 0.8...1.2)
                try await Task.sleep(for: max(.seconds(backoff), min(.seconds(60), retryAfter ?? .zero)))
            }
        }
        throw SyncRelayError.unavailable
    }

    // Allow loopback tests to interrupt the poll between headers and body.
    @TaskLocal package static var afterResponseHeaders: (@Sendable (Int) -> Void)?

    private static func receive(_ request: URLRequest, session: URLSession) async throws -> Response {
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw SyncRelayError.invalidResponse }
        afterResponseHeaders?(http.statusCode)
        if http.statusCode == 401 || http.statusCode == 429 || http.statusCode == 503 {
            stream.task.cancel()
            return Response(status: http.statusCode, body: Data(), retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }

        // Once the headers arrive, finish classifying a possible workspace
        // suspension even if a poke cancels the enclosing poll.
        if http.statusCode == 403 {
            return try await Task { try await readBody(stream, http: http) }.value
        }
        return try await readBody(stream, http: http)
    }

    private static func readBody(_ stream: URLSession.AsyncBytes, http: HTTPURLResponse) async throws -> Response {
        var data = Data(capacity: min(max(0, Int(http.expectedContentLength)), Self.maximum))
        var chunk: [UInt8] = []
        chunk.reserveCapacity(16_384)
        for try await byte in stream {
            guard data.count + chunk.count < Self.maximum else {
                stream.task.cancel()
                throw SyncRelayError.invalidResponse
            }
            chunk.append(byte)
            if chunk.count == 16_384 {
                data.append(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        data.append(contentsOf: chunk)
        return Response(status: http.statusCode, body: data)
    }

    private static func retryDelay(_ header: String?) -> Duration? {
        guard let header else { return nil }
        if let seconds = Int64(header), seconds >= 0 { return .seconds(seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.date(from: header).map { .seconds(max(0, $0.timeIntervalSinceNow)) }
    }

    private static func error(_ status: Int, _ data: Data) -> SyncRelayError {
        let body = try? SyncJSON.parse(data)
        switch (status, body?["error"]?.text) {
        case (409, "head_conflict"):
            guard let value = body?["head"] else { return .invalidResponse }
            if value == .null { return .headConflict(current: nil) }
            guard (try? SyncHead(value)) != nil else { return .invalidResponse }
            return .headConflict(current: value)
        case (409, "roster_conflict"): return .rosterConflict
        case (409, "stale_generation"): return .staleGeneration
        case (409, "stale_last"): return .staleLast
        case (409, "pairing_limit"): return .pairingLimit
        case (409, "pairing_unavailable"): return .pairingUnavailable
        case (409, "join_missing"): return .joinMissing
        case (409, "slot_taken"): return .slotTaken
        case (409, "device_exists"): return .deviceExists
        case (409, "token_conflict"): return .tokenConflict
        case (409, "rotation_pending"): return .rotationPending
        case (409, "challenge_unavailable"): return .challengeUnavailable
        case (409, "bootstrap_exists"): return .bootstrapExists
        case (410, "pairing_expired"): return .pairingExpired
        case (400, _): return .invalidRequest
        case (401, _): return .unauthorized
        case (403, "workspace_suspended"): return .workspaceSuspended
        case (403, _): return .forbidden
        case (404, _): return .notFound
        case (405, _): return .methodNotAllowed
        case (413, "record_too_large"): return .recordTooLarge
        case (413, "roster_too_large"): return .rosterTooLarge
        case (413, _): return .requestTooLarge
        case (507, "storage_pressure"): return .storagePressure
        case (507, _): return .httpStatus(507)
        case (500...599, _): return .unavailable
        default: return .httpStatus(status)
        }
    }
}

import Foundation

/// How long one region's relay took to answer `GET /health`.
public struct RelayRegionTiming: Sendable, Equatable, Identifiable {
    public let region: ControlPlaneRegion
    /// The fastest successful sample; nil when none answered in time.
    public let latency: Duration?

    public var id: String { region.id }

    public init(region: ControlPlaneRegion, latency: Duration?) {
        self.region = region
        self.latency = latency
    }

    public var milliseconds: Int? {
        latency.map { Int(($0 / .milliseconds(1)).rounded()) }
    }
}

/// Timing every region's relay in parallel, off the main actor, and picking
/// the fastest. A region that never answers sorts last; if none answers,
/// the control plane's default comes first.
public enum RelayRegionLatency {
    /// One timed request: its round trip, or nil on any failure.
    public typealias Probe = @Sendable (SyncRelayOrigin) async -> Duration?

    public static func measure(_ regions: [ControlPlaneRegion], samples: Int = 3, timeout: Duration = .seconds(3),
                               probe: @escaping Probe = healthProbe()) async -> [RelayRegionTiming] {
        let timings = await withTaskGroup(of: RelayRegionTiming.self) { group in
            for region in regions {
                group.addTask {
                    var best: Duration?
                    for _ in 0..<max(1, samples) {
                        if Task.isCancelled { break }
                        if let sample = await bounded(timeout, { await probe(region.relay) }) {
                            best = min(best ?? sample, sample)
                        }
                    }
                    return RelayRegionTiming(region: region, latency: best)
                }
            }
            var result: [RelayRegionTiming] = []
            for await timing in group { result.append(timing) }
            return result
        }
        return ordered(timings)
    }

    /// Fastest first; the unreachable after, the default among them first.
    public static func ordered(_ timings: [RelayRegionTiming]) -> [RelayRegionTiming] {
        timings.sorted { lhs, rhs in
            switch (lhs.latency, rhs.latency) {
            case let (l?, r?): return l == r ? lhs.region.id < rhs.region.id : l < r
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil):
                if lhs.region.isDefault != rhs.region.isDefault { return lhs.region.isDefault }
                return lhs.region.id < rhs.region.id
            }
        }
    }

    public static func preferred(_ timings: [RelayRegionTiming]) -> ControlPlaneRegion? {
        ordered(timings).first?.region
    }

    private static func bounded(_ timeout: Duration, _ body: @escaping @Sendable () async -> Duration?) async -> Duration? {
        await withTaskGroup(of: Duration?.self) { group in
            group.addTask { await body() }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// `GET <relay>/health`, no cookies, no cache, no redirects; 200 only.
    /// Timed to the response head: the body is never read or kept, and the
    /// task is cancelled as soon as the status is known, so up to
    /// `ControlPlaneClient.maximumRegions` timings in parallel buffer nothing.
    public static func healthProbe(timeout: TimeInterval = 3) -> Probe {
        { origin in
            var request = URLRequest(url: origin.url.appendingPathComponent("health"))
            request.setValue("VibeBar", forHTTPHeaderField: "User-Agent")
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = timeout
            let session = healthSession
            let clock = ContinuousClock()
            let start = clock.now
            guard let (bytes, response) = try? await session.bytes(for: request) else { return nil }
            let elapsed = start.duration(to: clock.now)
            bytes.task.cancel()
            return (response as? HTTPURLResponse)?.statusCode == 200 ? elapsed : nil
        }
    }

    /// One session for every timing, made once and kept: a session per
    /// measurement would never be invalidated.
    private static let healthSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 3
        return URLSession(configuration: config, delegate: RemoteNoRedirectDelegate(), delegateQueue: nil)
    }()
}

/// One logical "create the group" operation against `POST /api/v2/bootstrap`.
///
/// The request id is made when the flow starts and kept until it ends: a
/// lost answer, a `503` (with or without `Retry-After`) and a dropped
/// connection are all retried with the same id, so the server hands back the
/// same group instead of making a second one. No request goes out before the
/// last `Retry-After` has passed (`notBefore`), whether the retry is
/// automatic or the person's Retry; a wait longer than
/// `maximumAutomaticWait` is never taken automatically. Only two things make
/// a new id: the person confirming after `503 pending_reconciliation`, and
/// the person choosing "create another" after `409 workspace_exists`.
public struct OfficialRelayBootstrapAttempt: Sendable, Equatable {
    public static let maximumAutomaticRetries = 4
    public static let maximumAutomaticWait = Duration.seconds(60)

    public private(set) var requestID: UUID
    public private(set) var createNew = false
    public private(set) var automaticRetries = 0
    /// The earliest moment the server allows the next request, from the
    /// last `Retry-After`. It concerns the server, not the id, so a new
    /// attempt keeps it.
    public private(set) var notBefore: ContinuousClock.Instant?
    /// `notBefore` as a wall-clock time, recorded beside it: the vault
    /// keeps this one (`OfficialRelayPendingCreation.notBefore`), because a
    /// monotonic instant means nothing once the process is gone.
    public private(set) var notBeforeDate: Date?
    /// The node the server said this request id is bound to
    /// (`409 region_mismatch`); cleared with the id.
    public private(set) var boundRegion: String?

    public enum Step: Sendable, Equatable {
        case retry(after: Duration)
        /// The token is no longer accepted.
        case signIn
        /// `503 pending_reconciliation`: ask before starting over.
        case confirmNewAttempt
        case workspaceExists([ControlPlaneWorkspaceSummary])
        case failed(ControlPlaneError)
    }

    public init(requestID: UUID = UUID()) {
        self.requestID = requestID
    }

    /// The attempt a closed sheet left: the same id, `new` and bound node,
    /// with a fresh retry budget, and what is left of the server's wait.
    /// A deadline already past restores as no wait; one further away than
    /// `ControlPlaneClient.maximumRetryAfter` (a clock that moved) is cut to
    /// that ceiling, so it cannot lock the sheet for longer.
    public init(restoring pending: OfficialRelayPendingCreation,
                now: ContinuousClock.Instant = .now, wallNow: Date = Date()) {
        requestID = pending.requestID
        createNew = pending.createNew
        boundRegion = pending.boundRegion
        if let seconds = pending.notBefore {
            let deadline = Date(timeIntervalSince1970: TimeInterval(seconds))
            let ceiling = TimeInterval(ControlPlaneClient.maximumRetryAfter)
            let remaining = deadline.timeIntervalSince(wallNow)
            if remaining > ceiling {
                notBefore = now + .seconds(ceiling)
                notBeforeDate = wallNow.addingTimeInterval(ceiling)
            } else if remaining > 0 {
                notBefore = now + .seconds(remaining)
                notBeforeDate = deadline
            }
        }
    }

    public mutating func step(after error: ControlPlaneError, jitter: Double = 1,
                              now: ContinuousClock.Instant = .now, wallNow: Date = Date()) -> Step {
        if case let .unavailable(retryAfter?) = error {
            let candidate = now + retryAfter
            if notBefore.map({ candidate > $0 }) ?? true {
                notBefore = candidate
                notBeforeDate = wallNow.addingTimeInterval(retryAfter / .seconds(1))
            }
        }
        switch error {
        case .unavailable, .network:
            guard automaticRetries < Self.maximumAutomaticRetries else { return .failed(error) }
            if case let .unavailable(retryAfter?) = error, retryAfter > Self.maximumAutomaticWait { return .failed(error) }
            let backoff = Duration.seconds(min(8, 0.5 * pow(2, Double(automaticRetries))) * jitter)
            automaticRetries += 1
            if case let .unavailable(retryAfter?) = error { return .retry(after: max(backoff, retryAfter)) }
            return .retry(after: backoff)
        case .pendingReconciliation: return .confirmNewAttempt
        case let .workspaceExists(list): return .workspaceExists(list)
        case .unauthorized: return .signIn
        case let .regionMismatch(id):
            boundRegion = id.isEmpty ? nil : id
            return .failed(error)
        default: return .failed(error)
        }
    }

    /// How long a request sent now would still come too early.
    public func wait(at now: ContinuousClock.Instant = .now) -> Duration {
        guard let notBefore, notBefore > now else { return .zero }
        return now.duration(to: notBefore)
    }

    /// The person pressed Try Again: same id, a fresh retry budget. The
    /// server's wait still holds (`wait(at:)`).
    public mutating func resumeManually() { automaticRetries = 0 }

    /// A new logical operation. `createNew` asks for a separate group even
    /// though the account already has one.
    public mutating func startNewAttempt(createNew: Bool? = nil) {
        requestID = UUID()
        automaticRetries = 0
        boundRegion = nil
        if let createNew { self.createNew = createNew }
    }

    /// The region to send for `chosen`. Once the server named the node this
    /// id is bound to and that node is not among `listed`, the region is
    /// left out: the server then keeps the node it saved for the id
    /// (`API-V2.md`), where naming any listed one would only be refused again.
    public func region(for chosen: String?, listed: Set<String>) -> String? {
        isBoundElsewhere(listed: listed) ? nil : chosen
    }

    /// The server bound this id to a node `listed` does not offer.
    public func isBoundElsewhere(listed: Set<String>) -> Bool {
        boundRegion.map { !listed.contains($0) } ?? false
    }
}

/// What outlives a closed first-Mac sheet of an unfinished hosted-relay
/// creation: the request id, whether it asked for another group, the node
/// the server bound the id to, the server's last retry deadline, and whose
/// sign-in it is. None of it is a secret. It is kept inside that control
/// plane's vault entry, beside the token (`ControlPlaneSession.pendingCreation`),
/// written before the first request with the id goes out — when it cannot
/// be written, that request is not sent
/// (`OfficialRelayProvisioner.provision(keeping:in:…)`) — and removed when
/// the roster is published — by the sheet that created the group or, for a
/// creation the engine finished later (a relaunch, a closed sheet, a resumed
/// group), once this Mac is a member of the group the record names, and
/// again before leaving a group whose roster went out —
/// when the person starts a new attempt (replaced by the new one) and with
/// the token on sign-out. The server re-issues the first credential for the
/// same id, with whatever public keys it is sent, until the roster is
/// published (`API-V2.md`), so a reopened sheet's new keys are fine.
public struct OfficialRelayPendingCreation: Codable, Sendable, Equatable {
    public let requestID: UUID
    public let createNew: Bool
    public let boundRegion: String?
    /// The earliest moment the server allows the next request (its last
    /// `Retry-After`), as whole Unix seconds rounded up. Absent from a
    /// record written before it existed, which then restores with no wait.
    public let notBefore: Int64?
    /// `OfficialRelayCreation.Owner`: the control-plane origin and account.
    public let origin: String
    public let account: String
    /// The group the server issued the first credential for, once it has:
    /// what ties the record to a creation the engine finishes later. Absent
    /// before then and from a record written before it existed.
    public let workspace: String?

    public init(_ attempt: OfficialRelayBootstrapAttempt, owner: OfficialRelayCreation.Owner, workspace: String? = nil) {
        self.init(attempt, origin: owner.origin.text, account: owner.account, workspace: workspace)
    }

    private init(_ attempt: OfficialRelayBootstrapAttempt, origin: String, account: String, workspace: String?) {
        requestID = attempt.requestID
        createNew = attempt.createNew
        boundRegion = attempt.boundRegion
        notBefore = attempt.notBeforeDate.map { Int64($0.timeIntervalSince1970.rounded(.up)) }
        self.origin = origin
        self.account = account
        self.workspace = workspace
    }

    /// The same owner's record for `attempt` as it stands now: a deadline
    /// the server moved, a bound node.
    public func updated(from attempt: OfficialRelayBootstrapAttempt) -> Self {
        Self(attempt, origin: origin, account: account, workspace: workspace)
    }

    public func belongs(to owner: OfficialRelayCreation.Owner) -> Bool {
        origin == owner.origin.text && account == owner.account
    }

    /// Whether this record's id produced `group`, so this Mac's membership
    /// of it means the roster is published and the id has done its work.
    public func created(group: String) -> Bool { workspace == group }

    private enum CodingKeys: String, CodingKey {
        case requestID = "request_id", createNew = "new", boundRegion = "bound_region", notBefore = "not_before",
             origin, account, workspace
    }
}

/// The hosted-relay creation of one open first-Mac sheet: its attempt and
/// the relay credential it was issued, tied to the sign-in that asked for
/// them. Another account or another control plane never inherits either.
public struct OfficialRelayCreation: Sendable {
    /// Whose sign-in, at which control plane.
    public struct Owner: Sendable, Equatable {
        public let origin: ControlPlaneOrigin
        public let account: String

        public init(origin: ControlPlaneOrigin, session: ControlPlaneSession) {
            self.origin = origin
            account = session.userID.map { "id:" + $0 } ?? "handle:" + session.handle
        }
    }

    public var attempt = OfficialRelayBootstrapAttempt()
    /// Kept until the group exists, so a failure while publishing the roster
    /// retries with it instead of asking for another.
    public var issued: ControlPlaneFirstDevice?
    public private(set) var owner: Owner?

    public init() {}

    /// Ties the creation to `owner`. A different sign-in or control plane
    /// starts from nothing: no credential, and a new request id unless
    /// `stored` is the attempt this same owner left unfinished, which is
    /// resumed. Already bound to `owner`, the creation in memory is kept.
    public mutating func bind(to owner: Owner, restoring stored: OfficialRelayPendingCreation? = nil,
                              now: ContinuousClock.Instant = .now, wallNow: Date = Date()) {
        guard self.owner != owner else { return }
        self = Self()
        self.owner = owner
        if let stored, stored.belongs(to: owner) {
            attempt = OfficialRelayBootstrapAttempt(restoring: stored, now: now, wallNow: wallNow)
        }
    }

    /// What to keep in the vault for this creation; nil before it is bound.
    public var pending: OfficialRelayPendingCreation? {
        owner.map { OfficialRelayPendingCreation(attempt, owner: $0, workspace: issued?.credential.workspace) }
    }

    /// Sign-out, a closed sheet, a created group.
    public mutating func forget() { self = Self() }
}

public enum OfficialRelayProvisionOutcome: Sendable {
    case provisioned(ControlPlaneFirstDevice)
    case needsSignIn
    case confirmNewAttempt
    case workspaceExists([ControlPlaneWorkspaceSummary])
    case failed(ControlPlaneError)
}

/// Drives `OfficialRelayBootstrapAttempt` against the client, sleeping
/// between automatic retries. Serial by construction: the next request is
/// sent only after the previous one answered or failed, so the newest
/// credential is always the one returned.
public struct OfficialRelayProvisioner: Sendable {
    public let client: ControlPlaneClient
    private let sleep: @Sendable (Duration) async throws -> Void
    private let jitter: @Sendable () -> Double
    private let now: @Sendable () -> ContinuousClock.Instant
    private let wallNow: @Sendable () -> Date

    public init(client: ControlPlaneClient, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                jitter: @escaping @Sendable () -> Double = { Double.random(in: 0.8...1.2) },
                now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
                wallNow: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client
        self.sleep = sleep
        self.jitter = jitter
        self.now = now
        self.wallNow = wallNow
    }

    /// Keeps `pending` in `account`'s vault entry, then provisions — and
    /// fails closed: an id that could not be kept is never sent, because a
    /// lost answer followed by a closed sheet would then lose it. A vault
    /// that refuses throws `.keychain`, with the attempt untouched so Create
    /// tries the write again; a stored sign-in that is no longer `token`
    /// (or none, or no `pending` to keep) throws `.unauthorized`. The
    /// Keychain call runs detached, off the caller's actor.
    ///
    /// A `Retry-After` that moves the server's deadline during an automatic
    /// retry is kept the same way before the sleep, best effort: closing the
    /// sheet or quitting cancels that sleep, and the reopened sheet then
    /// still waits out the deadline instead of sending at once.
    public func provision(keeping pending: OfficialRelayPendingCreation?, in account: ControlPlaneAccount,
                          token: String, signing: String, agreement: String, region: String?,
                          attempt: inout OfficialRelayBootstrapAttempt) async throws -> OfficialRelayProvisionOutcome {
        guard let pending else { throw ControlPlaneError.unauthorized }
        try await Task.detached { try account.keepPendingCreation(pending, token: token) }.value
        try Task.checkCancellation()
        return try await provision(token: token, signing: signing, agreement: agreement, region: region,
                                   attempt: &attempt) { moved in
            let record = pending.updated(from: moved)
            _ = try? await Task.detached { try account.keepPendingCreation(record, token: token) }.value
        }
    }

    /// Sends nothing before the attempt's `notBefore`: a Retry the person
    /// pressed early first waits out the server's `Retry-After`
    /// (cancellable, like every sleep here). `deadlineMoved` runs with the
    /// attempt before an automatic retry's sleep whenever a `Retry-After`
    /// moved its deadline.
    public func provision(token: String, signing: String, agreement: String, region: String?,
                          attempt: inout OfficialRelayBootstrapAttempt,
                          deadlineMoved: (@Sendable (OfficialRelayBootstrapAttempt) async -> Void)? = nil)
        async throws -> OfficialRelayProvisionOutcome {
        let early = attempt.wait(at: now())
        if early > .zero { try await sleep(early) }
        while true {
            try Task.checkCancellation()
            let request = ControlPlaneBootstrapRequest(signing: signing, agreement: agreement, region: region,
                                                       requestID: attempt.requestID, createNew: attempt.createNew)
            do {
                return .provisioned(try await client.bootstrap(token: token, request: request))
            } catch let error as ControlPlaneError {
                let deadline = attempt.notBeforeDate
                switch attempt.step(after: error, jitter: jitter(), now: now(), wallNow: wallNow()) {
                case let .retry(delay):
                    if attempt.notBeforeDate != deadline, let deadlineMoved { await deadlineMoved(attempt) }
                    try await sleep(delay)
                case .signIn: return .needsSignIn
                case .confirmNewAttempt: return .confirmNewAttempt
                case let .workspaceExists(list): return .workspaceExists(list)
                case let .failed(error): return .failed(error)
                }
            }
        }
    }
}

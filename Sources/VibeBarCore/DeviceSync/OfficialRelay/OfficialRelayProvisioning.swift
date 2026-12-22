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
    public static func healthProbe(timeout: TimeInterval = 3) -> Probe {
        { origin in
            var request = URLRequest(url: origin.url.appendingPathComponent("health"))
            request.setValue("VibeBar", forHTTPHeaderField: "User-Agent")
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = timeout
            let session = healthSession
            let clock = ContinuousClock()
            let start = clock.now
            guard let (_, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return start.duration(to: clock.now)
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
        config.timeoutIntervalForResource = 10
        return URLSession(configuration: config, delegate: RemoteNoRedirectDelegate(), delegateQueue: nil)
    }()
}

/// One logical "create the group" operation against `POST /api/v2/bootstrap`.
///
/// The request id is made when the flow starts and kept until it ends: a
/// lost answer, a `503` (with or without `Retry-After`) and a dropped
/// connection are all retried with the same id, so the server hands back the
/// same group instead of making a second one. A retry never comes earlier
/// than `Retry-After` asked, and a wait longer than `maximumAutomaticWait`
/// is left to the person's Try Again, still with the same id. Only two
/// things make a new
/// id: the person confirming after `503 pending_reconciliation`, and the
/// person choosing "create another" after `409 workspace_exists`.
public struct OfficialRelayBootstrapAttempt: Sendable, Equatable {
    public static let maximumAutomaticRetries = 4
    public static let maximumAutomaticWait = Duration.seconds(60)

    public private(set) var requestID: UUID
    public private(set) var createNew = false
    public private(set) var automaticRetries = 0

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

    public mutating func step(after error: ControlPlaneError, jitter: Double = 1) -> Step {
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
        default: return .failed(error)
        }
    }

    /// The person pressed Try Again: same id, a fresh retry budget.
    public mutating func resumeManually() { automaticRetries = 0 }

    /// A new logical operation. `createNew` asks for a separate group even
    /// though the account already has one.
    public mutating func startNewAttempt(createNew: Bool? = nil) {
        requestID = UUID()
        automaticRetries = 0
        if let createNew { self.createNew = createNew }
    }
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

    public init(client: ControlPlaneClient, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                jitter: @escaping @Sendable () -> Double = { Double.random(in: 0.8...1.2) }) {
        self.client = client
        self.sleep = sleep
        self.jitter = jitter
    }

    public func provision(token: String, signing: String, agreement: String, region: String?,
                          attempt: inout OfficialRelayBootstrapAttempt) async throws -> OfficialRelayProvisionOutcome {
        while true {
            try Task.checkCancellation()
            let request = ControlPlaneBootstrapRequest(signing: signing, agreement: agreement, region: region,
                                                       requestID: attempt.requestID, createNew: attempt.createNew)
            do {
                return .provisioned(try await client.bootstrap(token: token, request: request))
            } catch let error as ControlPlaneError {
                switch attempt.step(after: error, jitter: jitter()) {
                case let .retry(delay): try await sleep(delay)
                case .signIn: return .needsSignIn
                case .confirmNewAttempt: return .confirmNewAttempt
                case let .workspaceExists(list): return .workspaceExists(list)
                case let .failed(error): return .failed(error)
                }
            }
        }
    }
}

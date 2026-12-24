import Foundation

public enum SyncDeviceSourceState: String, Sendable, Equatable {
    case ok, absent, locked, unsupported, error
}

public struct SyncDeviceInfo: Sendable, Equatable {
    public let id: String
    public let name: String?
    public let platform: String?
    public let version: String?
    public let at: Int64?
    public let timeZone: String?
    public let usageHead: Int64?
    public let sources: [String: SyncDeviceSourceState]
    public let isLocal: Bool
    public let state: SyncDeviceState
    /// What its roster entry allows; nil where a caller did not say.
    public let role: SyncDeviceRole?

    public init(id: String, name: String? = nil, platform: String? = nil, version: String? = nil, at: Int64? = nil,
                sources: [String: SyncDeviceSourceState] = [:], isLocal: Bool, state: SyncDeviceState,
                timeZone: String? = nil, usageHead: Int64? = nil, role: SyncDeviceRole? = nil) {
        self.id = id
        self.name = name
        self.platform = platform
        self.version = version
        self.at = at
        self.timeZone = timeZone
        self.usageHead = usageHead
        self.sources = sources
        self.isLocal = isLocal
        self.state = state
        self.role = role
    }

    package func state(_ state: SyncDeviceState) -> Self {
        Self(id: id, name: name, platform: platform, version: version, at: at, sources: sources,
             isLocal: isLocal, state: state, timeZone: timeZone, usageHead: usageHead, role: role)
    }
}

public enum SyncLeaveResult: Sendable, Equatable {
    case completed
    /// The membership is gone. Its isolated vault entry will be removed
    /// when the vault is accessible on a later start or enrollment.
    case keyRemovalDeferred
}

/// The lifecycle and presentation surface. A UI can supply a fake without
/// knowing wire objects, SQLite, the credential vault or a Relay.
public protocol DeviceSyncControlling: Sendable {
    func start(automaticPull: Bool) async throws -> SyncDeviceState
    func stop() async
    func leave() async throws -> SyncLeaveResult
    func poke() async
    func pull() async throws
    func states() async -> AsyncStream<SyncDeviceSnapshot>
    func devices() async -> [SyncDeviceInfo]
}

public extension DeviceSyncControlling {
    package func start() async throws -> SyncDeviceState { try await start(automaticPull: true) }
}

public enum SyncSystemEvent: Sendable {
    case network(Bool)
    case willSleep
    case didWake
}

public struct SyncPollTiming: Sendable {
    public let now: @Sendable () -> Duration
    public let wallSeconds: @Sendable () -> Int64
    public let sleep: @Sendable (Duration) async throws -> Void
    public let jitter: @Sendable () -> Double
    public let slow: @Sendable () -> Bool

    public init(now: @escaping @Sendable () -> Duration, wallSeconds: @escaping @Sendable () -> Int64,
                sleep: @escaping @Sendable (Duration) async throws -> Void,
                jitter: @escaping @Sendable () -> Double, slow: @escaping @Sendable () -> Bool) {
        self.now = now
        self.wallSeconds = wallSeconds
        self.sleep = sleep
        self.jitter = jitter
        self.slow = slow
    }

    public static func live() -> Self {
        let clock = SuspendingClock()
        let beginning = clock.now
        return Self(now: { beginning.duration(to: clock.now) },
                    wallSeconds: { Int64(Date().timeIntervalSince1970) },
                    sleep: { try await Task.sleep(for: $0) },
                    jitter: { Double.random(in: 0.8...1.2) },
                    slow: {
                        ProcessInfo.processInfo.isLowPowerModeEnabled ||
                        [.serious, .critical].contains(ProcessInfo.processInfo.thermalState)
                    })
    }
}

package struct SyncRetrySchedule {
    package init() {}

    package private(set) var failures = 0
    package var softUntil: Duration?
    private var restricted: (until: Duration, error: SyncRelayError)?

    package func wait(at now: Duration) -> Duration {
        let remaining = max(softUntil ?? now, restricted?.until ?? now) - now
        return max(.zero, remaining)
    }

    package func restriction(at now: Duration) -> SyncRelayError? {
        guard let restricted, restricted.until > now else { return nil }
        return restricted.error
    }

    package mutating func deferFailure(at now: Duration, jitter: Double, error: SyncRelayError? = nil) {
        if restriction(at: now) != nil { return }
        if error == .unauthorized {
            reject(until: now + .seconds(600))
            return
        }
        // Jitter the plateau too, so a prolonged outage does not line up
        // every client on the same retry interval. Preserve policy waits.
        let exponential = pow(2, Double(min(failures, 9)))
        let seconds = error == .unavailable
            ? min(60, min(50, exponential) * jitter)
            : min(300, exponential * jitter)
        failures = min(failures + 1, 10)
        let until = now + .seconds(seconds)
        softUntil = until
        if let error, let minimum = error.rateLimitDelay ?? (error == .workspaceSuspended ? SyncRelayError.suspensionRetry : nil) {
            restricted = (max(until, now + minimum), error)
        }
    }

    package mutating func reject(until: Duration) {
        restricted = (until, .unauthorized)
        softUntil = nil
    }

    package mutating func recovered(at now: Duration) {
        guard restriction(at: now) == nil else { return }
        self = Self()
    }
}

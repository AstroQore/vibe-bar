import Foundation
import Network
#if canImport(AppKit)
import AppKit
#endif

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

    public init(id: String, name: String? = nil, platform: String? = nil, version: String? = nil, at: Int64? = nil,
                sources: [String: SyncDeviceSourceState] = [:], isLocal: Bool, state: SyncDeviceState,
                timeZone: String? = nil, usageHead: Int64? = nil) {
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
    }

    func state(_ state: SyncDeviceState) -> Self {
        Self(id: id, name: name, platform: platform, version: version, at: at, sources: sources,
             isLocal: isLocal, state: state, timeZone: timeZone, usageHead: usageHead)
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
    func start() async throws -> SyncDeviceState { try await start(automaticPull: true) }
}

enum SyncSystemEvent: Sendable {
    case network(Bool)
    case willSleep
    case didWake

    static func live() -> AsyncStream<Self> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { continuation.yield(.network($0.status == .satisfied)) }
            monitor.start(queue: DispatchQueue(label: "VibeBar.deviceSync.network"))
            let power = Task { @MainActor in
                #if canImport(AppKit)
                let center = NSWorkspace.shared.notificationCenter
                let sleep = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
                    continuation.yield(.willSleep)
                }
                let wake = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                    continuation.yield(.didWake)
                }
                defer {
                    center.removeObserver(sleep)
                    center.removeObserver(wake)
                }
                #endif
                while !Task.isCancelled { try? await Task.sleep(for: .seconds(86_400)) }
            }
            continuation.onTermination = { _ in
                monitor.cancel()
                power.cancel()
            }
        }
    }
}

struct SyncPollTiming: Sendable {
    let now: @Sendable () -> Duration
    let wallSeconds: @Sendable () -> Int64
    let sleep: @Sendable (Duration) async throws -> Void
    let jitter: @Sendable () -> Double
    let slow: @Sendable () -> Bool

    static func live() -> Self {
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

struct SyncRetrySchedule {
    private(set) var failures = 0
    var softUntil: Duration?
    private var restricted: (until: Duration, error: SyncRelayError)?

    func wait(at now: Duration) -> Duration {
        let remaining = max(softUntil ?? now, restricted?.until ?? now) - now
        return max(.zero, remaining)
    }

    func restriction(at now: Duration) -> SyncRelayError? {
        guard let restricted, restricted.until > now else { return nil }
        return restricted.error
    }

    mutating func deferFailure(at now: Duration, jitter: Double, error: SyncRelayError? = nil) {
        if restriction(at: now) != nil { return }
        if error == .unauthorized {
            reject(until: now + .seconds(600))
            return
        }
        let seconds = min(300, pow(2, Double(min(failures, 9))) * jitter)
        failures = min(failures + 1, 10)
        let until = now + .seconds(seconds)
        softUntil = until
        if let error, let minimum = error.rateLimitDelay {
            restricted = (max(until, now + minimum), error)
        }
    }

    mutating func reject(until: Duration) {
        restricted = (until, .unauthorized)
        softUntil = nil
    }

    mutating func recovered(at now: Duration) {
        guard restriction(at: now) == nil else { return }
        self = Self()
    }
}

import Foundation
import Network
#if canImport(AppKit)
import AppKit
#endif

extension SyncSystemEvent {
    package static func live() -> AsyncStream<Self> {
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

/// Only thrown startup failures reach this timer. A returned offline state
/// already has a running engine, with its own timer and system observers.
@MainActor
package final class DeviceSyncStartupRetry {
    private var sleeper: Task<Void, Error>?

    package init() {}

    package func poke() { sleeper?.cancel() }

    package func start(timing: SyncPollTiming = .live(),
                       events: () -> AsyncStream<SyncSystemEvent> = { SyncSystemEvent.live() },
                       attempt: () async throws -> SyncDeviceState,
                       status: () async -> SyncDeviceState,
                       offline: () -> Void) async throws -> SyncDeviceState {
        var retry = SyncRetrySchedule()
        var observer: Task<Void, Never>?
        defer { observer?.cancel() }
        while true {
            try Task.checkCancellation()
            do { return try await attempt() }
            catch {
                guard let relay = error as? SyncRelayError,
                      relay == .unavailable || relay == .httpStatus(408) else { throw error }
                let state = await status()
                guard ![.revoked, .identityInUse, .conflict, .keysUnavailable, .rejected, .suspended].contains(state)
                else { throw error }
                try Task.checkCancellation()
                offline()
                if observer == nil {
                    let stream = events()
                    observer = Task { [weak self] in
                        var initial = true
                        for await event in stream {
                            switch event {
                            case .network(let available):
                                if !initial && available { self?.poke() }
                                initial = false
                            case .didWake: self?.poke()
                            case .willSleep: break
                            }
                        }
                    }
                }
                let now = timing.now()
                retry.deferFailure(at: now, jitter: timing.jitter(), error: .unavailable)
                let delay = retry.wait(at: now)
                let timer = Task { try await timing.sleep(delay) }
                sleeper = timer
                await withTaskCancellationHandler {
                    _ = await timer.result
                } onCancel: { timer.cancel() }
                sleeper = nil
            }
        }
    }
}

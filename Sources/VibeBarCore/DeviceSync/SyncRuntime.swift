import Foundation
import Network
#if canImport(AppKit)
import AppKit
#endif

extension SyncSystemEvent {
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

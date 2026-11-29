import CoreServices
import Foundation

/// FSEvents on the bound vault, debounced (§ 5). It only says "something
/// changed"; the engine's reconcile decides what, by size and mtime, so a
/// dropped or coalesced event costs nothing but latency. Changes inside
/// dot-folders (`.obsidian/` writes its workspace on every click) are
/// ignored before they can schedule anything.
///
/// Lifetime and threading: the FSEvents callback never sees the watcher.
/// It gets a `Relay`, retained by the stream itself (`retain` / `release`
/// in the context), so it lives as long as the stream can call it. All of
/// the relay's mutable state — the pending debounce and the stopped flag —
/// is touched only on its serial queue, and `stop()` runs there
/// synchronously: once it returns, no callback is running, none will run,
/// and no debounced `onChange` will fire.
public final class MemoryVaultWatcher: @unchecked Sendable {
    private let relay: Relay
    /// Read and written only on `relay.queue`.
    private var stream: FSEventStreamRef?

    public init(root: URL, debounce: TimeInterval = 1.5, onChange: @escaping @Sendable () -> Void) {
        // FSEvents reports resolved paths (`/private/var/…`), so compare
        // against the resolved root.
        relay = Relay(
            root: root.resolvingSymlinksInPath().standardizedFileURL.path,
            debounce: debounce,
            onChange: onChange
        )
    }

    deinit { stop() }

    public func start() {
        relay.onQueue { startOnQueue() }
    }

    public func stop() {
        relay.onQueue { stopOnQueue() }
    }

    func isRelevant(_ path: String) -> Bool { relay.isRelevant(path) }

    private func startOnQueue() {
        guard stream == nil else { return }
        relay.stopped = false
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(relay).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<Relay>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<Relay>.fromOpaque(info).release()
            },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            // The stream holds a reference for as long as it can call us.
            let relay = Unmanaged<Relay>.fromOpaque(info).takeUnretainedValue()
            let array = unsafeBitCast(paths, to: NSArray.self)
            for index in 0..<count {
                guard let path = array[index] as? String else { continue }
                if relay.isRelevant(path) {
                    relay.schedule()
                    break
                }
            }
        }
        guard let created = FSEventStreamCreate(
            nil, callback, &context, [relay.root] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        ) else { return }
        FSEventStreamSetDispatchQueue(created, relay.queue)
        FSEventStreamStart(created)
        stream = created
    }

    private func stopOnQueue() {
        relay.stopped = true
        relay.pending?.cancel()
        relay.pending = nil
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    /// What the stream calls into. Everything mutable is confined to `queue`.
    final class Relay: @unchecked Sendable {
        let root: String
        let debounce: TimeInterval
        let onChange: @Sendable () -> Void
        let queue = DispatchQueue(label: "com.astroqore.VibeBar.memory-watch", qos: .utility)
        private let queueKey = DispatchSpecificKey<Void>()
        /// Queue-confined.
        var pending: DispatchWorkItem?
        /// Queue-confined. Set by `stop()`; a debounced change already
        /// queued checks it before calling out.
        var stopped = false

        init(root: String, debounce: TimeInterval, onChange: @escaping @Sendable () -> Void) {
            self.root = root
            self.debounce = debounce
            self.onChange = onChange
            queue.setSpecific(key: queueKey, value: ())
        }

        /// Runs `work` on the queue and waits for it; inline when already
        /// there (a `deinit` reached from the queue must not deadlock).
        func onQueue(_ work: () -> Void) {
            if DispatchQueue.getSpecific(key: queueKey) != nil {
                work()
            } else {
                queue.sync(execute: work)
            }
        }

        func isRelevant(_ path: String) -> Bool {
            guard path.hasPrefix(root) else { return true }
            let relative = String(path.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if relative.isEmpty { return true }
            return !MemoryVaultPaths.hasDotComponent(relative)
        }

        /// Called on `queue` (the stream's dispatch queue).
        func schedule() {
            guard !stopped else { return }
            pending?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.stopped else { return }
                self.pending = nil
                self.onChange()
            }
            pending = work
            queue.asyncAfter(deadline: .now() + debounce, execute: work)
        }
    }
}

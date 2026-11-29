import CoreServices
import Foundation

/// FSEvents on the bound vault, debounced (§ 5). It only says "something
/// changed"; the engine's reconcile decides what, by size and mtime, so a
/// dropped or coalesced event costs nothing but latency. Changes inside
/// dot-folders (`.obsidian/` writes its workspace on every click) are
/// ignored before they can schedule anything.
public final class MemoryVaultWatcher: @unchecked Sendable {
    private let root: String
    private let debounce: TimeInterval
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "com.astroqore.VibeBar.memory-watch", qos: .utility)
    private var stream: FSEventStreamRef?
    private var pending: DispatchWorkItem?

    public init(root: URL, debounce: TimeInterval = 1.5, onChange: @escaping @Sendable () -> Void) {
        // FSEvents reports resolved paths (`/private/var/…`), so compare
        // against the resolved root.
        self.root = root.resolvingSymlinksInPath().standardizedFileURL.path
        self.debounce = debounce
        self.onChange = onChange
    }

    deinit { stop() }

    public func start() {
        guard stream == nil else { return }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<MemoryVaultWatcher>.fromOpaque(info).takeUnretainedValue()
            let array = unsafeBitCast(paths, to: NSArray.self)
            var relevant = false
            for index in 0..<count {
                guard let path = array[index] as? String else { continue }
                if watcher.isRelevant(path) { relevant = true; break }
            }
            if relevant { watcher.schedule() }
        }
        guard let created = FSEventStreamCreate(
            nil, callback, &context, [root] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        ) else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        FSEventStreamStart(created)
        stream = created
    }

    public func stop() {
        pending?.cancel()
        pending = nil
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    func isRelevant(_ path: String) -> Bool {
        guard path.hasPrefix(root) else { return true }
        let relative = String(path.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if relative.isEmpty { return true }
        return !MemoryVaultPaths.hasDotComponent(relative)
    }

    private func schedule() {
        pending?.cancel()
        let work = DispatchWorkItem { [onChange] in onChange() }
        pending = work
        queue.asyncAfter(deadline: .now() + debounce, execute: work)
    }
}

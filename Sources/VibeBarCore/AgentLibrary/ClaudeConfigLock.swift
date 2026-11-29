import Darwin
import Foundation

/// The lock Claude Code saves `~/.claude.json` under (its bundled
/// proper-lockfile): a directory at the file's real path plus `.lock`, held
/// while it stands. The holder touches it; one left untouched for longer
/// than `staleAfter` belongs to a holder that died and is taken over.
/// Claude Code rewrites the whole file from memory, so a Library write must
/// re-read, check and replace it only while holding this lock.
struct ClaudeConfigLock: Sendable {
    var timeout: TimeInterval = 5
    var poll: TimeInterval = 0.1
    var staleAfter: TimeInterval = 10
    var touchInterval: TimeInterval = 2
    /// Test hook, run with the lock directory while it is held.
    var whileHeld: (@Sendable (URL) throws -> Void)?

    /// `file` must already be resolved and checked by the caller. A folder
    /// that does not exist yet has no lock to wait for.
    func withLock<T>(file: URL, _ body: () throws -> T) throws -> T {
        var info = stat()
        guard lstat(file.deletingLastPathComponent().path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            return try body()
        }
        let lock = URL(fileURLWithPath: file.path + ".lock")
        let identity = try acquire(lock)
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + touchInterval, repeating: touchInterval)
        let path = lock.path
        timer.setEventHandler { _ = utimes(path, nil) }
        timer.resume()
        defer {
            timer.cancel()
            // Only the directory this call made; never a successor's.
            var current = stat()
            if lstat(path, &current) == 0, current.st_dev == identity.dev, current.st_ino == identity.ino { rmdir(path) }
        }
        try whileHeld?(lock)
        return try body()
    }

    private func acquire(_ lock: URL) throws -> (dev: dev_t, ino: ino_t) {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if mkdir(lock.path, 0o755) == 0 {
                var info = stat()
                guard lstat(lock.path, &info) == 0 else { throw AgentLibraryError.ioFailure }
                return (info.st_dev, info.st_ino)
            }
            guard errno == EEXIST else { throw AgentLibraryError.ioFailure }
            var info = stat()
            if lstat(lock.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
               Date().timeIntervalSince1970 - TimeInterval(info.st_mtimespec.tv_sec) > staleAfter,
               rmdir(lock.path) == 0 {
                continue
            }
            guard Date() < deadline else { throw AgentLibraryError.targetBusy }
            usleep(useconds_t(max(poll, 0.001) * 1_000_000))
        }
    }
}

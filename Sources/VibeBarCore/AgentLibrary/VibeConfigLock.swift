import CryptoKit
import Darwin
import Foundation

/// The lock Mistral Vibe 3.1.4 saves `config.toml` under
/// (`vibe/core/config/layers/_base.py`): an exclusive `flock` on
/// `$VIBE_HOME/locks/config/<first 32 hex of SHA-256(resolved path)>.lock`,
/// a file it opens with `a+b` (creating it) and never deletes. Vibe rewrites
/// the whole file from its parsed model, so a Library write must re-read,
/// check and replace `config.toml` only while holding the same lock.
struct VibeConfigLock: Sendable {
    var timeout: TimeInterval = 5
    var poll: TimeInterval = 0.05
    /// Test hook, run with the lock file while it is held.
    var whileHeld: (@Sendable (URL) throws -> Void)?

    /// `file` is the resolved, allowlisted `config.toml`. Without a
    /// `locks/config` folder Vibe has never saved under its lock and there is
    /// nothing to wait for; the folder is never created here.
    func withLock<T>(file: URL, files: AgentLibraryFiles, _ body: () throws -> T) throws -> T {
        let folder = files.home.appendingPathComponent(".vibe/locks/config")
        try files.ancestors(folder, create: false)
        var info = stat()
        guard lstat(folder.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return try body() }
        let lock = folder.appendingPathComponent(Self.lockName(for: file))
        let fd = open(lock.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(0o644))
        guard fd >= 0 else { throw AgentLibraryError.ioFailure }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw AgentLibraryError.unsafePath }
        let deadline = Date().addingTimeInterval(timeout)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw AgentLibraryError.ioFailure }
            guard Date() < deadline else { throw AgentLibraryError.targetBusy }
            usleep(useconds_t(max(poll, 0.001) * 1_000_000))
        }
        defer { flock(fd, LOCK_UN) }
        try whileHeld?(lock)
        return try body()
    }

    /// Vibe keys the lock on `os.path.normcase(str(path.resolve()))`; on macOS
    /// `normcase` is the identity and `resolve()` is `realpath` of the
    /// longest existing prefix.
    static func lockName(for file: URL) -> String {
        let resolved = AgentLibraryFiles.realPath(file.path)
            ?? AgentLibraryFiles.realPath(file.deletingLastPathComponent().path).map { $0 + "/" + file.lastPathComponent }
            ?? file.path
        let digest = SHA256.hash(data: Data(resolved.utf8)).map { String(format: "%02x", $0) }.joined()
        return String(digest.prefix(32)) + ".lock"
    }
}

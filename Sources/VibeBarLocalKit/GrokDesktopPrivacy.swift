import Darwin
import Foundation

extension GrokDesktopHook {
    package static let privacyMarker = "grok_desktop.private"
    package static let privacyAuthority = "grok_desktop.consent"

    package struct Epoch: Equatable, Sendable {
        let generation: UUID?
        let local: UInt64
    }

    public struct PrivacyOperation: Sendable {
        fileprivate let generation: UUID
    }

    private static let transitions = NSLock()
    static let gate = NSLock()
    nonisolated(unsafe) static var epochs: [String: UInt64] = [:]
    // Retain an exclusive flock as a last resort if both durable writes fail.
    nonisolated(unsafe) private static var failed: [String: Int32] = [:]

    static func lockFile(_ fd: Int32, _ operation: Int32) -> Bool {
        while flock(fd, operation) != 0 {
            if errno != EINTR { return false }
        }
        return true
    }

    private static func absent(_ directory: Int32, _ name: String) -> Bool {
        var info = stat()
        return fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == -1 && errno == ENOENT
    }

    private static func publish(_ value: UUID, in directory: Int32, as name: String) -> Bool {
        let temporary = "grok-desktop-consent-" + UUID().uuidString
        let fd = openat(directory, temporary, O_WRONLY | O_EXCL | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd); unlinkat(directory, temporary, 0) }
        guard writeGeneration(value, to: fd) else { return false }
        // Once created, never replace the authority inode that peers flock.
        let renamed = name == privacyAuthority
            ? renameatx_np(directory, temporary, directory, name, UInt32(RENAME_EXCL))
            : renameat(directory, temporary, directory, name)
        return renamed == 0 && fsync(directory) == 0
    }

    private static func writeGeneration(_ value: UUID, to fd: Int32) -> Bool {
        let bytes = Array(value.uuidString.utf8)
        return bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress!, $0.count, 0) } == bytes.count
            && ftruncate(fd, off_t(bytes.count)) == 0 && fsync(fd) == 0
    }

    private static func generation(_ fd: Int32) -> UUID? {
        var bytes = [UInt8](repeating: 0, count: 37)
        guard pread(fd, &bytes, bytes.count, 0) == 36 else { return nil }
        return UUID(uuidString: String(decoding: bytes.prefix(36), as: UTF8.self))
    }

    private static func authority(_ directory: Int32, create: Bool) -> Int32 {
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        var fd = openat(directory, privacyAuthority, flags)
        if fd < 0 && errno == ENOENT && create {
            _ = publish(UUID(), in: directory, as: privacyAuthority)
            fd = openat(directory, privacyAuthority, flags)
        }
        guard fd >= 0 else { return -1 }
        var info = stat()
        let writeProhibited = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND)
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_flags & writeProhibited == 0 else {
            close(fd)
            return -1
        }
        return fd
    }

    // Keep the shared lock through the actual write, read or ledger COMMIT.
    // Inbox maintenance uses a separate lock and never contends on this one.
    static func openConsent(_ directory: Int32, home: String, exclusive: Bool = false) -> Int32 {
        guard gate.withLock({ failed[home] == nil }), absent(directory, privacyMarker) else { return -1 }
        let fd = authority(directory, create: settingsPrivacy(directory) == false)
        guard fd >= 0 else { return -1 }
        let mode = exclusive ? LOCK_EX : LOCK_SH
        guard lockFile(fd, mode | LOCK_NB), generation(fd) != nil,
              absent(directory, privacyMarker), gate.withLock({ failed[home] == nil }) else {
            close(fd)
            return -1
        }
        return fd
    }

    public static func privacyRecoveryPending(home: String) -> Bool {
        if gate.withLock({ failed[home] != nil }) { return true }
        let directory = directory(home)
        guard directory >= 0 else { return false }
        defer { close(directory) }
        if !absent(directory, privacyMarker) { return true }
        guard !absent(directory, privacyAuthority) else { return false }
        let fd = authority(directory, create: false)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        return generation(fd) == nil
    }

    public static func beginPrivacy(home: String) -> PrivacyOperation? {
        transitions.withLock {
            let retained = gate.withLock { () -> Int32 in
                epochs[home, default: 0] &+= 1
                return failed.updateValue(-1, forKey: home) ?? -1
            }
            let directory = directory(home)
            guard directory >= 0 else {
                if retained >= 0 { gate.withLock { failed[home] = retained } }
                return nil
            }
            defer { close(directory) }
            let fd = retained >= 0 ? retained : authority(directory, create: true)
            guard fd >= 0, retained >= 0 || lockFile(fd, LOCK_EX) else {
                if fd >= 0 { close(fd) }
                return nil
            }
            // Revocation needs no new blocks. Invalidate before replacing
            // the marker so a failed attempt cannot leave an older ticket
            // authorized to reopen collection.
            let revoked = ftruncate(fd, 0) == 0 && fsync(fd) == 0
            let ticket = UUID()
            let marked = publish(ticket, in: directory, as: privacyMarker)
            guard marked && writeGeneration(ticket, to: fd) else {
                if revoked || marked { close(fd) }
                else { gate.withLock { failed[home] = fd } }
                return nil
            }
            close(fd)
            _ = gate.withLock { failed.removeValue(forKey: home) }
            return PrivacyOperation(generation: ticket)
        }
    }

    public static func finishPrivacy(home: String, operation: PrivacyOperation, persistDisabled: () -> Bool) -> Bool {
        transitions.withLock {
            let directory = directory(home)
            guard directory >= 0 else { return false }
            defer { close(directory) }
            let fd = authority(directory, create: false)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            guard gate.withLock({ failed[home] == nil }), lockFile(fd, LOCK_EX),
                  generation(fd) == operation.generation,
                  readFile(directory, privacyMarker, maximum: 36) == Data(operation.generation.uuidString.utf8),
                  persistDisabled(), settingsPrivacy(directory) == false,
                  writeGeneration(UUID(), to: fd),
                  unlinkat(directory, privacyMarker, 0) == 0 else { return false }
            _ = fsync(directory)
            return true
        }
    }

    // A privacy cleanup scheduled by an older app instance must not erase
    // newly allowed turns after the explicit resume operation has finished.
    package static func whilePrivate<T>(home: String, _ body: () throws -> T) throws -> T {
        let directory = directory(home)
        guard directory >= 0 else { throw CancellationError() }
        defer { close(directory) }
        let fd = authority(directory, create: true)
        guard fd >= 0 else { throw CancellationError() }
        defer { close(fd) }
        guard lockFile(fd, LOCK_SH | LOCK_NB),
              !absent(directory, privacyMarker) || generation(fd) == nil || settingsPrivacy(directory) != false
        else { throw CancellationError() }
        return try body()
    }

    package static func epoch(_ home: String) -> Epoch {
        let directory = directory(home)
        guard directory >= 0 else { return Epoch(generation: nil, local: 0) }
        defer { close(directory) }
        let fd = openConsent(directory, home: home)
        guard fd >= 0 else { return Epoch(generation: nil, local: 0) }
        defer { close(fd) }
        return epoch(home, authority: fd)
    }

    private static func epoch(_ home: String, authority: Int32) -> Epoch {
        Epoch(generation: generation(authority), local: gate.withLock { epochs[home, default: 0] })
    }

    package static func commit(home: String, epoch: Epoch, requireEnabled: Bool = true, _ body: () throws -> Void) throws {
        let directory = directory(home)
        guard directory >= 0 else { throw CancellationError() }
        defer { close(directory) }
        guard lockFile(directory, LOCK_SH) else { throw CancellationError() }
        let fd = openConsent(directory, home: home)
        guard fd >= 0 else { throw CancellationError() }
        defer { close(fd) }
        guard Self.epoch(home, authority: fd) == epoch,
              allowed(directory, requireEnabled: requireEnabled) else { throw CancellationError() }
        try body()
    }
}

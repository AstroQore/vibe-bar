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
        package let cleanup: PrivacyCleanup

        fileprivate init(cleanup: PrivacyCleanup) {
            self.cleanup = cleanup
        }
    }

    public struct PrivacyCleanup: Equatable, Sendable {
        let home: String
        fileprivate let marker: UUID
        fileprivate let generation: AuthorityGeneration
    }

    fileprivate enum AuthorityGeneration: Equatable, Sendable {
        case active(UUID)
        case revoked
    }

    public enum PrivacyRecovery: Equatable, Sendable {
        case inactive
        case pending(PrivacyCleanup?)
        case interruptedResume
        case failedTransition
        case transitioning
        case busy
        case unknown

        package var cleanupOperation: PrivacyCleanup? {
            if case .pending(let operation) = self { return operation }
            return nil
        }
    }

    package struct PrivacyLockBusy: Error {}

    private static let transitions = NSLock()
    static let gate = NSLock()
    nonisolated(unsafe) static var epochs: [String: UInt64] = [:]
    nonisolated(unsafe) private static var beginningPrivacy: Set<String> = []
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

    // A successful zero-byte read is the revocation written by beginPrivacy.
    // A malformed or unreadable authority is an unknown state.
    private static func authorityGeneration(_ fd: Int32) -> AuthorityGeneration? {
        var byte: UInt8 = 0
        switch pread(fd, &byte, 1, 0) {
        case 0: return .revoked
        case 1: return generation(fd).map(AuthorityGeneration.active)
        default: return nil
        }
    }

    private static func localRecovery(_ home: String) -> PrivacyRecovery? {
        gate.withLock {
            if beginningPrivacy.contains(home) { return .transitioning }
            return failed[home] == nil ? nil : .failedTransition
        }
    }

    private static func recovery(home: String, directory: Int32, authority fd: Int32) -> PrivacyRecovery {
        if let local = localRecovery(home) { return local }
        guard settingsPrivacy(directory) != nil, let generation = authorityGeneration(fd) else { return .unknown }

        if absent(directory, privacyMarker) {
            // Revocation alone blocks collection. With no marker UUID there
            // is no durable identity to bind a cleanup to.
            return generation == .revoked ? .pending(nil) : .inactive
        }
        let data = readFile(directory, privacyMarker, maximum: 36)
        guard let marker = UUID(uuidString: String(decoding: data, as: UTF8.self)) else { return .unknown }
        // Resume rotates the authority first. A surviving marker still
        // fences collection, but a new explicit transition must own cleanup.
        guard generation == .active(marker) || generation == .revoked else { return .interruptedResume }
        // The marker identifies the cleanup even if a crash left the
        // authority revoked. Both values must match again before every step.
        return .pending(PrivacyCleanup(home: home, marker: marker, generation: generation))
    }

    public static func privacyRecoveryPending(home: String) -> PrivacyRecovery {
        if let local = localRecovery(home) { return local }
        let directory = directory(home)
        guard directory >= 0 else { return .unknown }
        defer { close(directory) }
        if absent(directory, privacyAuthority) {
            return absent(directory, privacyMarker) && settingsPrivacy(directory) != nil ? .inactive : .unknown
        }
        let fd = authority(directory, create: false)
        guard fd >= 0 else { return .unknown }
        defer { close(fd) }
        guard lockFile(fd, LOCK_SH | LOCK_NB) else { return errno == EWOULDBLOCK ? .busy : .unknown }
        return recovery(home: home, directory: directory, authority: fd)
    }

    // Revocation itself is durable evidence of privacy. Give an interrupted
    // revocation a marker UUID before scheduling cleanup, under the resume lock.
    package static func recoverRevokedPrivacy(home: String) -> PrivacyRecovery {
        let directory = directory(home)
        guard directory >= 0 else { return .unknown }
        defer { close(directory) }
        let fd = authority(directory, create: false)
        guard fd >= 0 else { return .unknown }
        defer { close(fd) }
        guard lockFile(fd, LOCK_EX | LOCK_NB) else { return errno == EWOULDBLOCK ? .busy : .unknown }
        let state = recovery(home: home, directory: directory, authority: fd)
        guard state == .pending(nil) else { return state }
        let marker = UUID()
        guard publish(marker, in: directory, as: privacyMarker) else { return .unknown }
        return .pending(PrivacyCleanup(home: home, marker: marker, generation: .revoked))
    }

    public static func beginPrivacy(home: String) -> PrivacyOperation? {
        transitions.withLock {
            let retained = gate.withLock { () -> Int32 in
                beginningPrivacy.insert(home)
                epochs[home, default: 0] &+= 1
                return failed.updateValue(-1, forKey: home) ?? -1
            }
            defer { _ = gate.withLock { beginningPrivacy.remove(home) } }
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
            return PrivacyOperation(cleanup: PrivacyCleanup(home: home, marker: ticket, generation: .active(ticket)))
        }
    }

    public static func finishPrivacy(home: String, operation: PrivacyOperation, persistDisabled: () -> Bool) -> Bool {
        transitions.withLock {
            let cleanup = operation.cleanup
            guard cleanup.home == home else { return false }
            let directory = directory(home)
            guard directory >= 0 else { return false }
            defer { close(directory) }
            let fd = authority(directory, create: false)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            guard gate.withLock({ failed[home] == nil }), lockFile(fd, LOCK_EX),
                  generation(fd) == cleanup.marker,
                  readFile(directory, privacyMarker, maximum: 36) == Data(cleanup.marker.uuidString.utf8),
                  settingsPrivacy(directory) != nil,
                  persistDisabled(), settingsPrivacy(directory) == false,
                  writeGeneration(UUID(), to: fd),
                  unlinkat(directory, privacyMarker, 0) == 0 else { return false }
            _ = fsync(directory)
            return true
        }
    }

    // Check and execute synchronously under the same flock used to resume.
    // Call on the actor that owns the store, after any suspension to reach it.
    package static func whilePrivate<T>(_ operation: PrivacyCleanup, _ body: () throws -> T) throws -> T {
        let directory = directory(operation.home)
        guard directory >= 0 else { throw CancellationError() }
        defer { close(directory) }
        let fd = authority(directory, create: false)
        guard fd >= 0 else { throw CancellationError() }
        defer { close(fd) }
        guard lockFile(fd, LOCK_SH | LOCK_NB) else {
            if errno == EWOULDBLOCK { throw PrivacyLockBusy() }
            throw CancellationError()
        }
        let state = recovery(home: operation.home, directory: directory, authority: fd)
        if state == .busy || state == .transitioning { throw PrivacyLockBusy() }
        guard state == .pending(operation) else { throw CancellationError() }
        return try body()
    }

    package static func withPrivacyCleanup<T>(_ operation: PrivacyCleanup?, _ body: () throws -> T) throws -> T {
        if let operation { return try whilePrivate(operation, body) }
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

import Foundation

/// What reading a state file found.
///
/// "Missing" and "unreadable" are opposite facts and callers must not merge
/// them: a file that is not there is a legitimate empty start, while a file
/// that is there but cannot be read is *unknown*. Treating the second as the
/// first is how a store loads nothing, adds one fresh entry, and then saves
/// that over the user's whole history.
public enum StateFileRead<Value> {
    /// No file. Starting empty is correct.
    case missing
    /// The file itself decoded.
    case loaded(Value)
    /// The file did not decode; this is its last good generation (`.bak`).
    case recovered(Value)
    /// The file is there but neither it nor its `.bak` decodes. Unknown:
    /// the caller must not write over it.
    case unreadable

    /// The decoded value, from the file or its backup.
    public var value: Value? {
        switch self {
        case .loaded(let value), .recovered(let value): return value
        case .missing, .unreadable: return nil
        }
    }

    public var isUnreadable: Bool {
        if case .unreadable = self { return true }
        return false
    }
}

/// Last-good protection for small JSON state files under `~/.vibebar/`
/// such as history and learned values. Rebuildable quota caches use only the
/// quarantine helper to preserve undecodable bytes before replacement.
///
/// - Before each write, a file that is there now and *valid* becomes
///   `<file>.bak` (a hard link, so no bytes are copied; the atomic write that
///   follows replaces the primary's inode and leaves the old one to the link).
/// - A file that is there and *not* valid is copied aside as
///   `<file>.bad-<UTC time>` before anything replaces it, and only the newest
///   `retainedQuarantineCount` such copies are kept. A failed copy or a
///   primary that cannot be read within the size cap blocks replacement.
/// - A read of an invalid file returns the `.bak`'s value instead, and when
///   that is unusable too, `.unreadable` — never an empty default.
/// - A file that is not there reads as `.missing` without looking at the
///   `.bak`: an atomic write replaces a file, it never leaves it absent, so an
///   absent file was removed on purpose.
///
/// A value type owned by the store that writes the file. It remembers the
/// fingerprint of the generation it last read or wrote, so a store writing
/// back over its own file does not have to decode that file again to know it
/// is valid.
public struct LastGoodStateFile: Sendable {
    public static let retainedQuarantineCount = 3

    enum WriteError: Error {
        case unreadablePrimary
    }

    public let url: URL
    /// Larger than this is treated as corrupt without being read.
    public let maxBytes: Int
    private var verified: Fingerprint?
    private(set) var primaryCouldNotBeRead = false

    public init(url: URL, maxBytes: Int) {
        self.url = url
        self.maxBytes = maxBytes
    }

    public var backupURL: URL {
        url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".bak")
    }

    var quarantinePrefix: String { url.lastPathComponent + ".bad-" }

    // MARK: - Read

    /// Read and decode the file, falling back to its last good generation.
    ///
    /// `decode` defines "valid": anything it throws on is corrupt. An
    /// primary that can be read but fails decoding is copied aside as
    /// `.bad-<time>` unless the latest copy already holds the same bytes.
    /// The primary stays in place until a write can safely replace it.
    public mutating func read<Value>(
        now: Date = Date(),
        _ decode: (Data) throws -> Value
    ) -> StateFileRead<Value> {
        let fm = FileManager.default
        primaryCouldNotBeRead = false
        guard fm.fileExists(atPath: url.path) else {
            verified = nil
            return .missing
        }
        let data = Self.boundedRead(url, maxBytes: maxBytes)
        if let data, let value = try? decode(data) {
            verified = Fingerprint(url)
            return .loaded(value)
        }
        verified = nil
        primaryCouldNotBeRead = data == nil
        if !primaryCouldNotBeRead { quarantine(now: now) }
        if let data = Self.boundedRead(backupURL, maxBytes: maxBytes),
           let value = try? decode(data) {
            SafeLog.warn("\(url.lastPathComponent) is unreadable; using its last good backup")
            return .recovered(value)
        }
        SafeLog.warn("\(url.lastPathComponent) is unreadable and has no usable backup; leaving it untouched")
        return .unreadable
    }

    // MARK: - Write

    /// Atomically replace the file with `data` (mode 0600), keeping the
    /// generation it replaces as `.bak` when that generation is valid and as
    /// a `.bad-<time>` copy when it is not.
    ///
    /// `isValid` is consulted only when the file on disk is not the one this
    /// value last read or wrote. Throwing from it stops the replacement.
    public mutating func write(
        _ data: Data,
        now: Date = Date(),
        isValid: (Data) throws -> Bool
    ) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            let current = Fingerprint(url)
            if let current, current == verified, current.size <= UInt64(clamping: maxBytes) {
                keepAsBackup()
            } else {
                guard let previous = Self.boundedRead(url, maxBytes: maxBytes) else {
                    throw WriteError.unreadablePrimary
                }
                if try isValid(previous) {
                    keepAsBackup()
                } else {
                    try copyToQuarantine(now: now)
                }
            }
        }
        try data.write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: url.path)
        verified = Fingerprint(url)
    }

    /// Remove the file, its backup and every quarantined copy — for an
    /// explicit "erase", where keeping a recoverable copy would defeat the
    /// point.
    @discardableResult
    public mutating func removeAll() -> Bool {
        let quarantined = quarantinedNames().map {
            url.deletingLastPathComponent().appendingPathComponent($0)
        }
        var removed = true
        for file in [url, backupURL] + quarantined {
            if !VibeBarLocalStore.removeItemIfPresent(at: file) { removed = false }
        }
        verified = nil
        return removed
    }

    // MARK: - Private

    /// `link(2)` the current generation to a temporary name, then rename it
    /// over `.bak`: both steps are metadata only, and the rename is atomic,
    /// so `.bak` is never a half-written file. Falls back to a byte copy on a
    /// filesystem without hard links.
    private func keepAsBackup() {
        let fm = FileManager.default
        let staging = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).bak-staging")
        try? fm.removeItem(at: staging)
        if link(url.path, staging.path) == 0 {
            if rename(staging.path, backupURL.path) != 0 {
                try? fm.removeItem(at: staging)
            }
            return
        }
        guard let data = try? Data(contentsOf: url) else { return }
        try? data.write(to: backupURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: backupURL.path)
    }

    /// Copy the current (invalid) file aside, unless the newest quarantined
    /// copy already holds the same bytes, then trim to the newest few.
    /// Internal so a file with its own write rules (`settings.json`) can keep
    /// a copy of damage without adopting the rest of this type.
    func quarantine(now: Date) {
        do {
            try copyToQuarantine(now: now)
        } catch {
            SafeLog.warn("Could not keep a copy of unreadable \(url.lastPathComponent): \(SafeLog.sanitize(error.localizedDescription))")
        }
    }

    /// Preserve the source bytes before replacing or removing the file.
    /// The optional source shares the primary's quarantine names and limit.
    func copyToQuarantine(from source: URL? = nil, now: Date) throws {
        let fm = FileManager.default
        let source = source ?? url
        let directory = url.deletingLastPathComponent()
        let previous = quarantinedNames()
        if let newest = previous.last,
           fm.contentsEqual(atPath: source.path, andPath: directory.appendingPathComponent(newest).path) {
            return
        }
        let target = quarantineDestination(now: now, previous: previous)
        try fm.copyItem(at: source, to: target)
        try? fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: target.path)
        trimQuarantine(previous: previous)
    }

    func quarantineDestination(now: Date, previous: [String]) -> URL {
        let stem = quarantinePrefix + Self.quarantineStamp(now)
        let numberedPrefix = stem + "-"
        let previousSuffix = previous
            .filter { $0.hasPrefix(numberedPrefix) }
            .compactMap { Int($0.dropFirst(numberedPrefix.count)) }
            .max()
        var suffix = (previousSuffix ?? 0) + 1
        let directory = url.deletingLastPathComponent()
        var target = directory.appendingPathComponent(suffix == 1 ? stem : numberedPrefix + String(suffix))
        while FileManager.default.fileExists(atPath: target.path) {
            suffix += 1
            target = directory.appendingPathComponent(numberedPrefix + String(suffix))
        }
        return target
    }

    func trimQuarantine(previous: [String]) {
        let directory = url.deletingLastPathComponent()
        for stale in previous.dropLast(Self.retainedQuarantineCount - 1) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(stale))
        }
    }

    /// Quarantined copies of this file, oldest first. The stamp sorts
    /// lexically in time order, and a same-second `-N` suffix sorts after it.
    func quarantinedNames() -> [String] {
        let directory = url.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix(quarantinePrefix) }.sorted {
            $0.compare($1, options: .numeric) == .orderedAscending
        }
    }

    static func quarantineStamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.formatOptions = [.withYear, .withMonth, .withDay, .withTime, .withTimeZone]
        return formatter.string(from: date)
    }

    private static func boundedRead(_ url: URL, maxBytes: Int) -> Data? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
              size.intValue <= maxBytes
        else { return nil }
        guard let data = try? Data(contentsOf: url), data.count <= maxBytes else { return nil }
        return data
    }

    /// Identity of one generation of the file. An atomic write always
    /// produces a new inode, so a match means "the bytes this value saw".
    private struct Fingerprint: Equatable, Sendable {
        let inode: UInt64
        let size: UInt64
        let modified: Date
        let permissions: UInt16

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let size = (attributes[.size] as? NSNumber)?.uint64Value,
                  let permissions = (attributes[.posixPermissions] as? NSNumber)?.uint16Value,
                  let modified = attributes[.modificationDate] as? Date
            else { return nil }
            self.inode = inode
            self.size = size
            self.modified = modified
            self.permissions = permissions
        }
    }
}

/// Leftovers of Foundation's `.atomic` write: it writes `<name>.sb-XXXXXXXX-YYYYYY`
/// beside the target and renames it into place, and a process killed between
/// the two leaves the temporary behind for good.
public enum AtomicWriteLeftovers {
    /// Leftovers younger than this may belong to a write still in progress —
    /// in this process or a second copy of the app — and are left alone.
    public static let minimumAge: TimeInterval = 10 * 60

    /// Delete files directly inside `directory` whose whole name is
    /// `<target>.sb-<8 alphanumerics>-<6 alphanumerics>`, where `<target>`
    /// satisfies `isTarget`, and that were last modified at least `minimumAge`
    /// ago. Nothing else is touched: no recursion, no symlinks, no other name.
    /// Returns how many were removed.
    @discardableResult
    public static func sweep(
        in directory: URL,
        targets isTarget: (String) -> Bool,
        now: Date = Date(),
        minimumAge: TimeInterval = AtomicWriteLeftovers.minimumAge
    ) -> Int {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var removed = 0
        for name in names {
            guard let target = leftoverTarget(of: name), isTarget(target) else { continue }
            let path = directory.appendingPathComponent(name).path
            guard let attributes = try? fm.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) >= minimumAge
            else { continue }
            if (try? fm.removeItem(atPath: path)) != nil { removed += 1 }
        }
        return removed
    }

    /// The file a leftover name was a temporary for, or nil when `name` is
    /// not exactly `<target>.sb-<8>-<6>`.
    static func leftoverTarget(of name: String) -> String? {
        guard let range = name.range(of: #"\.sb-[A-Za-z0-9]{8}-[A-Za-z0-9]{6}$"#, options: .regularExpression),
              range.lowerBound > name.startIndex
        else { return nil }
        return String(name[..<range.lowerBound])
    }
}

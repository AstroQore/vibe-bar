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

/// Last-good protection for a small JSON state file under `~/.vibebar/` that
/// cannot be rebuilt — history, learned values, anything whose loss means the
/// user starts over. Caches that a refresh rebuilds do not use this: every
/// write here costs a hard link and every corrupt read a copy, which is
/// overhead a cache has no reason to pay.
///
/// - Before each write, a file that is there now and *valid* becomes
///   `<file>.bak` (a hard link, so no bytes are copied; the atomic write that
///   follows replaces the primary's inode and leaves the old one to the link).
/// - A file that is there and *not* valid is copied aside as
///   `<file>.bad-<UTC time>` before anything replaces it, and only the newest
///   `retainedQuarantineCount` such copies are kept.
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

    public let url: URL
    /// Larger than this is treated as corrupt without being read.
    public let maxBytes: Int
    private var verified: Fingerprint?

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
    /// unusable primary is copied aside as `.bad-<time>` (once per distinct
    /// content) but left in place, so it stays unknown until a write that has
    /// something better to put there replaces it.
    public mutating func read<Value>(
        now: Date = Date(),
        _ decode: (Data) throws -> Value
    ) -> StateFileRead<Value> {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            verified = nil
            return .missing
        }
        if let data = Self.boundedRead(url, maxBytes: maxBytes),
           let value = try? decode(data) {
            verified = Fingerprint(url)
            return .loaded(value)
        }
        verified = nil
        quarantine(now: now)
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
            let known = current != nil && current == verified
            if try known || (Self.boundedRead(url, maxBytes: maxBytes).map(isValid) ?? false) {
                keepAsBackup()
            } else {
                quarantine(now: now)
            }
        }
        try data.write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: url.path)
        verified = Fingerprint(url)
    }

    /// Remove the file, its backup and every quarantined copy — for an
    /// explicit "erase", where keeping a recoverable copy would defeat the
    /// point.
    public mutating func removeAll() {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        try? fm.removeItem(at: backupURL)
        for name in quarantinedNames() {
            try? fm.removeItem(at: url.deletingLastPathComponent().appendingPathComponent(name))
        }
        verified = nil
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
        let directory = url.deletingLastPathComponent()
        if let newest = quarantinedNames().last,
           Self.sameContents(url, directory.appendingPathComponent(newest), maxBytes: maxBytes) {
            return
        }
        do {
            try copyToQuarantine(now: now)
        } catch {
            SafeLog.warn("Could not keep a copy of unreadable \(url.lastPathComponent): \(SafeLog.sanitize(error.localizedDescription))")
        }
    }

    /// Preserve the current bytes before a caller that can rebuild its data
    /// replaces them. A failed copy must stop that replacement.
    func copyToQuarantine(now: Date) throws {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let stem = quarantinePrefix + Self.quarantineStamp(now)
        let numberedPrefix = stem + "-"
        let previousSuffix = quarantinedNames()
            .filter { $0.hasPrefix(numberedPrefix) }
            .compactMap { Int($0.dropFirst(numberedPrefix.count)) }
            .max()
        var suffix = (previousSuffix ?? 0) + 1
        var name = suffix == 1 ? stem : numberedPrefix + String(suffix)
        while fm.fileExists(atPath: directory.appendingPathComponent(name).path) {
            suffix += 1
            name = numberedPrefix + String(suffix)
        }
        let target = directory.appendingPathComponent(name)
        try fm.copyItem(at: url, to: target)
        try? fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: target.path)

        let previous = quarantinedNames().filter { $0 != name }
        for stale in previous.dropLast(Self.retainedQuarantineCount - 1) {
            try? fm.removeItem(at: directory.appendingPathComponent(stale))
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
        return try? Data(contentsOf: url)
    }

    private static func sameContents(_ left: URL, _ right: URL, maxBytes: Int) -> Bool {
        let fm = FileManager.default
        guard let leftSize = (try? fm.attributesOfItem(atPath: left.path))?[.size] as? NSNumber,
              let rightSize = (try? fm.attributesOfItem(atPath: right.path))?[.size] as? NSNumber,
              leftSize == rightSize
        else { return false }
        // Past the cap the bytes are not worth reading twice; equal length is
        // as close as this gets, and the cost of being wrong is one fewer copy.
        guard leftSize.intValue <= maxBytes else { return true }
        return (try? Data(contentsOf: left)) == (try? Data(contentsOf: right))
    }

    /// Identity of one generation of the file. An atomic write always
    /// produces a new inode, so a match means "the bytes this value saw".
    private struct Fingerprint: Equatable, Sendable {
        let inode: UInt64
        let size: UInt64
        let modified: Date

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let size = (attributes[.size] as? NSNumber)?.uint64Value,
                  let modified = attributes[.modificationDate] as? Date
            else { return nil }
            self.inode = inode
            self.size = size
            self.modified = modified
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

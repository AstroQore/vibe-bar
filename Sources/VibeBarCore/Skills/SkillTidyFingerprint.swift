import CryptoKit
import Foundation

/// A version fingerprint used for destructive skill tidying. The legacy
/// receipt is computed from the same read, preserving existing projections.
struct SkillTidyFingerprint: Equatable, Sendable {
    let legacy: String
    let strict: String
}

extension SkillDirectoryHasher {
    static func tidyFingerprint(directory: URL) throws -> SkillTidyFingerprint {
        let entries = try tidyEntries(directory: directory)
        var legacy = SHA256()
        var details = SHA256()
        let separator = Data([0])
        for entry in entries {
            try Task.checkCancellation()
            // Path, kind, mode and payload length disambiguate the legacy
            // stream. Only hidden payloads need a separate content digest.
            details.update(data: Data(entry.record.utf8))
            details.update(data: separator)
            guard entry.kind != S_IFDIR else { continue }
            if entry.hidden {
                try hashPayload(entry, into: &details)
                details.update(data: separator)
            } else {
                legacy.update(data: Data(entry.path.utf8))
                legacy.update(data: separator)
                try hashPayload(entry, into: &legacy)
                legacy.update(data: separator)
            }
        }
        let receipt = legacy.finalize().map { String(format: "%02x", $0) }.joined()
        details.update(data: Data(receipt.utf8))
        return SkillTidyFingerprint(
            legacy: receipt, strict: details.finalize().map { String(format: "%02x", $0) }.joined()
        )
    }

    /// Metadata only. The copy scanner reuses its payload fingerprint on
    /// every unchanged poll, including after chmod or a hidden-file edit.
    static func tidyTreeMetadata(directory: URL) throws -> TreeMetadata {
        let entries = try tidyEntries(directory: directory)
        var stamp = SHA256()
        var newest: Date?
        for entry in entries {
            stamp.update(data: Data("\(entry.record)\0\(entry.stamp)\0".utf8))
            if entry.kind != S_IFDIR, !entry.hidden, newest.map({ $0 < entry.modified }) ?? true {
                newest = entry.modified
            }
        }
        return TreeMetadata(
            stamp: stamp.finalize().map { String(format: "%02x", $0) }.joined(),
            newestModification: newest
        )
    }

    private static func hashPayload(_ entry: TidyTreeEntry, into hasher: inout SHA256) throws {
        if entry.kind == S_IFLNK {
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: entry.url.path)
            guard target.utf8.count == entry.size else { throw SkillResolutionError.contentChanged }
            hasher.update(data: Data(target.utf8))
            return
        }
        let fd = open(entry.url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size == entry.size, info.st_ino == entry.inode else {
            throw SkillResolutionError.contentChanged
        }
        var remaining = entry.size
        while remaining > 0 {
            try Task.checkCancellation()
            guard let data = try handle.read(upToCount: Int(min(remaining, 1024 * 1024))), !data.isEmpty else {
                throw SkillResolutionError.contentChanged
            }
            remaining -= Int64(data.count)
            hasher.update(data: data)
        }
        guard fstat(fd, &info) == 0, info.st_size == entry.size,
              info.st_ctimespec.tv_sec == entry.changeSeconds,
              info.st_ctimespec.tv_nsec == entry.changeNanoseconds else {
            throw SkillResolutionError.contentChanged
        }
    }

    private struct TidyTreeEntry {
        let url: URL
        let path: String
        let kind: mode_t
        let hidden: Bool
        let size: Int64
        let inode: UInt64
        let changeSeconds: Int
        let changeNanoseconds: Int
        let record: String
        let stamp: String
        let modified: Date
    }

    static func tidyMetadataFields(path: String, statInfo info: stat) -> (record: String, stamp: String) {
        let kind = info.st_mode & S_IFMT
        let mode = kind == S_IFLNK ? 0 : info.st_mode & 0o111
        let size = kind == S_IFDIR ? 0 : info.st_size
        let time = info.st_mtimespec
        let change = info.st_ctimespec
        return ("\(path)\0\(kind)\0\(mode)\0\(size)",
                "\(info.st_dev):\(info.st_ino):\(time.tv_sec):\(time.tv_nsec):\(change.tv_sec):\(change.tv_nsec)")
    }

    private static func tidyEntries(directory: URL) throws -> [TidyTreeEntry] {
        var result: [TidyTreeEntry] = []
        func collect(_ url: URL, path: String, hidden: Bool) throws {
            try Task.checkCancellation()
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let kind = info.st_mode & S_IFMT
            if kind == S_IFREG && url.lastPathComponent == ".DS_Store" { return }
            guard path.isEmpty ? kind == S_IFDIR : [S_IFDIR, S_IFREG, S_IFLNK].contains(kind) else {
                throw SkillResolutionError.contentChanged
            }
            let size = kind == S_IFDIR ? 0 : info.st_size
            let time = info.st_mtimespec
            let change = info.st_ctimespec
            let metadata = tidyMetadataFields(path: path, statInfo: info)
            result.append(TidyTreeEntry(
                url: url, path: path, kind: kind, hidden: hidden, size: size, inode: info.st_ino,
                changeSeconds: change.tv_sec, changeNanoseconds: change.tv_nsec, record: metadata.record,
                stamp: metadata.stamp,
                modified: Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
            ))
            if kind == S_IFDIR {
                for name in try FileManager.default.contentsOfDirectory(atPath: url.path) {
                    let relativePath = path.isEmpty ? name : "\(path)/\(name)"
                    try collect(url.appendingPathComponent(name), path: relativePath, hidden: hidden || name.hasPrefix("."))
                }
            }
        }
        try collect(directory, path: "", hidden: false)
        return result.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
    }
}

import CryptoKit
import Foundation

/// Content fingerprint for a skill directory.
///
/// One SHA-256 over every non-hidden regular file, walked recursively and
/// ordered by relative POSIX path (compared as UTF-8 bytes, so the digest does
/// not depend on locale collation). Each file contributes
/// `<relative path>\0<payload>\0` — the separators are what stop
/// `{"ab": "c"}` and `{"a": "bc"}` from hashing identically.
///
/// Symlinks *inside* a skill hash as their target path string, not the bytes
/// they point at: it is cheap, it keeps the walk from following a link out of
/// the tree (or into a cycle), and a re-pointed link is itself a content
/// change worth noticing.
///
/// Hidden entries are skipped at every level, so `.git/` and `.DS_Store`
/// churn does not invalidate a copy that is otherwise untouched. Empty
/// directories contribute nothing and are therefore invisible to the digest.
///
/// The root itself must not be a symlink. A linked shared skill
/// (`SkillOrigin.linked`) is exactly that, and its tree belongs to the folder
/// it points at: walking through the link would read every byte of a
/// checkout Vibe Bar does not manage. Callers that mean to read a resolved
/// tree (`SkillReadScope`) pass the resolved directory instead.
public enum SkillDirectoryHasher {
    public static func hash(directory: URL) throws -> String {
        try refuseSymlinkRoot(directory)
        var entries: [(path: String, url: URL, isSymlink: Bool)] = []
        try collect(directory: directory, relativePath: "", into: &entries)
        entries.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }

        var hasher = SHA256()
        let separator = Data([0])
        for entry in entries {
            hasher.update(data: Data(entry.path.utf8))
            hasher.update(data: separator)
            if entry.isSymlink {
                let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: entry.url.path)) ?? ""
                hasher.update(data: Data(target.utf8))
            } else {
                hasher.update(data: try Data(contentsOf: entry.url, options: [.mappedIfSafe]))
            }
            hasher.update(data: separator)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Cheap tree-change stamp for polling. It walks names and metadata but
    /// never reads file payloads; callers can reuse a previously verified
    /// content hash while this stamp is unchanged.
    public static func metadataStamp(directory: URL) throws -> String {
        try treeMetadata(directory: directory).stamp
    }

    /// The metadata stamp plus the newest modification time seen during the
    /// same walk. The copies view shows "changed <date>" per copy, and a
    /// second walk just for that date would double the polling cost.
    public struct TreeMetadata: Hashable, Sendable {
        public let stamp: String
        /// `nil` for a tree with no hashed entries.
        public let newestModification: Date?
    }

    public static func treeMetadata(directory: URL) throws -> TreeMetadata {
        try refuseSymlinkRoot(directory)
        var entries: [StatEntry] = []
        try collectStat(directory: directory, relativePath: "", into: &entries)
        entries.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }

        var hasher = SHA256()
        let separator = Data([0])
        var newest: Date?
        for entry in entries {
            if newest.map({ entry.modified > $0.timeIntervalSince1970 }) ?? true {
                newest = Date(timeIntervalSince1970: entry.modified)
            }
            let target = entry.isSymlink
                ? (try? FileManager.default.destinationOfSymbolicLink(atPath: entry.url.path)) ?? ""
                : ""
            let record = "\(entry.path)\0\(entry.size)\0\(entry.modified.bitPattern)\0\(entry.inode)\0\(target)"
            hasher.update(data: Data(record.utf8))
            hasher.update(data: separator)
        }
        return TreeMetadata(
            stamp: hasher.finalize().map { String(format: "%02x", $0) }.joined(),
            newestModification: newest
        )
    }

    /// One `lstat` per entry, carrying what the stamp needs. The stamp walk
    /// runs for every shared copy on every two-second reload; going through
    /// `FileManager.attributesOfItem` twice per file (once to classify it,
    /// once for its size, date and inode) was most of that reload's cost.
    private struct StatEntry {
        let path: String
        let url: URL
        let isSymlink: Bool
        let size: UInt64
        let modified: Double
        let inode: UInt64
    }

    private static func collectStat(
        directory: URL,
        relativePath: String,
        into entries: inout [StatEntry]
    ) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        for name in names {
            if name.hasPrefix(".") { continue }
            let child = directory.appendingPathComponent(name)
            let childRelativePath = relativePath.isEmpty ? name : "\(relativePath)/\(name)"
            var info = stat()
            guard lstat(child.path, &info) == 0 else { continue }
            let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                try collectStat(directory: child, relativePath: childRelativePath, into: &entries)
            case S_IFLNK, S_IFREG:
                entries.append(StatEntry(
                    path: childRelativePath,
                    url: child,
                    isSymlink: info.st_mode & S_IFMT == S_IFLNK,
                    size: UInt64(info.st_size),
                    modified: modified,
                    inode: UInt64(info.st_ino)
                ))
            default:
                continue
            }
        }
    }

    private static func refuseSymlinkRoot(_ directory: URL) throws {
        guard SkillFileSystem.kind(of: directory) != .symlink else {
            throw SkillError.sourceNotADirectory(directory.lastPathComponent)
        }
    }

    private static func collect(
        directory: URL,
        relativePath: String,
        into entries: inout [(path: String, url: URL, isSymlink: Bool)]
    ) throws {
        let fm = FileManager.default
        let names = try fm.contentsOfDirectory(atPath: directory.path)
        for name in names {
            if name.hasPrefix(".") { continue }
            let child = directory.appendingPathComponent(name)
            let childRelativePath = relativePath.isEmpty ? name : "\(relativePath)/\(name)"
            guard let attributes = try? fm.attributesOfItem(atPath: child.path) else { continue }
            switch attributes[.type] as? FileAttributeType {
            case .typeDirectory:
                try collect(directory: child, relativePath: childRelativePath, into: &entries)
            case .typeSymbolicLink:
                entries.append((childRelativePath, child, true))
            case .typeRegular:
                entries.append((childRelativePath, child, false))
            default:
                continue
            }
        }
    }
}

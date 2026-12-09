import CryptoKit
import Foundation

enum SyncLibraryArchive {
    static let limit = 8 << 20
    static let maximumEntries = 2_048

    static let ignoredNames: Set<String> = [
        ".venv", "venv", "node_modules", "__pycache__", ".git", ".ds_store",
        ".pytest_cache", ".mypy_cache", ".ruff_cache", ".cache", ".tox", ".nox"
    ]

    static func ignores(_ name: String) -> Bool { ignoredNames.contains(name.lowercased()) }

    static func ignoresPath(_ path: String) -> Bool {
        path.split(separator: "/").contains { ignores(String($0)) }
    }

    struct Entry: Equatable, Sendable {
        let path: String
        /// Nil represents an empty directory or an explicit parent.
        let contents: Data?
        let executable: Bool

        init(_ path: String, _ contents: Data?, executable: Bool = false) {
            self.path = path
            self.contents = contents
            self.executable = executable
        }
    }

    /// Legacy archives may include ignored entries and the directories
    /// that existed only to contain them.
    static func portableEntries(_ entries: [Entry]) -> [Entry] {
        var ignoredParents: Set<String> = []
        for entry in entries where ignoresPath(entry.path) {
            var path = entry.path
            while let slash = path.lastIndex(of: "/") {
                path = String(path[..<slash])
                ignoredParents.insert(path)
            }
        }
        var portableParents: Set<String> = []
        let portable = entries.reversed().filter { entry in
            guard !ignoresPath(entry.path),
                  entry.contents != nil || !ignoredParents.contains(entry.path) || portableParents.contains(entry.path)
            else { return false }
            if let slash = entry.path.lastIndex(of: "/") { portableParents.insert(String(entry.path[..<slash])) }
            return true
        }
        return Array(portable.reversed())
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func validateName(_ name: String) throws {
        guard SkillPathValidator.isValid(name), name.utf8.count <= 200 else {
            throw DeviceSyncLibraryError.invalidContent
        }
        try validatePath(name)
    }

    static func validatePath(_ path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.utf8.count <= 1_024, components.count <= 24,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }),
              !path.contains("\\"), !path.contains(":"), !path.contains("\u{FFFD}"),
              !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw DeviceSyncLibraryError.invalidContent
        }
    }

    static func encode(_ entries: [Entry]) throws -> Data {
        guard entries.count <= maximumEntries else { throw DeviceSyncLibraryError.tooLarge }
        var archive = Data()
        var kinds: [String: Bool] = [:]
        var foldedPaths: Set<String> = []
        var hasSkill = false
        let normalized = entries.map { Entry($0.path.precomposedStringWithCanonicalMapping, $0.contents, executable: $0.executable) }
        for entry in normalized.sorted(by: { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }) {
            try Task.checkCancellation()
            try validatePath(entry.path)
            let path = entry.path.precomposedStringWithCanonicalMapping
            let folded = path.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            let directory = entry.contents == nil
            guard foldedPaths.insert(folded).inserted, !directory || !entry.executable else {
                throw DeviceSyncLibraryError.invalidContent
            }
            // Requiring explicit parents makes mixed file/directory aliases unambiguous.
            if let slash = path.lastIndex(of: "/") {
                let parent = String(path[..<slash])
                guard kinds[parent] == true else { throw DeviceSyncLibraryError.invalidContent }
            }
            kinds[path] = directory
            let bytes = entry.contents ?? Data()
            if path == "SKILL.md" && !directory { hasSkill = String(data: bytes, encoding: .utf8) != nil }
            guard bytes.count <= limit - archive.count - path.utf8.count - 9 else {
                throw DeviceSyncLibraryError.tooLarge
            }
            appendCount(path.utf8.count, to: &archive)
            archive.append(contentsOf: path.utf8)
            archive.append(directory ? 0 : (entry.executable ? 2 : 1))
            appendCount(bytes.count, to: &archive)
            archive.append(bytes)
        }
        guard hasSkill else { throw DeviceSyncLibraryError.invalidContent }
        return archive
    }

    static func decode(_ archive: Data) throws -> [Entry] {
        guard archive.count <= limit else { throw DeviceSyncLibraryError.tooLarge }
        var cursor = archive.startIndex
        func take(_ count: Int) throws -> Data {
            guard count <= archive.endIndex - cursor else { throw DeviceSyncLibraryError.invalidContent }
            let end = cursor + count
            defer { cursor = end }
            return archive.subdata(in: cursor..<end)
        }
        func count() throws -> Int { try take(4).reduce(0) { ($0 << 8) | Int($1) } }
        var entries: [Entry] = []
        while cursor < archive.endIndex {
            try Task.checkCancellation()
            guard entries.count < maximumEntries else { throw DeviceSyncLibraryError.tooLarge }
            let length = try count()
            guard length <= 1_024, let path = try String(data: take(length), encoding: .utf8) else {
                throw DeviceSyncLibraryError.invalidContent
            }
            let mode = try take(1).first!
            let size = try count()
            guard mode <= 2, mode != 0 || size == 0 else { throw DeviceSyncLibraryError.invalidContent }
            entries.append(try Entry(path, mode == 0 ? nil : take(size), executable: mode == 2))
        }
        guard try encode(entries) == archive else { throw DeviceSyncLibraryError.invalidContent }
        return entries
    }

    private static func appendCount(_ count: Int, to archive: inout Data) {
        var bytes = UInt32(count).bigEndian
        withUnsafeBytes(of: &bytes) { archive.append(contentsOf: $0) }
    }
}

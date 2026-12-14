import Darwin
import Foundation

enum SkillTidyPathState: Codable, Equatable, Sendable {
    case missing
    case directory(String)
    case link(String)

    static func inspect(_ url: URL) throws -> Self {
        switch SkillFileSystem.presence(of: url) {
        case .absent: return .missing
        case .present(.directory): return .directory(try SkillDirectoryHasher.tidyFingerprint(directory: url).strict)
        case .present(.symlink): return .link(try FileManager.default.destinationOfSymbolicLink(atPath: url.path))
        default: throw SkillResolutionError.contentChanged
        }
    }
}

struct SkillTidyJournal: Sendable {
    struct Step: Codable, Sendable {
        /// nil names the shared directory. Every path is re-derived and
        /// validated from the directory name and app on replay.
        let app: SkillAppTarget?
        let before: SkillTidyPathState
        let after: SkillTidyPathState
    }

    struct Entry: Codable, Sendable {
        enum Phase: String, Codable, Sendable {
            case prepared, committed, undoing, undone
        }

        let token: UUID
        let id: SkillTidyItem.ID
        var phase: Phase
        let steps: [Step]
        let sharedGuard: SkillTidyPathState?
        let beforeSkill: Skill?
        let afterSkill: Skill?
        let suppression: SkillTidyKeepBoth?
    }

    struct Manifest: Codable, Sendable {
        var schemaVersion = 1
        let id: UUID
        let createdAt: Date
        var finished = false
        var entries: [Entry] = []

        var interrupted: Bool {
            !finished || entries.contains { $0.phase == .prepared || $0.phase == .undoing }
        }
    }

    let homeDirectory: String

    var root: URL {
        SkillBackupManager(homeDirectory: homeDirectory).rootDirectory.appendingPathComponent("tidy", isDirectory: true)
    }

    var home: URL { URL(fileURLWithPath: homeDirectory, isDirectory: true) }

    func create(id: UUID) throws {
        let target = batch(id)
        try SkillFileSystem.validateExistingDirectoryAncestors(target, homeDirectory: homeDirectory)
        try SkillFileSystem.ensureDirectory(root, stopAt: home, permissions: 0o700)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try save(Manifest(id: id, createdAt: Date()))
        try sync(root)
        try sync(root.deletingLastPathComponent())
        try sync(root.deletingLastPathComponent().deletingLastPathComponent())
    }

    func save(_ manifest: Manifest) throws {
        let file = batch(manifest.id).appendingPathComponent("manifest.json")
        try SkillFileSystem.validateDirectoryAncestors(file, homeDirectory: homeDirectory)
        guard [.missing, .regularFile].contains(SkillFileSystem.kind(of: file)) else {
            throw SkillTidyFailure.unavailable
        }
        try JSONEncoder().encode(manifest).write(to: file, options: .atomic)
        try sync(file)
        try sync(file.deletingLastPathComponent())
    }

    func load(_ id: UUID) throws -> Manifest {
        let file = batch(id).appendingPathComponent("manifest.json")
        guard (try? SkillFileSystem.validateDirectoryAncestors(file, homeDirectory: homeDirectory)) != nil,
              SkillFileSystem.kind(of: file) == .regularFile else { throw SkillTidyFailure.batchNotFound }
        let data = try Data(contentsOf: file)
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        guard manifest.schemaVersion == 1, manifest.id == id else { throw SkillTidyFailure.unavailable }
        return manifest
    }

    func manifests() -> [Manifest] {
        guard SkillFileSystem.kind(of: root) == .directory,
              (try? SkillFileSystem.validateDirectoryAncestors(root, homeDirectory: homeDirectory)) != nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.compactMap { UUID(uuidString: $0) }.compactMap { try? load($0) }.sorted {
            ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString)
        }
    }

    func prune() {
        let ordered = manifests()
        for stale in ordered.dropFirst(5) where !stale.interrupted {
            try? FileManager.default.removeItem(at: batch(stale.id))
        }
    }

    func batch(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    func payload(_ id: UUID, entry: Entry, index: Int) -> URL {
        batch(id).appendingPathComponent("\(entry.token.uuidString)-\(index)", isDirectory: true)
    }

    func path(for id: SkillTidyItem.ID, app: SkillAppTarget?) throws -> URL {
        try SkillPathValidator.validate(directoryName: id.directoryName)
        let engine = SkillSyncEngine(homeDirectory: homeDirectory)
        let url: URL
        if let app {
            guard app.supportsProjection else { throw SkillTidyFailure.invalidSelection }
            url = engine.destination(for: id.directoryName, app: app)
        } else {
            url = engine.sourceDirectory(for: id.directoryName)
        }
        guard SkillAppCatalog.isWriteAllowed(url, homeDirectory: homeDirectory) else {
            throw SkillError.writeOutsideAllowedRoots(url.path)
        }
        try SkillFileSystem.validateExistingDirectoryAncestors(url, homeDirectory: homeDirectory)
        return url
    }

    /// A same-volume rename preserves the original tree and its inode.
    /// Only EXDEV is a reason to copy; publish a complete, verified backup
    /// before deleting the source. A partial cross-volume copy is disposable.
    func evacuate(_ from: URL, to backup: URL, expected: SkillTidyPathState) throws {
        try SkillFileSystem.validateDirectoryAncestors(from, homeDirectory: homeDirectory)
        try SkillFileSystem.validateDirectoryAncestors(backup, homeDirectory: homeDirectory)
        guard try SkillTidyPathState.inspect(from) == expected else { throw SkillResolutionError.contentChanged }
        if renamex_np(from.path, backup.path, UInt32(RENAME_EXCL)) == 0 {
            try sync(backup.deletingLastPathComponent())
            try sync(from.deletingLastPathComponent())
            return
        }
        let failure = errno
        guard failure == EXDEV else { throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO) }
        try installCopy(from, at: backup, expected: expected, durable: true)
        guard try SkillTidyPathState.inspect(from) == expected else { throw SkillResolutionError.contentChanged }
        // Move the original out of the live pathname before recursively
        // deleting it. An interruption cannot leave half a live skill.
        let parent = from.deletingLastPathComponent()
        let retired = parent.appendingPathComponent(".skill-tidy-retired-\(UUID().uuidString)")
        guard renamex_np(from.path, retired.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try sync(parent)
        try? FileManager.default.removeItem(at: retired)
    }

    func installCopy(_ from: URL, at destination: URL, expected: SkillTidyPathState, durable: Bool = false) throws {
        try SkillFileSystem.validateDirectoryAncestors(from, homeDirectory: homeDirectory)
        let parent = destination.deletingLastPathComponent()
        try SkillFileSystem.validateExistingDirectoryAncestors(destination, homeDirectory: homeDirectory)
        try SkillFileSystem.ensureDirectory(parent, stopAt: home)
        try SkillFileSystem.validateDirectoryAncestors(destination, homeDirectory: homeDirectory)
        let staging = parent.appendingPathComponent(".skill-tidy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: from, to: staging)
        guard try SkillTidyPathState.inspect(staging) == expected else { throw SkillResolutionError.contentChanged }
        if durable { try syncTree(staging) }
        guard renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try sync(parent)
    }

    /// Never follow a link when removing a path the journal created.
    func remove(_ url: URL, expected: SkillTidyPathState) throws {
        try SkillFileSystem.validateDirectoryAncestors(url, homeDirectory: homeDirectory)
        guard try SkillTidyPathState.inspect(url) == expected else { throw SkillResolutionError.contentChanged }
        try FileManager.default.removeItem(at: url)
        try sync(url.deletingLastPathComponent())
    }

    func sync(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func syncTree(_ url: URL) throws {
        switch SkillFileSystem.kind(of: url) {
        case .directory:
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path) {
                try syncTree(url.appendingPathComponent(name))
            }
            try sync(url)
        case .regularFile: try sync(url)
        default: break
        }
    }
}

struct SkillTidyDecisions: Sendable {
    let homeDirectory: String

    var url: URL {
        VibeBarLocalStore.baseDirectory(homeDirectory: homeDirectory).appendingPathComponent("skill_tidy_keep_both.json")
    }

    private static let maxBytes = 4 * 1024 * 1024

    /// Plans and polling must not quarantine a file as a side effect of reading.
    func read() -> Set<SkillTidyKeepBoth> {
        (try? snapshot()) ?? []
    }

    func snapshot() throws -> Set<SkillTidyKeepBoth> {
        try validatePaths()
        switch SkillFileSystem.presence(of: url) {
        case .absent: return []
        case .present(.regularFile):
            let backup = LastGoodStateFile(url: url, maxBytes: Self.maxBytes).backupURL
            if let values = decodeFile(url) ?? decodeFile(backup) { return values }
        default: break
        }
        throw SkillTidyFailure.unavailable
    }

    func set(_ decision: SkillTidyKeepBoth, present: Bool) throws {
        try validatePaths()
        var file = LastGoodStateFile(url: url, maxBytes: Self.maxBytes)
        let state = file.read(Self.decode)
        guard !state.isUnreadable else { throw SkillTidyFailure.unavailable }
        var values = state.value ?? []
        if present {
            guard !values.contains(decision) else { return }
            // Keep prior hash pairs so undoing this choice does not forget
            // an older choice which is still reversible by another batch.
            values.insert(decision)
        } else {
            guard values.remove(decision) != nil else { return }
        }
        try SkillFileSystem.ensureDirectory(url.deletingLastPathComponent(), stopAt: URL(fileURLWithPath: homeDirectory), permissions: 0o700)
        let data = try JSONEncoder().encode(values)
        guard data.count <= Self.maxBytes else { throw SkillTidyFailure.unavailable }
        try file.write(data) { (try? Self.decode($0)) != nil }
    }

    private func validatePaths() throws {
        let backup = LastGoodStateFile(url: url, maxBytes: Self.maxBytes).backupURL
        try SkillFileSystem.validateExistingDirectoryAncestors(url, homeDirectory: homeDirectory)
        guard [url, backup].allSatisfy({ [.missing, .regularFile].contains(SkillFileSystem.kind(of: $0)) }) else {
            throw SkillTidyFailure.unavailable
        }
    }

    private func decodeFile(_ url: URL) -> Set<SkillTidyKeepBoth>? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
              size.intValue <= Self.maxBytes,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? Self.decode(data)
    }

    private static func decode(_ data: Data) throws -> Set<SkillTidyKeepBoth> {
        try JSONDecoder().decode(Set<SkillTidyKeepBoth>.self, from: data)
    }
}

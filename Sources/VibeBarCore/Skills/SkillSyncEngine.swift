import Foundation

/// lstat-level classification of a path. Everything in the skills layer
/// inspects the filesystem through this instead of `fileExists`, because the
/// whole feature turns on telling a symlink apart from the directory it points
/// at — and on never following one while deleting.
enum SkillFileKind: Equatable {
    case missing
    case symlink
    case directory
    case regularFile
    case other
}

enum SkillFileSystem {
    /// Whether a path definitely does not exist, as opposed to failing to
    /// answer. `kind(of:)` folds every failed `lstat` into `.missing` — the
    /// meaning it always had, and the right one for "is there something in
    /// the way" checks — but a decision that *drops* state because a folder
    /// is gone must not be made on a permission error or an I/O failure.
    enum Presence: Equatable {
        case present(SkillFileKind)
        /// `ENOENT`, or `ENOTDIR` on a parent: nothing is there.
        case absent
        /// Any other failure (`EACCES`, `EIO`, `ELOOP`, `ENAMETOOLONG`…):
        /// something may be there, but it cannot be read.
        case unreadable(Int32)
    }

    static func presence(of url: URL) -> Presence {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            let code = errno
            return code == ENOENT || code == ENOTDIR ? .absent : .unreadable(code)
        }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: return .present(.symlink)
        case S_IFDIR: return .present(.directory)
        case S_IFREG: return .present(.regularFile)
        default: return .present(.other)
        }
    }

    /// One `lstat`, never following a link. `FileManager.attributesOfItem`
    /// answered the same question by building a whole attribute dictionary
    /// (and an `NSError` for every missing path); the two-second Skills
    /// reload asks it for every recorded projection of every skill, which
    /// made it the largest single cost of the poll.
    static func kind(of url: URL) -> SkillFileKind {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return .missing }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: return .symlink
        case S_IFDIR: return .directory
        case S_IFREG: return .regularFile
        default: return .other
        }
    }

    /// Mutation paths may not escape through a symlinked ancestor, even
    /// when their lexical spelling is inside the allowlist.
    static func validateDirectoryAncestors(_ url: URL, homeDirectory: String) throws {
        try walkAncestors(of: url, homeDirectory: homeDirectory) { kind(of: $0) == .directory }
    }

    /// Checks all existing ancestors, allowing genuinely missing folders
    /// that a later scoped operation may create.
    static func validateExistingDirectoryAncestors(_ url: URL, homeDirectory: String) throws {
        try walkAncestors(of: url, homeDirectory: homeDirectory) {
            switch presence(of: $0) {
            case .absent, .present(.directory): true
            default: false
            }
        }
    }

    /// Every directory strictly between `url` and the home directory.
    ///
    /// Each step is standardized again: `standardizedFileURL` drops a leading
    /// `/private` only from a path that exists, so a missing leaf and its
    /// existing home can spell one location two ways. Comparing the two
    /// spellings would walk past the home, reach `/`, and never stop.
    private static func walkAncestors(
        of url: URL, homeDirectory: String, accepts: (URL) -> Bool
    ) throws {
        let home = URL(fileURLWithPath: homeDirectory).standardizedFileURL
        var parent = url.standardizedFileURL.deletingLastPathComponent().standardizedFileURL
        while parent.path != home.path {
            guard SkillAppCatalog.isPath(parent, under: home), accepts(parent) else {
                throw SkillError.writeOutsideAllowedRoots(url.path)
            }
            parent = parent.deletingLastPathComponent().standardizedFileURL
        }
    }

    /// Creates `url` and any missing ancestors up to (but never above) `root`,
    /// one component at a time. `withIntermediateDirectories: true` would do
    /// the same thing in one call, but walking the chain explicitly keeps the
    /// creation provably confined to the terminal path — AntiGravity's
    /// `~/.gemini/config/skills` is created without the code ever being in a
    /// position to touch a sibling of `config/`.
    static func ensureDirectory(_ url: URL, stopAt root: URL, permissions: Int = 0o755) throws {
        switch kind(of: url) {
        case .directory: return
        case .missing: break
        default: throw SkillError.destinationExists(url.path)
        }
        let parent = url.deletingLastPathComponent()
        guard
            SkillAppCatalog.isPath(url, under: root),
            parent.standardizedFileURL.path != url.standardizedFileURL.path
        else {
            throw SkillError.writeOutsideAllowedRoots(url.path)
        }
        try ensureDirectory(parent, stopAt: root, permissions: permissions)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try FileManager.default.setAttributes(
            [.posixPermissions: permissions],
            ofItemAtPath: url.path
        )
    }

    /// Recursive copy that swaps `destination` in as a unit: the tree is built
    /// in a hidden sibling first and only then renamed into place, so an
    /// interrupted copy can never leave a half-written skill where an agent
    /// CLI would read it.
    ///
    /// `destination` must be missing or a real directory — callers unlink a
    /// symlink first, since replacing through one would write to its target.
    static func replaceDirectory(at destination: URL, withCopyOf source: URL) throws {
        let fm = FileManager.default
        let staging = destination
            .deletingLastPathComponent()
            .appendingPathComponent(
                ".\(destination.lastPathComponent).tmp-\(getpid())-\(UInt32.random(in: 0...UInt32.max))"
            )
        try? fm.removeItem(at: staging)
        defer { try? fm.removeItem(at: staging) }
        try fm.copyItem(at: source, to: staging)
        if kind(of: destination) == .missing {
            try fm.moveItem(at: staging, to: destination)
            return
        }
        do {
            _ = try fm.replaceItemAt(destination, withItemAt: staging)
        } catch {
            try fm.removeItem(at: destination)
            try fm.moveItem(at: staging, to: destination)
        }
    }

    /// Resolves a symlink's recorded target lexically — relative targets
    /// against the link's own directory, `..` collapsed in the string. It
    /// deliberately does not resolve intermediate symlinks or require the
    /// target to exist: a dangling link still reports where it meant to point.
    static func lexicalSymlinkTarget(of link: URL) -> URL? {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else {
            return nil
        }
        return lexicalSymlinkTarget(target, relativeTo: link)
    }

    static func lexicalSymlinkTarget(_ target: String, relativeTo link: URL) -> URL? {
        guard !target.isEmpty, !target.utf8.contains(0) else { return nil }
        return URL(fileURLWithPath: target, relativeTo: link.deletingLastPathComponent())
            .absoluteURL
            .standardizedFileURL
    }
}

/// Projects skills from the SSOT (`~/.agents/skills`) into each agent CLI's
/// skills directory, and takes them back out again.
///
/// Two invariants hold for every mutation:
/// 1. the skill name passed `SkillPathValidator`, and the resolved path sits
///    under `SkillAppCatalog.allowedWriteRoots`;
/// 2. deletion never follows a symlink, and never removes anything the user
///    could have authored — a foreign directory, or a copy whose content has
///    drifted from the hash recorded when Vibe Bar wrote it.
public struct SkillSyncEngine: Sendable {
    public let homeDirectory: String

    public init(homeDirectory: String = RealHomeDirectory.path) {
        self.homeDirectory = homeDirectory
    }

    public func sourceDirectory(for skillDirectoryName: String) -> URL {
        SkillAppCatalog.ssotDirectory(homeDirectory: homeDirectory)
            .appendingPathComponent(skillDirectoryName, isDirectory: true)
    }

    public func destination(for skillDirectoryName: String, app: SkillAppTarget) -> URL {
        SkillAppCatalog.skillsDirectory(for: app, homeDirectory: homeDirectory)
            .appendingPathComponent(skillDirectoryName, isDirectory: true)
    }

    /// Materializes `skillDirectoryName` into `app` and reports what it did.
    ///
    /// `recorded` is the materialization already stored for this pair, if any.
    /// It only matters when `.symlink` is forced over an existing real
    /// directory: that directory is replaceable when its hash still matches
    /// the copy Vibe Bar made (recorded hash, or a byte-identical copy of the
    /// current SSOT content). Anything else is user data and throws
    /// `directoryConflict`.
    ///
    /// `linkReceipt` is set for an adopted linked skill. Its shared entry is a
    /// symlink, which is only accepted while the receipt still matches it,
    /// and only ever projected as another symlink to the shared path — never
    /// copied, so the linked folder is not read to make the projection.
    /// A real directory at a linked skill's destination is always a conflict
    /// here; `SkillsService` moves a retired copy Vibe Bar made aside first
    /// (`stashRetiredCopy`), so it can put it back if the toggle fails.
    @discardableResult
    public func materialize(
        skillDirectoryName: String,
        into app: SkillAppTarget,
        method: SkillSyncMethod,
        recorded: SkillMaterialization? = nil,
        linkReceipt: SkillLinkReceipt? = nil
    ) throws -> SkillMaterialization {
        guard app.supportsProjection else { throw SkillError.projectionUnsupported(app) }
        try SkillPathValidator.validate(directoryName: skillDirectoryName)
        let source = sourceDirectory(for: skillDirectoryName)
        switch SkillFileSystem.kind(of: source) {
        case .directory:
            // The row says linked, but the link was replaced by a folder
            // nobody vouched for.
            guard linkReceipt == nil else { throw SkillError.linkReceiptMismatch(skillDirectoryName) }
        case .symlink:
            guard let linkReceipt else { throw SkillError.sourceNotADirectory(skillDirectoryName) }
            return try materializeLinked(
                skillDirectoryName: skillDirectoryName,
                source: source,
                into: app,
                method: method,
                receipt: linkReceipt
            )
        case .missing: throw SkillError.sourceDirectoryMissing(skillDirectoryName)
        default: throw SkillError.sourceNotADirectory(skillDirectoryName)
        }
        guard
            FileManager.default.fileExists(atPath: source.appendingPathComponent("SKILL.md").path)
        else {
            throw SkillError.missingSkillMD(skillDirectoryName)
        }

        let appDirectory = SkillAppCatalog.skillsDirectory(for: app, homeDirectory: homeDirectory)
        let destination = destination(for: skillDirectoryName, app: app)
        guard SkillAppCatalog.isWriteAllowed(destination, homeDirectory: homeDirectory) else {
            throw SkillError.writeOutsideAllowedRoots(destination.path)
        }
        try SkillFileSystem.ensureDirectory(appDirectory, stopAt: homeURL)

        let fm = FileManager.default
        let existing = SkillFileSystem.kind(of: destination)
        switch method {
        case .auto:
            switch existing {
            case .missing:
                do {
                    return try link(source: source, destination: destination)
                } catch {
                    return try copy(source: source, destination: destination)
                }
            case .symlink:
                try fm.removeItem(at: destination)
                return try link(source: source, destination: destination)
            case .directory:
                guard try isVibeBarCopy(destination: destination, source: source, recorded: recorded) else {
                    throw SkillError.directoryConflict(skillDirectoryName)
                }
                return try copy(source: source, destination: destination)
            default:
                throw SkillError.directoryConflict(skillDirectoryName)
            }

        case .symlink:
            switch existing {
            case .missing:
                break
            case .symlink:
                try fm.removeItem(at: destination)
            case .directory:
                guard try isVibeBarCopy(destination: destination, source: source, recorded: recorded) else {
                    throw SkillError.directoryConflict(skillDirectoryName)
                }
                try fm.removeItem(at: destination)
            default:
                throw SkillError.directoryConflict(skillDirectoryName)
            }
            return try link(source: source, destination: destination)

        case .copy:
            switch existing {
            case .missing:
                break
            case .directory:
                guard try isVibeBarCopy(destination: destination, source: source, recorded: recorded) else {
                    throw SkillError.directoryConflict(skillDirectoryName)
                }
            case .symlink:
                try fm.removeItem(at: destination)
            default:
                throw SkillError.directoryConflict(skillDirectoryName)
            }
            return try copy(source: source, destination: destination)
        }
    }

    /// Removes `skillDirectoryName` from `app`, and reports whether anything
    /// was actually removed. `false` means the entry was left alone on
    /// purpose: it is a foreign directory, a link pointing outside the SSOT,
    /// or a copy the user has since edited.
    @discardableResult
    public func unmaterialize(
        skillDirectoryName: String,
        from app: SkillAppTarget,
        recorded: SkillMaterialization?
    ) throws -> Bool {
        // Nothing of Vibe Bar's can be in a folder it never writes.
        guard app.supportsProjection else { return true }
        try SkillPathValidator.validate(directoryName: skillDirectoryName)
        let destination = destination(for: skillDirectoryName, app: app)
        guard SkillAppCatalog.isWriteAllowed(destination, homeDirectory: homeDirectory) else {
            throw SkillError.writeOutsideAllowedRoots(destination.path)
        }

        switch SkillFileSystem.kind(of: destination) {
        case .missing:
            return true
        case .symlink:
            guard
                let resolved = SkillFileSystem.lexicalSymlinkTarget(of: destination),
                SkillAppCatalog.isPath(resolved, under: SkillAppCatalog.ssotDirectory(homeDirectory: homeDirectory))
            else { return false }
            try FileManager.default.removeItem(at: destination)
            return true
        case .directory:
            guard
                recorded?.method == .copy,
                let expected = recorded?.contentHashAtCopy,
                let current = try? SkillDirectoryHasher.hash(directory: destination),
                current == expected
            else { return false }
            try FileManager.default.removeItem(at: destination)
            return true
        case .regularFile, .other:
            return false
        }
    }

    /// lstat-only inspection used by import: reports an existing symlink into
    /// the SSOT as an already-materialized skill Vibe Bar can adopt as-is. A
    /// real directory returns `nil` — it is foreign until the user says
    /// otherwise.
    public func adoptionState(skillDirectoryName: String, app: SkillAppTarget) -> SkillMaterialization? {
        guard app.supportsProjection, SkillPathValidator.isValid(skillDirectoryName) else { return nil }
        let destination = destination(for: skillDirectoryName, app: app)
        guard SkillFileSystem.kind(of: destination) == .symlink else { return nil }
        guard let resolved = SkillFileSystem.lexicalSymlinkTarget(of: destination) else { return nil }
        let source = sourceDirectory(for: skillDirectoryName).standardizedFileURL
        guard resolved.path == source.path else { return nil }
        return SkillMaterialization(method: .symlink, adopted: true)
    }

    /// Re-reads one recorded projection from disk without changing it.
    ///
    /// The registry is only the last state Vibe Bar wrote. A user or another
    /// installer can remove or replace an app-side entry while the Workbench
    /// is open, so the UI must not treat that cached record as proof that the
    /// skill is still enabled. Symlinks must still point to this skill's SSOT
    /// directory; copies must still be real skill directories. Foreign links,
    /// replaced directories, regular files, and missing entries are all stale.
    ///
    /// For a linked skill (`linkReceipt` set) the shared entry is itself a
    /// symlink; a projection pointing at it is live while the receipt still
    /// matches that link.
    public func liveMaterialization(
        skillDirectoryName: String,
        app: SkillAppTarget,
        recorded: SkillMaterialization,
        currentCopyHash: String? = nil,
        linkReceipt: SkillLinkReceipt? = nil
    ) -> SkillMaterialization? {
        guard app.supportsProjection, SkillPathValidator.isValid(skillDirectoryName) else { return nil }
        let destination = destination(for: skillDirectoryName, app: app)
        switch SkillFileSystem.kind(of: destination) {
        case .symlink:
            let source = sourceDirectory(for: skillDirectoryName).standardizedFileURL
            let sourceIsLive: Bool
            if let linkReceipt {
                sourceIsLive = SkillLinkInspector.check(
                    linkReceipt,
                    directoryName: skillDirectoryName,
                    homeDirectory: homeDirectory
                ) == .matches
            } else {
                sourceIsLive = SkillFileSystem.kind(of: source) == .directory
                    && FileManager.default.fileExists(atPath: source.appendingPathComponent("SKILL.md").path)
            }
            guard
                let resolved = SkillFileSystem.lexicalSymlinkTarget(of: destination),
                resolved.path == source.path,
                sourceIsLive
            else { return nil }
            return SkillMaterialization(method: .symlink, adopted: recorded.adopted)
        case .directory:
            guard
                recorded.method == .copy,
                let recordedHash = recorded.contentHashAtCopy,
                let currentHash = currentCopyHash
                    ?? (try? SkillDirectoryHasher.hash(directory: destination)),
                currentHash == recordedHash
            else { return nil }
            return recorded
        case .missing, .regularFile, .other:
            return nil
        }
    }

    // MARK: - Internals

    var homeURL: URL { URL(fileURLWithPath: homeDirectory, isDirectory: true) }

    /// A linked skill's projection: a symlink to the shared path, made only
    /// while the receipt matches. An existing real directory at the
    /// destination is a conflict outright — deciding whether it is a copy of
    /// the source would mean hashing the linked folder.
    private func materializeLinked(
        skillDirectoryName: String,
        source: URL,
        into app: SkillAppTarget,
        method: SkillSyncMethod,
        receipt: SkillLinkReceipt
    ) throws -> SkillMaterialization {
        guard SkillLinkInspector.check(receipt, directoryName: skillDirectoryName, homeDirectory: homeDirectory) == .matches else {
            throw SkillError.linkReceiptMismatch(skillDirectoryName)
        }
        guard method != .copy else { throw SkillError.linkedSkillUnsupported(skillDirectoryName) }
        let appDirectory = SkillAppCatalog.skillsDirectory(for: app, homeDirectory: homeDirectory)
        let destination = destination(for: skillDirectoryName, app: app)
        guard SkillAppCatalog.isWriteAllowed(destination, homeDirectory: homeDirectory) else {
            throw SkillError.writeOutsideAllowedRoots(destination.path)
        }
        try SkillFileSystem.ensureDirectory(appDirectory, stopAt: homeURL)
        switch SkillFileSystem.kind(of: destination) {
        case .missing:
            break
        case .symlink:
            try FileManager.default.removeItem(at: destination)
        case .directory, .regularFile, .other:
            throw SkillError.directoryConflict(skillDirectoryName)
        }
        return try link(source: source, destination: destination)
    }

    /// The tidy journal already evacuated the original. The creation itself
    /// is exclusive, so a new arrival cannot be replaced between checks.
    func materializeNewSymlink(skillDirectoryName: String, into app: SkillAppTarget) throws {
        try SkillPathValidator.validate(directoryName: skillDirectoryName)
        guard app.supportsProjection else { throw SkillError.projectionUnsupported(app) }
        let source = sourceDirectory(for: skillDirectoryName)
        let destination = destination(for: skillDirectoryName, app: app)
        guard SkillAppCatalog.isWriteAllowed(destination, homeDirectory: homeDirectory),
              SkillFileSystem.kind(of: source) == .directory,
              SkillFileSystem.kind(of: source.appendingPathComponent("SKILL.md")) == .regularFile else {
            throw SkillResolutionError.contentChanged
        }
        try SkillFileSystem.validateDirectoryAncestors(source, homeDirectory: homeDirectory)
        try SkillFileSystem.validateDirectoryAncestors(destination, homeDirectory: homeDirectory)
        _ = try link(source: source, destination: destination)
    }

    private func link(source: URL, destination: URL) throws -> SkillMaterialization {
        try FileManager.default.createSymbolicLink(
            at: destination,
            withDestinationURL: source.standardizedFileURL
        )
        return SkillMaterialization(method: .symlink)
    }

    private func copy(source: URL, destination: URL) throws -> SkillMaterialization {
        try SkillFileSystem.replaceDirectory(at: destination, withCopyOf: source)
        let hash = try SkillDirectoryHasher.hash(directory: destination)
        return SkillMaterialization(method: .copy, contentHashAtCopy: hash)
    }

    private func isVibeBarCopy(
        destination: URL,
        source: URL,
        recorded: SkillMaterialization?
    ) throws -> Bool {
        let current = try SkillDirectoryHasher.hash(directory: destination)
        if recorded?.method == .copy, let recordedHash = recorded?.contentHashAtCopy {
            if recordedHash == current { return true }
        }
        return current == (try SkillDirectoryHasher.hash(directory: source))
    }
}

import Foundation

/// The installed list plus the harness built-ins that have no shared
/// counterpart — the two things the Skills page lists, taken from one scan.
public struct SkillsInventory: Sendable, Hashable {
    public let installed: [Skill]
    /// `.builtIn` copies whose name and directory match no installed skill,
    /// sorted by name. Built-ins that do match are in that skill's
    /// `otherCopies` instead, so nothing is listed twice.
    public let builtIns: [SkillCopy]
    /// Present on disk but not owned by the registry, plus adopted links
    /// whose receipt no longer matches; listing is read-only.
    public let discoveredShared: [SharedSkillDiscovery]

    public init(installed: [Skill], builtIns: [SkillCopy], discoveredShared: [SharedSkillDiscovery] = []) {
        self.installed = installed
        self.builtIns = builtIns
        self.discoveredShared = discoveredShared
    }
}

/// Inventories skill copies and commits shared content. Copy resolution
/// actions in SkillsService+Resolution reuse the same commit path.
extension SkillsService {
    public func installedSkills() async -> [Skill] {
        await inventory().installed
    }

    /// Harness built-ins with no installed counterpart.
    public func builtInSkills() async -> [SkillCopy] {
        await inventory().builtIns
    }

    /// One pass for the page's reload: the reconciled registry with copies
    /// attached, plus the standalone built-ins.
    public func inventory() async -> SkillsInventory {
        let inventory = attachCopies(to: await reconciledInstalledSkills()).inventory
        // A registry record cannot vouch for ownership after another tool
        // replaces its shared directory with an external link. Keep the
        // record intact, but expose that live entry through the read-only row
        // until the user adopts the link. An adopted link stays managed while
        // its receipt matches; a changed one drops back to the read-only list
        // until it is re-confirmed or unlinked.
        var managed: [Skill] = []
        var registrations: [String: SharedSkillDiscovery.Registration] = [:]
        var vanishedLinks: [SharedSkillDiscovery] = []
        for skill in inventory.installed {
            if skill.isLinked {
                switch skill.linkCheck ?? .mismatch(.unavailable) {
                case .matches:
                    managed.append(skill)
                case .mismatch(.missing):
                    vanishedLinks.append(sharedDiscoveryScanner.missingEntry(for: skill))
                case let .mismatch(reason):
                    registrations[skill.directory.lowercased()] = .receiptMismatch(skill.id, reason)
                }
            } else if SkillFileSystem.kind(of: ssotDirectory(for: skill.directory)) == .symlink {
                registrations[skill.directory.lowercased()] = .ownedRecord(skill.id)
            } else {
                managed.append(skill)
            }
        }
        var discovered = sharedDiscoveryScanner.scan(excludingDirectories: Set(managed.map(\.directory)))
        for index in discovered.indices {
            if let registration = registrations[discovered[index].directoryName.lowercased()] {
                discovered[index].registration = registration
            }
        }
        if !vanishedLinks.isEmpty {
            discovered.append(contentsOf: vanishedLinks)
            discovered.sort { $0.directoryName < $1.directoryName }
        }
        let candidates = discovered.filter { $0.state == .ready }.map {
            Skill(id: .local(directory: $0.directoryName), name: $0.name, directory: $0.directoryName, installedAt: .distantPast)
        }
        let native: [SkillAppTarget: [String: SkillHarnessConfigManager.NativeState]] = [
            .codex: harnessConfig.codexStates(for: candidates), .claude: harnessConfig.claudeStates(for: candidates),
            .gemini: harnessConfig.geminiStates(for: candidates), .grok: harnessConfig.grokStates(for: candidates),
            .muse: harnessConfig.museStates(for: candidates), .mistralVibe: harnessConfig.mistralVibeStates(for: candidates)
        ]
        for index in discovered.indices where discovered[index].state == .ready {
            let entry = discovered[index]
            for app in SkillAppTarget.managedHarnesses {
                let projection = SkillAppCatalog.skillsDirectory(for: app, homeDirectory: homeDirectory).appendingPathComponent(entry.directoryName)
                let pointsHere = SkillFileSystem.kind(of: projection) == .symlink
                    && projection.resolvingSymlinksInPath().standardizedFileURL.path == entry.resolvedURL?.path
                guard app.discoversSharedSkillRoot || pointsHere else { continue }
                if pointsHere { discovered[index].projectedTo.insert(app) }
                switch native[app]?[entry.directoryName] ?? .enabled {
                case .enabled: discovered[index].agents[app] = .available
                case .disabled: discovered[index].agents[app] = .disabled
                case .unknown: discovered[index].agents[app] = .unknown
                }
            }
        }
        return .init(installed: managed, builtIns: inventory.builtIns, discoveredShared: discovered)
    }

    public func previewSharedSkill(_ entry: SharedSkillDiscovery) throws -> String {
        try sharedDiscoveryScanner.preview(entry)
    }

    /// Every copy on the Mac, shared ones included, keyed by lower-cased
    /// frontmatter name (directory name when there is none). Copies attached
    /// to an installed skill carry their comparison flags and hashes; the
    /// shared copy leads its group.
    public func skillCopies() async -> [String: [SkillCopy]] {
        let (inventory, scanned) = attachCopies(to: await reconciledInstalledSkills())
        var byPath: [String: SkillCopy] = [:]
        for copy in scanned { byPath[copy.id] = copy }
        for skill in inventory.installed {
            for copy in skill.otherCopies { byPath[copy.id] = copy }
            if let shared = skill.sharedCopy
                ?? copyScanner.sharedCopy(directoryName: skill.directory, allowingLink: skill.linkCheck == .matches) {
                byPath[shared.id] = shared
            }
        }
        var groups: [String: [SkillCopy]] = [:]
        for copy in byPath.values { groups[copy.groupKey, default: []].append(copy) }
        return groups.mapValues { $0.sorted(by: Self.copyOrder) }
    }

    /// Replaces the shared copy of `id` with `copy`'s content.
    ///
    /// Same shape as `update(_:)`: backup first, then the SSOT swap, then a
    /// fresh hash, then every Vibe Bar-managed `.copy` projection re-copied so
    /// harnesses that do not follow links see the new content too. Symlinked
    /// harnesses see it at once.
    ///
    /// `copy` is only trusted as a *name*: its URL must be exactly the
    /// directory the scanner would report at that location, so a stale or
    /// forged value cannot point the copy at an arbitrary path.
    @discardableResult
    public func replaceSharedCopy(_ id: SkillID, with copy: SkillCopy) async throws -> Skill {
        guard let existing = await store.skill(with: id) else { throw SkillError.notInstalled(id) }
        // A linked skill's shared entry is a link to a folder Vibe Bar does
        // not own; replacing "its content" would write into that folder.
        guard !existing.isLinked else { throw SkillError.linkedSkillUnsupported(existing.directory) }
        guard SkillFileSystem.kind(of: ssotDirectory(for: existing.directory)) == .directory else {
            throw SkillError.sourceNotADirectory(existing.directory)
        }
        let source = try validatedCopySource(copy)
        if let expected = copy.contentHash, try SkillDirectoryHasher.hash(directory: source) != expected {
            throw SkillResolutionError.contentChanged
        }
        return try await commitSharedContent(existing, from: source)
    }

    /// Commits an already assembled tree through the same backup, metadata,
    /// projection and registry path as a whole-copy replacement.
    func commitSharedContent(_ existing: Skill, from source: URL) async throws -> Skill {
        let shared = ssotDirectory(for: existing.directory)
        guard !existing.isLinked, SkillFileSystem.kind(of: shared) == .directory else {
            throw SkillError.linkedSkillUnsupported(existing.directory)
        }
        try SkillFileSystem.validateDirectoryAncestors(shared, homeDirectory: homeDirectory)
        // Refuse a drifted managed projection before changing shared content.
        // It can first be resolved through the explicit overwrite action.
        for (app, recorded) in existing.apps where app.supportsProjection && recorded.method == .copy {
            let destination = engine.destination(for: existing.directory, app: app)
            try SkillFileSystem.validateDirectoryAncestors(destination, homeDirectory: homeDirectory)
            guard engine.liveMaterialization(skillDirectoryName: existing.directory, app: app, recorded: recorded) != nil else {
                throw SkillError.directoryConflict(existing.directory)
            }
        }
        guard SkillFileSystem.kind(of: source.appendingPathComponent("SKILL.md")) == .regularFile else {
            throw SkillError.missingSkillMD(existing.directory)
        }
        var skill = try Self.sharedContentRecord(existing, directoryName: existing.directory, from: source)

        try backups.createBackup(of: existing.directory, skill: existing)

        let destination = ssotDirectory(for: existing.directory)
        guard SkillAppCatalog.isWriteAllowed(destination, homeDirectory: homeDirectory) else {
            throw SkillError.writeOutsideAllowedRoots(destination.path)
        }
        try SkillFileSystem.replaceDirectory(at: destination, withCopyOf: source)

        skill.contentHash = try SkillDirectoryHasher.hash(directory: destination)
        for (app, materialization) in existing.apps
        where app.supportsProjection && materialization.method == .copy {
            skill.apps[app] = try engine.materialize(
                skillDirectoryName: skill.directory,
                into: app,
                method: .copy,
                recorded: materialization
            )
        }
        try await store.upsert(skill)
        return skill
    }

    /// Both the normal shared commit and the tidy transaction validate the
    /// same frontmatter and preserve the same registry identity.
    nonisolated static func sharedContentRecord(
        _ existing: Skill?, directoryName: String, from source: URL, legacyHash: String? = nil
    ) throws -> Skill {
        let file = source.appendingPathComponent("SKILL.md")
        guard SkillFileSystem.kind(of: file) == .regularFile else { throw SkillError.missingSkillMD(directoryName) }
        let frontmatter = SkillFrontmatterParser.parse(contentsOf: file)
        let name = frontmatter.name ?? directoryName
        let hash = try legacyHash ?? SkillDirectoryHasher.hash(directory: source)
        if var existing {
            guard existing.name == name else { throw SkillError.directoryConflict(name) }
            existing.description = frontmatter.description
            existing.contentHash = hash
            existing.updatedAt = Date()
            return existing
        }
        return Skill(
            id: .local(directory: directoryName), name: name, description: frontmatter.description,
            directory: directoryName, installedAt: Date(), contentHash: hash
        )
    }

    /// Installs a built-in (or any scanned copy) into the shared library
    /// under its own directory name, with no harness enabled — exactly what
    /// installing a local folder does.
    @discardableResult
    public func copyToShared(_ copy: SkillCopy) async throws -> Skill {
        let source = try validatedCopySource(copy)
        return try await installLocal(from: source, name: copy.directoryName)
    }

    // MARK: - Versions and differences (read-only)

    /// Every version of `skill` the copies sheet lists, read straight from
    /// disk. `nonisolated` and synchronous on purpose: it hashes trees the
    /// two-second reload never touches (managed copies, backups), so the
    /// caller runs it on a detached task instead of queueing it on the actor
    /// in front of the reload.
    public nonisolated func versionInventory(for skill: Skill) -> SkillVersionInventory {
        SkillVersionScanner.inventory(for: skill, homeDirectory: homeDirectory)
    }

    /// The folders a comparison may read; see `SkillReadScope`.
    public nonisolated var readScope: SkillReadScope {
        SkillReadScope.standard(homeDirectory: homeDirectory)
    }

    // MARK: - Internals

    /// Full-content hashes the copy scanner has computed; lets tests prove
    /// the two-second reload does not rehash an unchanged tree.
    var copyHashComputations: Int { copyScanner.hashComputations }

    /// Scans once and attaches, to each installed skill, every copy that
    /// shares its name or its directory name.
    ///
    /// Only the attached copies — and, for those skills, the shared copy —
    /// are hashed, and the scanner caches each hash until that tree's stamp
    /// changes. Skills with no other copy cost nothing beyond the scan.
    func attachCopies(to skills: [Skill]) -> (inventory: SkillsInventory, scanned: [SkillCopy]) {
        let scanned = copyScanner.scan()
        var byKey: [String: [Int]] = [:]
        for (index, copy) in scanned.enumerated() {
            byKey[copy.groupKey, default: []].append(index)
            let directoryKey = copy.directoryName.lowercased()
            if directoryKey != copy.groupKey { byKey[directoryKey, default: []].append(index) }
        }

        let keepBoth = SkillTidyDecisions(homeDirectory: homeDirectory).read()
        var matched: Set<Int> = []
        var installed = skills
        for position in installed.indices {
            var skill = installed[position]
            skill.managedTidyConflictCount = managedTidyConflictCount(skill, keepBoth: keepBoth)
            let candidates = Set(
                (byKey[skill.name.lowercased()] ?? []) + (byKey[skill.directory.lowercased()] ?? [])
            )
            var others: [SkillCopy] = []
            for index in candidates.sorted() {
                let copy = scanned[index]
                // Vibe Bar's own managed copy, still byte-identical to what
                // it wrote (reconciliation drops the record otherwise), is
                // the projection the toggle already shows — not a second copy.
                if case let .appFolder(app) = copy.location,
                   copy.directoryName == skill.directory,
                   skill.apps[app]?.method == .copy {
                    matched.insert(index)
                    continue
                }
                others.append(copy)
                matched.insert(index)
            }
            guard !others.isEmpty else {
                skill.otherCopies = []
                skill.sharedCopy = nil
                installed[position] = skill
                continue
            }
            // A linked skill is listed with its other copies but compared
            // with none of them: its shared side is a folder Vibe Bar does
            // not hash, so there is nothing to hold the copies against.
            if skill.isLinked {
                skill.otherCopies = others
                    .map { copy in
                        var listed = copy
                        if case .appFolder = listed.location {
                            listed.shadowsShared = listed.directoryName == skill.directory
                        }
                        return listed
                    }
                    .sorted(by: Self.copyOrder)
                skill.sharedCopy = skill.linkCheck == .matches
                    ? copyScanner.sharedCopy(directoryName: skill.directory, allowingLink: true)
                    : nil
                installed[position] = skill
                continue
            }
            let hasIndependentCopy = others.contains { !$0.location.isBuiltIn }
            let shared = copyScanner.sharedCopy(directoryName: skill.directory).map {
                copyScanner.withContentHash($0, comparingForTidy: hasIndependentCopy)
            }
            let sharedHash = shared?.contentHash ?? skill.contentHash
            skill.otherCopies = others
                .map { copy in
                    var compared = copyScanner.withContentHash(copy, comparingForTidy: !copy.location.isBuiltIn)
                    compared.sameAsShared = sharedHash != nil && compared.contentHash == sharedHash
                    if case let .appFolder(app) = compared.location {
                        compared.shadowsShared = compared.directoryName == skill.directory
                        if let copyHash = compared.tidyContentHash, let sharedHash = shared?.tidyContentHash {
                            let id = SkillTidyItem.ID(app: app, directoryName: compared.directoryName)
                            compared.requiresTidyResolution = copyHash != sharedHash
                                && !keepBoth.contains(.init(id: id, copyHash: copyHash, sharedHash: sharedHash))
                        }
                    }
                    return compared
                }
                .sorted(by: Self.copyOrder)
            skill.sharedCopy = shared
            installed[position] = skill
        }

        let builtIns = scanned.indices
            .filter { !matched.contains($0) && scanned[$0].location.isBuiltIn }
            .map { scanned[$0] }
            .sorted(by: Self.copyOrder)
        return (SkillsInventory(installed: installed, builtIns: builtIns), scanned)
    }

    /// Re-derives the directory a copy names from the scanner's own roots
    /// and refuses anything else: the shared library itself, a path outside
    /// the roots, a symlink, or a folder without SKILL.md.
    func validatedCopySource(_ copy: SkillCopy) throws -> URL {
        // What an agent loads from its own bundled folder takes no part in
        // sharing: it is shown, never copied into or over the shared library.
        guard !copy.location.isBuiltIn else { throw SkillError.builtInReadOnly(copy.directoryName) }
        guard SkillPathValidator.isValid(copy.directoryName) else {
            throw SkillError.invalidDirectoryName(copy.directoryName)
        }
        let candidate = copy.url.standardizedFileURL.path
        let match = SkillCopyScanner.roots(homeDirectory: homeDirectory)
            .filter { $0.location == copy.location }
            .map { $0.url.appendingPathComponent(copy.directoryName, isDirectory: true) }
            .first { $0.standardizedFileURL.path == candidate }
        guard let source = match else {
            throw SkillError.copyOutsideScannedRoots(copy.directoryName)
        }
        guard SkillFileSystem.kind(of: source) == .directory else {
            throw SkillError.sourceNotADirectory(copy.directoryName)
        }
        guard FileManager.default.fileExists(atPath: source.appendingPathComponent("SKILL.md").path) else {
            throw SkillError.missingSkillMD(copy.directoryName)
        }
        return source
    }

    /// Shared first, then harness folders, then built-ins; within each, the
    /// harness order the toggle row uses, then name, then path.
    static func copyOrder(_ lhs: SkillCopy, _ rhs: SkillCopy) -> Bool {
        let left = (rank(lhs.location), lhs.name.lowercased(), lhs.url.path)
        let right = (rank(rhs.location), rhs.name.lowercased(), rhs.url.path)
        return left < right
    }

    private static func rank(_ location: SkillCopy.Location) -> Int {
        let order = SkillAppTarget.managedHarnesses
        func index(_ app: SkillAppTarget) -> Int { order.firstIndex(of: app) ?? order.count }
        switch location {
        case .shared: return 0
        case let .appFolder(app): return 1 + index(app)
        case let .builtIn(app): return 100 + index(app)
        }
    }
}

/// The header and row visibility use the same disk-derived availability;
/// discovered entries contribute to counts without becoming bulk-write targets.
public struct SkillsInventoryCounts: Equatable, Sendable {
    public let visible: Int
    public let enabled: Int
    public let nativeDisabled: Int
    public let coupled: Int
}

extension SkillsInventory {
    public func counts(for app: SkillAppTarget) -> SkillsInventoryCounts {
        let discoveredAvailable = discoveredShared.filter { $0.agents[app] == .available }
        let enabled = installed.count { $0.isEnabled(for: app) }
            + discoveredAvailable.count { $0.projectedTo.contains(app) }
        let coupled = installed.count { $0.activationState(for: app) == .coupled }
            + (app.discoversSharedSkillRoot ? discoveredAvailable.count { !$0.projectedTo.contains(app) } : 0)
        let visible = installed.count {
            $0.activationState(for: app) == .enabled || $0.activationState(for: app) == .coupled
        } + builtIns.count { $0.location == .builtIn(app) }
            + installed.reduce(0) { $0 + $1.otherCopies.count { $0.location == .builtIn(app) } }
            + discoveredAvailable.count
        let disabled = installed.count { $0.activationState(for: app) == .disabledInHarness }
            + discoveredShared.count { $0.agents[app] == .disabled }
        return .init(visible: visible, enabled: enabled, nativeDisabled: disabled, coupled: coupled)
    }
}

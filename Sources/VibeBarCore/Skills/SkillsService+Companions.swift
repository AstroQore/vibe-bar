import Foundation

/// What `syncCompanionSkills()` did with one bundled companion skill.
public struct CompanionSkillSyncOutcome: Sendable, Hashable {
    public enum Action: String, Sendable, Hashable {
        /// Written into an empty slot of the shared library.
        case installed
        /// A pristine copy (still what Vibe Bar wrote) replaced by the newer
        /// bundled version.
        case updated
        /// A same-name copy Vibe Bar never wrote was backed up, then replaced
        /// by the bundled version (one time).
        case migrated
        /// Already the bundled version.
        case upToDate
        /// Edited since Vibe Bar wrote it: left alone, reported as an update
        /// state for the Skills page to offer.
        case locallyModified
        /// The user uninstalled it from the Skills page.
        case optedOut
        /// Something Vibe Bar does not own holds the name (a link, another
        /// skill, a file): left alone.
        case leftAlone
        case failed
    }

    public let directory: String
    public let action: Action

    public init(directory: String, action: Action) {
        self.directory = directory
        self.action = action
    }
}

/// Companion skills: the skills Vibe Bar ships inside the app
/// (`CompanionSkillCatalog`) and keeps current in `~/.agents/skills/`.
///
/// **Ownership receipt.** Each row Vibe Bar wrote from the bundle carries
/// `Skill.companion`, the hash of the shared copy as written. At launch
/// (`syncCompanionSkills()`):
///
/// - shared copy hash == receipt (pristine) and the bundle moved: replaced
///   silently with the bundled version;
/// - shared copy hash != receipt (edited): never overwritten; reported as
///   `locallyModified` / `locallyModifiedWithUpdate`, and the Skills page's
///   update (`update(_:overwritingLocalChanges:)`) backs it up first;
/// - no receipt yet but the same directory name *and* frontmatter `name`
///   (an adopted row, an unmanaged folder, a GitHub install from an older
///   build): backed up through `SkillBackupManager`, then replaced, one time;
/// - anything else under that name — a link, a different skill, a file — is
///   left alone.
///
/// Writes stay inside the Skills manager's allowlist and go through the same
/// helpers as every other install; native harness switches are never
/// touched, so a skill the user disabled in a harness stays disabled. No
/// path is read, backed up or written while one of its folders below the
/// home directory is a link (`hasNoLinkedAncestors`): the allowlist is
/// lexical, and a linked `~/.agents` would carry every write elsewhere.
///
/// **Opt-out.** Uninstalling a companion skill records it before anything
/// moves, waits for a running sync, and wins over every row state: the
/// sync never reinstalls or updates it, and only an explicit user install
/// or update ends the opt-out.
extension SkillsService {
    /// The companion skills this build ships.
    func bundledCompanionSkills() -> [BundledCompanionSkill] {
        if let companionSkillsCache { return companionSkillsCache }
        let found = CompanionSkillCatalog.bundled()
        companionSkillsCache = found
        return found
    }

    /// Installs or updates every bundled companion skill. Cheap when nothing
    /// changed: two small directory hashes per skill and one registry read.
    /// Never throws; a failure is logged and reported for that skill only.
    /// A second call while one runs joins it.
    @discardableResult
    public func syncCompanionSkills() async -> [CompanionSkillSyncOutcome] {
        if let running = companionSyncTask { return await running.value }
        let task = Task { await self.runCompanionSync() }
        companionSyncTask = task
        let outcomes = await task.value
        if companionSyncTask == task { companionSyncTask = nil }
        return outcomes
    }

    private func runCompanionSync() async -> [CompanionSkillSyncOutcome] {
        var outcomes: [CompanionSkillSyncOutcome] = []
        var states: [SkillUpdateState] = []
        for bundled in bundledCompanionSkills() {
            do {
                let (action, state) = try await syncCompanionSkill(bundled)
                outcomes.append(CompanionSkillSyncOutcome(directory: bundled.directory, action: action))
                if let state { states.append(state) }
                switch action {
                case .installed, .updated, .migrated:
                    SafeLog.info("Companion skill \(bundled.directory): \(action.rawValue).")
                case .locallyModified, .leftAlone:
                    SafeLog.info("Companion skill \(bundled.directory): \(action.rawValue); not overwritten.")
                case .upToDate, .optedOut, .failed:
                    break
                }
            } catch {
                SafeLog.warn(
                    "Companion skill \(bundled.directory) was not synced: \(SafeLog.sanitize(error.localizedDescription))"
                )
                outcomes.append(CompanionSkillSyncOutcome(directory: bundled.directory, action: .failed))
            }
        }
        publishCompanionStates(states)
        return outcomes
    }

    // MARK: - One skill

    private func syncCompanionSkill(
        _ bundled: BundledCompanionSkill
    ) async throws -> (CompanionSkillSyncOutcome.Action, SkillUpdateState?) {
        let directory = bundled.directory
        try SkillPathValidator.validate(directoryName: directory)
        guard SkillTreeScanner.isSkillDirectory(bundled.source) else {
            throw SkillError.missingSkillMD(directory)
        }
        let bundledHash = try SkillDirectoryHasher.hash(directory: bundled.source)
        let bundledName = Self.frontmatterName(of: bundled.source) ?? directory
        // The user's uninstall wins over every row state: no row, a row left
        // behind by an uninstall that failed part-way, a row whose folder is
        // gone.
        if await isCompanionOptedOut(directory) { return (.optedOut, nil) }
        let ssot = ssotDirectory(for: directory)
        // `~/.agents` or `~/.agents/skills` being a link elsewhere would make
        // every write below land outside the allowlist, which is checked
        // lexically. Nothing is read, backed up or written through one.
        guard Self.hasNoLinkedAncestors(ssot, homeDirectory: homeDirectory) else {
            SafeLog.warn("Companion skill \(directory): the shared skills folder is reached through a link; left alone.")
            return (.leftAlone, nil)
        }
        let kind = SkillFileSystem.kind(of: ssot)
        let row = await store.skill(directory: directory)

        guard let row else {
            switch kind {
            case .missing:
                let skill = try await writeCompanion(bundled, over: nil, bundledName: bundledName, migrating: false)
                return (.installed, companionState(skill, local: skill.companion?.contentHash, remote: bundledHash))
            case .directory:
                // An unmanaged folder: only a copy of this very skill is
                // taken over, and only after it is backed up.
                guard Self.frontmatterName(of: ssot) == bundledName else { return (.leftAlone, nil) }
                let skill = try await writeCompanion(bundled, over: nil, bundledName: bundledName, migrating: true)
                return (.migrated, companionState(skill, local: skill.companion?.contentHash, remote: bundledHash))
            case .symlink, .regularFile, .other:
                // A link (to a checkout, a dotfiles folder, anywhere) is the
                // user's: Vibe Bar never writes through it.
                return (.leftAlone, nil)
            }
        }

        // A linked row, or a row whose shared entry became a link, is never
        // written through.
        guard !row.isLinked, kind == .directory || kind == .missing else { return (.leftAlone, nil) }

        guard let receipt = row.companion else {
            // Vibe Bar never wrote this row's files: migrate a copy of this
            // very skill, once, backed up first.
            guard kind == .directory, Self.frontmatterName(of: ssot) == bundledName else {
                return (.leftAlone, nil)
            }
            let skill = try await writeCompanion(bundled, over: row, bundledName: bundledName, migrating: true)
            return (.migrated, companionState(skill, local: skill.companion?.contentHash, remote: bundledHash))
        }

        guard kind == .directory else {
            // The row is Vibe Bar's and its folder is gone: put it back.
            let skill = try await writeCompanion(bundled, over: row, bundledName: bundledName, migrating: false)
            return (.installed, companionState(skill, local: skill.companion?.contentHash, remote: bundledHash))
        }
        // A full read, never the stamp cache: this decides whether someone's
        // edits are about to be replaced.
        let local = try SkillDirectoryHasher.hash(directory: ssot)
        if local == bundledHash {
            if receipt.contentHash != bundledHash || row.contentHash == nil {
                // The copy already is the bundled version (an edit that
                // matched it, or an earlier write whose receipt was lost):
                // nothing to write, only the receipt to settle.
                var settled = row
                settled.companion = SkillCompanionRecord(contentHash: bundledHash, recordedAt: now())
                if settled.contentHash == nil { settled.contentHash = bundledHash }
                try await store.upsert(settled)
            }
            return (.upToDate, companionState(row, local: local, remote: bundledHash))
        }
        guard local == receipt.contentHash else {
            return (.locallyModified, companionState(row, local: local, remote: bundledHash))
        }
        let skill = try await writeCompanion(bundled, over: row, bundledName: bundledName, migrating: false)
        return (.updated, companionState(skill, local: skill.companion?.contentHash, remote: bundledHash))
    }

    /// The Skills page's update of a companion skill: refuses to replace an
    /// edited copy unless `overwritingLocalChanges`, and backs the copy up
    /// first either way.
    func updateCompanionSkill(_ existing: Skill, overwritingLocalChanges: Bool) async throws -> Skill {
        guard let bundled = bundledCompanionSkills().first(where: { $0.directory == existing.directory }) else {
            throw SkillError.updateSourceMissing(existing.directory)
        }
        guard SkillTreeScanner.isSkillDirectory(bundled.source) else {
            throw SkillError.missingSkillMD(existing.directory)
        }
        let bundledHash = try SkillDirectoryHasher.hash(directory: bundled.source)
        let bundledName = Self.frontmatterName(of: bundled.source) ?? existing.directory
        let ssot = ssotDirectory(for: existing.directory)
        guard Self.hasNoLinkedAncestors(ssot, homeDirectory: homeDirectory) else {
            throw SkillError.writeOutsideAllowedRoots(ssot.path)
        }
        switch SkillFileSystem.kind(of: ssot) {
        case .directory:
            if !overwritingLocalChanges {
                let local = try SkillDirectoryHasher.hash(directory: ssot)
                if local != bundledHash, local != existing.companion?.contentHash {
                    throw SkillError.localChangesWouldBeOverwritten(existing.directory)
                }
            }
        case .missing:
            break
        case .symlink, .regularFile, .other:
            throw SkillError.sourceNotADirectory(existing.directory)
        }
        let skill = try await writeCompanion(
            bundled,
            over: existing,
            bundledName: bundledName,
            migrating: true,
            explicitUserAction: true
        )
        if let state = companionState(skill, local: skill.companion?.contentHash, remote: bundledHash) {
            publishCompanionStates([state])
        }
        return skill
    }

    /// The update-check verdict for a companion row, from local reads only.
    func companionUpdateState(for skill: Skill, bundled: BundledCompanionSkill?, at date: Date) -> SkillUpdateState {
        let local = currentSharedHash(for: skill.directory)
        guard let bundled, let remote = try? SkillDirectoryHasher.hash(directory: bundled.source) else {
            return SkillUpdateState(
                id: skill.id, name: skill.name, localHash: local, remoteHash: nil,
                status: .upstreamRemoved, checkedAt: date
            )
        }
        return companionState(skill, local: local, remote: remote, at: date)
            ?? SkillUpdateState(
                id: skill.id, name: skill.name, localHash: nil, remoteHash: remote,
                status: .unavailable(.localCopyUnreadable), checkedAt: date
            )
    }

    // MARK: - Internals

    /// local == bundled: up to date. local == receipt: only the bundle moved.
    /// receipt == bundled: only the copy moved. Otherwise both did.
    private func companionState(
        _ skill: Skill,
        local: String?,
        remote: String,
        at date: Date? = nil
    ) -> SkillUpdateState? {
        guard let local else { return nil }
        let written = skill.companion?.contentHash
        let status: SkillUpdateStatus
        if local == remote {
            status = .upToDate
        } else if local == written {
            status = .updateAvailable
        } else if written == remote {
            status = .locallyModified
        } else {
            status = .locallyModifiedWithUpdate
        }
        return SkillUpdateState(
            id: skill.id,
            name: skill.name,
            localHash: local,
            remoteHash: remote,
            status: status,
            checkedAt: date ?? now()
        )
    }

    /// Replaces the companion rows' entries in the last check's results, so
    /// the Skills page shows an edited copy's pending update without anyone
    /// pressing Check Updates.
    func publishCompanionStates(_ states: [SkillUpdateState]) {
        guard !states.isEmpty else { return }
        let ids = Set(states.map(\.id))
        var merged = lastUpdateStates.filter { !ids.contains($0.id) }
        merged.append(contentsOf: states)
        merged.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        guard merged != lastUpdateStates else { return }
        lastUpdateStates = merged
        updateCheckRevision &+= 1
    }

    /// Writes the bundled skill into the shared library and records it.
    ///
    /// `migrating`: the shared copy (when there is one) is backed up through
    /// `SkillBackupManager` before it is replaced. The call that first takes
    /// a copy over passes it, and so does the Skills page's update, which
    /// always backs up.
    private func writeCompanion(
        _ bundled: BundledCompanionSkill,
        over existing: Skill?,
        bundledName: String,
        migrating: Bool,
        explicitUserAction: Bool = false
    ) async throws -> Skill {
        let directory = bundled.directory
        let ssotRoot = SkillAppCatalog.ssotDirectory(homeDirectory: homeDirectory)
        let destination = ssotDirectory(for: directory)
        guard
            SkillAppCatalog.isPath(destination, under: ssotRoot),
            SkillAppCatalog.isWriteAllowed(destination, homeDirectory: homeDirectory),
            Self.hasNoLinkedAncestors(destination, homeDirectory: homeDirectory)
        else {
            throw SkillError.writeOutsideAllowedRoots(destination.path)
        }
        // Checked again here, with no suspension before the files move: an
        // uninstall that decided while this sync was waiting wins.
        if !explicitUserAction, pendingCompanionOptOuts.contains(directory) {
            throw SkillError.notInstalled(.local(directory: directory))
        }
        let kind = SkillFileSystem.kind(of: destination)
        guard kind == .directory || kind == .missing else {
            throw SkillError.sourceNotADirectory(directory)
        }

        let date = now()
        var skill = existing ?? Skill(
            id: .local(directory: directory),
            name: bundledName,
            directory: directory,
            installedAt: date
        )
        if migrating, kind == .directory {
            // The record in the backup describes what was there, so a restore
            // brings back that skill, not this one.
            var previous = skill
            if existing == nil {
                previous.name = Self.frontmatterName(of: destination) ?? directory
                previous.contentHash = try? SkillDirectoryHasher.hash(directory: destination)
            }
            try backups.createBackup(of: directory, skill: previous)
        }
        try SkillFileSystem.ensureDirectory(ssotRoot, stopAt: homeURL)
        try SkillFileSystem.replaceDirectory(at: destination, withCopyOf: bundled.source)
        let hash = try SkillDirectoryHasher.hash(directory: destination)

        let frontmatter = SkillFrontmatterParser.parse(contentsOf: destination.appendingPathComponent("SKILL.md"))
        // The bundle is the source now, whatever the row came from: a
        // repository id would send update checks to GitHub for a copy the
        // app replaces.
        skill.id = .local(directory: directory)
        skill.name = frontmatter.name ?? directory
        skill.description = frontmatter.description
        skill.repoBranch = nil
        skill.upstream = nil
        skill.contentHash = hash
        skill.updatedAt = date
        let firstWrite = skill.companion == nil
        skill.companion = SkillCompanionRecord(contentHash: hash, recordedAt: date)

        // Recorded copies are re-copied so every harness sees the new
        // content; links follow on their own. A projection that cannot be
        // refreshed keeps its old record and is logged.
        for (app, materialization) in skill.apps where app.supportsProjection && materialization.method == .copy {
            do {
                try SkillFileSystem.validateDirectoryAncestors(
                    engine.destination(for: directory, app: app),
                    homeDirectory: homeDirectory
                )
                skill.apps[app] = try engine.materialize(
                    skillDirectoryName: directory,
                    into: app,
                    method: .copy,
                    recorded: materialization
                )
            } catch {
                SafeLog.warn("Companion skill \(directory): \(app.rawValue) copy not refreshed.")
            }
        }
        // The write that first creates the receipt is also the one-time
        // take-over of same-name copies a harness folder already holds.
        if firstWrite {
            projectCompanion(&skill)
        }
        try await store.upsert(skill)
        // Only the user's own update brings an opted-out skill back under
        // management; the launch sync never clears an opt-out.
        if explicitUserAction {
            pendingCompanionOptOuts.remove(directory)
            try? await store.removeCompanionOptOut(directory)
        }
        return skill
    }

    /// Enables a newly owned companion skill for the harnesses the user
    /// already uses. Harnesses that read `~/.agents/skills` themselves need
    /// nothing; the rest (Claude Code, AntiGravity) get a link when their
    /// skills folder already exists. Native switches are never written.
    ///
    /// An existing link into the shared copy is recorded as is. A real
    /// directory holding this same skill (same frontmatter `name`) is backed
    /// up and replaced by a link; anything else at that name stays. Runs
    /// only on the write that creates the receipt, so it happens once.
    private func projectCompanion(_ skill: inout Skill) {
        let directory = skill.directory
        for app in SkillAppTarget.managedHarnesses
        where app.supportsProjection && !app.discoversSharedSkillRoot && skill.apps[app] == nil {
            let appRoot = SkillAppCatalog.skillsDirectory(for: app, homeDirectory: homeDirectory)
            let target = engine.destination(for: directory, app: app)
            // A harness folder reached through a link (`~/.claude` kept in a
            // dotfiles checkout, say) is written through by nothing here.
            guard
                SkillFileSystem.kind(of: appRoot) == .directory,
                Self.hasNoLinkedAncestors(target, homeDirectory: homeDirectory)
            else { continue }
            if let adopted = engine.adoptionState(skillDirectoryName: directory, app: app) {
                skill.apps[app] = adopted
                continue
            }
            switch SkillFileSystem.kind(of: target) {
            case .missing:
                do {
                    skill.apps[app] = try companionLinkStep(engine, directory, app)
                } catch {
                    SafeLog.warn("Companion skill \(directory): not linked into \(app.rawValue).")
                }
            case .directory:
                guard
                    Self.frontmatterName(of: target) == skill.name,
                    SkillAppCatalog.isWriteAllowed(target, homeDirectory: homeDirectory)
                else {
                    SafeLog.info("Companion skill \(directory): left \(app.rawValue)'s own folder alone.")
                    continue
                }
                if let materialization = replaceSameNameCopy(at: target, app: app, directory: directory) {
                    skill.apps[app] = materialization
                }
            case .symlink, .regularFile, .other:
                // A link elsewhere (adoptionState above took one into the
                // shared copy) or a file: not Vibe Bar's.
                SafeLog.info("Companion skill \(directory): left \(app.rawValue)'s entry alone.")
            }
        }
    }

    /// Takes over a harness folder's own copy of this very skill: backed up
    /// as the folder it is (its own name and hash), moved aside within the
    /// same folder, then replaced by a link. If the link cannot be made the
    /// folder is moved back, so a failure leaves it exactly where it was.
    private func replaceSameNameCopy(at target: URL, app: SkillAppTarget, directory: String) -> SkillMaterialization? {
        let aside = target.deletingLastPathComponent()
            .appendingPathComponent(".\(directory).vibebar-replaced-\(UUID().uuidString)", isDirectory: true)
        do {
            var previous = Skill(
                id: .local(directory: directory),
                name: Self.frontmatterName(of: target) ?? directory,
                directory: directory,
                installedAt: now()
            )
            previous.description = SkillFrontmatterParser.parse(
                contentsOf: target.appendingPathComponent("SKILL.md")
            ).description
            previous.contentHash = try? SkillDirectoryHasher.hash(directory: target)
            try backups.createBackup(ofCopy: target, app: app, skill: previous)
            try FileManager.default.moveItem(at: target, to: aside)
        } catch {
            SafeLog.warn("Companion skill \(directory): \(app.rawValue)'s own folder could not be backed up; left alone.")
            return nil
        }
        do {
            let materialization = try companionLinkStep(engine, directory, app)
            try? FileManager.default.removeItem(at: aside)
            return materialization
        } catch {
            // Put the folder back. A link the failed step may have left is
            // removed first, and only if it is a link.
            if SkillFileSystem.kind(of: target) == .symlink { try? FileManager.default.removeItem(at: target) }
            if SkillFileSystem.kind(of: target) == .missing {
                try? FileManager.default.moveItem(at: aside, to: target)
            }
            SafeLog.warn("Companion skill \(directory): not linked into \(app.rawValue); its own folder was kept.")
            return nil
        }
    }

    /// Whether every existing folder between the home directory and `url`
    /// (exclusive) is a real directory. A missing one is fine — it will be
    /// created, one component at a time — but a link, or anything that is not
    /// a directory, means a write would land somewhere the lexical allowlist
    /// never saw.
    static func hasNoLinkedAncestors(_ url: URL, homeDirectory: String) -> Bool {
        let home = URL(fileURLWithPath: homeDirectory).standardizedFileURL
        var parent = url.standardizedFileURL.deletingLastPathComponent()
        guard SkillAppCatalog.isPath(parent, under: home) else { return false }
        while parent.path != home.path {
            switch SkillFileSystem.kind(of: parent) {
            case .directory, .missing: break
            case .symlink, .regularFile, .other: return false
            }
            parent.deleteLastPathComponent()
        }
        return true
    }

    /// The user installed a skill under a companion skill's name by hand
    /// (any source): that is the explicit request that ends an opt-out, and
    /// the next launch manages it again.
    func clearCompanionOptOutAfterUserInstall(_ directory: String) async {
        guard CompanionSkillCatalog.directoryNames.contains(directory) || pendingCompanionOptOuts.contains(directory)
        else { return }
        pendingCompanionOptOuts.remove(directory)
        try? await store.removeCompanionOptOut(directory)
    }

    func isCompanionOptedOut(_ directory: String) async -> Bool {
        if pendingCompanionOptOuts.contains(directory) { return true }
        return await store.companionOptOuts().contains(directory)
    }

    /// Test seam: replaces the step that links a companion skill into a
    /// harness folder.
    func setCompanionLinkStep(
        _ step: @escaping @Sendable (SkillSyncEngine, String, SkillAppTarget) throws -> SkillMaterialization
    ) {
        companionLinkStep = step
    }

    static func frontmatterName(of directory: URL) -> String? {
        SkillFrontmatterParser.parse(contentsOf: directory.appendingPathComponent("SKILL.md")).name
    }
}

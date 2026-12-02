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
/// touched, so a skill the user disabled in a harness stays disabled.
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
    @discardableResult
    public func syncCompanionSkills() async -> [CompanionSkillSyncOutcome] {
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
        let ssot = ssotDirectory(for: directory)
        let kind = SkillFileSystem.kind(of: ssot)
        let row = await store.skill(directory: directory)

        guard let row else {
            if await store.companionOptOuts().contains(directory) { return (.optedOut, nil) }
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
        let skill = try await writeCompanion(bundled, over: existing, bundledName: bundledName, migrating: true)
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
        migrating: Bool
    ) async throws -> Skill {
        let directory = bundled.directory
        let ssotRoot = SkillAppCatalog.ssotDirectory(homeDirectory: homeDirectory)
        let destination = ssotDirectory(for: directory)
        guard
            SkillAppCatalog.isPath(destination, under: ssotRoot),
            SkillAppCatalog.isWriteAllowed(destination, homeDirectory: homeDirectory)
        else {
            throw SkillError.writeOutsideAllowedRoots(destination.path)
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
        try? await store.removeCompanionOptOut(directory)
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
            guard SkillFileSystem.kind(of: appRoot) == .directory else { continue }
            if let adopted = engine.adoptionState(skillDirectoryName: directory, app: app) {
                skill.apps[app] = adopted
                continue
            }
            let target = engine.destination(for: directory, app: app)
            do {
                switch SkillFileSystem.kind(of: target) {
                case .missing:
                    break
                case .directory:
                    guard
                        Self.frontmatterName(of: target) == skill.name,
                        SkillAppCatalog.isWriteAllowed(target, homeDirectory: homeDirectory)
                    else {
                        SafeLog.info("Companion skill \(directory): left \(app.rawValue)'s own folder alone.")
                        continue
                    }
                    try SkillFileSystem.validateDirectoryAncestors(target, homeDirectory: homeDirectory)
                    try backups.createBackup(ofCopy: target, app: app, skill: skill)
                    try FileManager.default.removeItem(at: target)
                case .symlink, .regularFile, .other:
                    // A link elsewhere (adoptionState above took one into the
                    // shared copy) or a file: not Vibe Bar's.
                    SafeLog.info("Companion skill \(directory): left \(app.rawValue)'s entry alone.")
                    continue
                }
                skill.apps[app] = try engine.materialize(skillDirectoryName: directory, into: app, method: .symlink)
            } catch {
                SafeLog.warn("Companion skill \(directory): not linked into \(app.rawValue).")
            }
        }
    }

    static func frontmatterName(of directory: URL) -> String? {
        SkillFrontmatterParser.parse(contentsOf: directory.appendingPathComponent("SKILL.md")).name
    }
}

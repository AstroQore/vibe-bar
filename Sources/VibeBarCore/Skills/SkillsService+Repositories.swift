import Foundation

/// One repository a discovery pass could not read.
///
/// Discovery is a browser, not a transaction, so a repository that 404s or
/// times out must not take the others down with it — but it must not vanish
/// either. This is what the UI shows instead of an empty list with no
/// explanation.
public struct SkillDiscoveryFailure: Sendable, Hashable, Identifiable {
    public let slug: String
    public let message: String
    /// True when the user (or the surrounding task) called it off, which is
    /// not a failure worth an error style in the UI.
    public let wasCancelled: Bool

    public var id: String { slug }

    public init(slug: String, message: String, wasCancelled: Bool) {
        self.slug = slug
        self.message = message
        self.wasCancelled = wasCancelled
    }

    /// `AstroQore/vibe-bar: timed out after 120 s.`
    public var displayText: String { "\(slug): \(message)" }
}

public struct SkillDiscoveryResult: Sendable {
    public let skills: [DiscoveredSkill]
    public let failures: [SkillDiscoveryFailure]
    public let wasCancelled: Bool

    public init(skills: [DiscoveredSkill], failures: [SkillDiscoveryFailure], wasCancelled: Bool) {
        self.skills = skills
        self.failures = failures
        self.wasCancelled = wasCancelled
    }
}

/// What a discovery pass is doing right now.
///
/// Downloading a repository zipball is seconds of silence at best and a stuck
/// spinner at worst, so the pass narrates itself. The phases carry data, not
/// sentences: the wording belongs to the surface that shows it.
public enum SkillDiscoveryPhase: Sendable, Equatable {
    case downloading(slug: String)
    case scanning(slug: String)
    case repositoryFinished(slug: String, completed: Int, total: Int)
}

/// The repository-facing half of `SkillsService`: browse, install, check, and
/// update.
///
/// The ordering rule from the core actor holds throughout — **filesystem
/// first, store second**. A skill is copied into the SSOT and materialized into
/// every requested app *before* `skills.json` learns it exists, so a failed
/// install leaves a registry that still describes the disk.
///
/// Failure isolation is per repository. Discovery over four repositories where
/// one has been deleted returns the skills from the other three and logs the
/// miss; it is a browser, not a transaction.
extension SkillsService {
    // MARK: - Configured repositories

    public func discoverRepos() async -> [String] {
        await store.discoverRepos()
    }

    public func discoverRepoRefs() async -> [SkillRepoRef] {
        await store.discoverRepoRefs()
    }

    public func setDiscoverRepos(_ repos: [String]) async throws {
        try await store.setDiscoverRepos(repos)
    }

    @discardableResult
    public func addDiscoverRepo(_ raw: String) async throws -> Bool {
        try await store.addDiscoverRepo(raw)
    }

    @discardableResult
    public func removeDiscoverRepo(_ raw: String) async throws -> Bool {
        try await store.removeDiscoverRepo(raw)
    }

    // MARK: - Discovery

    /// Downloads every configured repository and lists the skills in them.
    public func discoverSkills() async -> [DiscoveredSkill] {
        await discoverSkills(from: await store.discoverRepoRefs())
    }

    /// Downloads `repos` in parallel and lists the skills in them.
    ///
    /// Convenience over `discover(from:progress:)` for callers that only want
    /// the skills; per-repository failures are logged and dropped.
    public func discoverSkills(from repos: [SkillRepoRef]) async -> [DiscoveredSkill] {
        await discover(from: repos).skills
    }

    /// Downloads `repos` in parallel, lists the skills in them, and reports
    /// what each repository is doing while it happens.
    ///
    /// The results point into a staging directory this actor owns; it survives
    /// until the next discovery pass or `clearDiscoveryStaging()`, which is
    /// what makes `install(_:enableFor:)` able to copy from them later.
    ///
    /// Cancellable: cancelling the calling task cancels every in-flight
    /// download, and the pass returns whatever finished plus a `wasCancelled`
    /// failure for each repository that did not. `progress` is called from the
    /// download tasks, so it must be safe to call from any thread.
    public func discover(
        from repos: [SkillRepoRef],
        progress: (@Sendable (SkillDiscoveryPhase) -> Void)? = nil
    ) async -> SkillDiscoveryResult {
        guard !repos.isEmpty else {
            return SkillDiscoveryResult(skills: [], failures: [], wasCancelled: false)
        }
        clearDiscoveryStaging()
        let staging = Self.temporaryDirectory(prefix: "discover")
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            SafeLog.warn("Skills discovery: no staging directory")
            return SkillDiscoveryResult(
                skills: [],
                failures: repos.map {
                    SkillDiscoveryFailure(
                        slug: $0.slug,
                        message: "no staging directory could be created",
                        wasCancelled: false
                    )
                },
                wasCancelled: false
            )
        }
        discoveryStaging = staging

        let fetcher = self.fetcher
        let total = repos.count
        let outcomes = await withTaskGroup(of: RepositoryOutcome.self) { group in
            for (index, ref) in repos.enumerated() {
                let directory = staging.appendingPathComponent("repo-\(index)", isDirectory: true)
                group.addTask {
                    do {
                        progress?(.downloading(slug: ref.slug))
                        let download = try await fetcher.downloadRevision(ref, into: directory)
                        progress?(.scanning(slug: ref.slug))
                        return .found(
                            try fetcher.scanSkills(
                                inRepoRoot: download.root,
                                ref: ref,
                                resolvedBranch: download.resolvedBranch
                            ).map { $0.withCommit(download.commit) }
                        )
                    } catch {
                        SafeLog.warn(
                            "Skills discovery skipped \(ref.slug): \(SafeLog.sanitize(error.localizedDescription))"
                        )
                        return .failed(Self.failure(for: error, slug: ref.slug))
                    }
                }
            }
            var collected: [RepositoryOutcome] = []
            for await outcome in group {
                collected.append(outcome)
                progress?(
                    .repositoryFinished(
                        slug: outcome.slug ?? "",
                        completed: collected.count,
                        total: total
                    )
                )
            }
            return collected
        }

        var discovered: [DiscoveredSkill] = []
        var failures: [SkillDiscoveryFailure] = []
        for outcome in outcomes {
            switch outcome {
            case let .found(skills): discovered.append(contentsOf: skills)
            case let .failed(failure): failures.append(failure)
            }
        }
        var seen = Set<SkillID>()
        return SkillDiscoveryResult(
            skills: discovered
                .filter { seen.insert($0.id).inserted }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
            failures: failures.sorted { $0.slug.localizedCaseInsensitiveCompare($1.slug) == .orderedAscending },
            wasCancelled: Task.isCancelled || failures.contains { $0.wasCancelled }
        )
    }

    private enum RepositoryOutcome: Sendable {
        case found([DiscoveredSkill])
        case failed(SkillDiscoveryFailure)

        var slug: String? {
            switch self {
            case let .found(skills): return skills.first?.repositorySlug
            case let .failed(failure): return failure.slug
            }
        }
    }

    /// Cancellation reaches here in two spellings — `CancellationError` from
    /// the cooperative checks, and `URLError.cancelled` from a URLSession task
    /// that was already in flight — and neither should read as a broken
    /// repository.
    ///
    /// The timeout is re-phrased rather than quoted: `displayText` already
    /// prefixes the slug, and the error's own description names it too.
    static func failure(for error: Error, slug: String) -> SkillDiscoveryFailure {
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            return SkillDiscoveryFailure(slug: slug, message: "cancelled", wasCancelled: true)
        }
        if let repoError = error as? SkillRepoError, case let .timedOut(_, seconds) = repoError {
            return SkillDiscoveryFailure(
                slug: slug,
                message: "timed out after \(seconds) s",
                wasCancelled: false
            )
        }
        return SkillDiscoveryFailure(
            slug: slug,
            message: error.localizedDescription,
            wasCancelled: false
        )
    }

    /// Drops the extracted repositories the last discovery pass left behind.
    /// Any `DiscoveredSkill` from that pass becomes uninstallable afterwards.
    public func clearDiscoveryStaging() {
        guard let staging = discoveryStaging else { return }
        discoveryStaging = nil
        try? FileManager.default.removeItem(at: staging)
    }

    // MARK: - Install

    /// Installs a discovered skill into the SSOT and enables it for `apps`.
    ///
    /// Re-installing the same id is an enable, not a conflict: the SSOT copy is
    /// left alone (`update(_:)` is the way to refresh content) and only the
    /// requested apps are materialized. A *different* skill already holding the
    /// directory name is a `directoryConflict` — the directory name is part of
    /// every skill's identity and cannot be shared.
    @discardableResult
    public func install(
        _ discovered: DiscoveredSkill,
        enableFor apps: [SkillAppTarget],
        method: SkillSyncMethod = .auto
    ) async throws -> Skill {
        try SkillPathValidator.validate(directoryName: discovered.directory)
        try validateNativeInstallationSelection(apps, source: discovered.sourceRoot, directoryName: discovered.directory)

        if let existing = await store.skill(directory: discovered.directory) {
            guard existing.id == discovered.id else {
                throw SkillError.directoryConflict(discovered.directory)
            }
            var skill = existing
            for app in apps where app.supportsProjection {
                skill.apps[app] = try engine.materialize(
                    skillDirectoryName: skill.directory,
                    into: app,
                    method: method,
                    recorded: skill.apps[app]
                )
            }
            try applyNativeInstallationSelection(
                to: skill,
                selectedApps: apps,
                disableUnselected: false
            )
            try await store.upsert(skill)
            return skill
        }

        guard SkillFileSystem.kind(of: discovered.sourceRoot) == .directory else {
            throw SkillError.sourceNotADirectory(discovered.directory)
        }
        guard SkillTreeScanner.isSkillDirectory(discovered.sourceRoot) else {
            throw SkillError.missingSkillMD(discovered.directory)
        }
        try copyIntoSSOT(from: discovered.sourceRoot, directoryName: discovered.directory)

        let installed = ssotDirectory(for: discovered.directory)
        let installedHash = try SkillDirectoryHasher.hash(directory: installed)
        var skill = Skill(
            id: discovered.id,
            name: discovered.name,
            description: discovered.description,
            directory: discovered.directory,
            repoBranch: discovered.branch,
            installedAt: Date(),
            contentHash: installedHash
        )
        // The baseline every later update check compares against: what the
        // repository held, as it landed in the shared library.
        if discovered.id.isRepositoryBacked {
            skill.upstream = SkillUpstreamRecord(
                repoPath: discovered.repoRelativePath,
                commit: discovered.commit,
                contentHash: installedHash,
                recordedAt: Date()
            )
        }
        for app in apps where app.supportsProjection {
            skill.apps[app] = try engine.materialize(
                skillDirectoryName: skill.directory,
                into: app,
                method: method
            )
        }
        try applyNativeInstallationSelection(
            to: skill,
            selectedApps: apps,
            disableUnselected: true
        )
        try await store.upsert(skill)
        await clearCompanionOptOutAfterUserInstall(skill.directory)
        return skill
    }

    /// Installs every skill found inside a local `.zip`, as `.local` skills.
    ///
    /// Best-effort by design: a zip holding five skills where two collide with
    /// installed directories installs the other three. It throws only when the
    /// archive itself is unusable or holds no skill at all — the caller can
    /// compare the returned count against what it expected.
    @discardableResult
    public func installFromZip(
        at zipURL: URL,
        enableFor apps: [SkillAppTarget],
        method: SkillSyncMethod = .auto
    ) async throws -> [Skill] {
        let staging = Self.temporaryDirectory(prefix: "zip")
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try SkillArchiveExtractor.extract(zipFileURL: zipURL, into: staging)

        // Three archive shapes reach this line and the scanner handles all of
        // them: a bare `SKILL.md` at the root (the zip *is* the skill, named
        // after the file), a single skill folder, and a folder of skill
        // folders. Nobody has to tell us which one the user picked.
        let found = SkillTreeScanner.scan(root: staging)
        guard !found.isEmpty else {
            throw SkillError.missingSkillMD(zipURL.deletingPathExtension().lastPathComponent)
        }

        var installed: [Skill] = []
        for entry in found {
            let directory = entry.relativePath.isEmpty
                ? zipURL.deletingPathExtension().lastPathComponent
                : String(entry.relativePath.split(separator: "/").last ?? "")
            guard SkillPathValidator.isValid(directory) else {
                SafeLog.warn("Skills zip import skipped an entry with an unusable directory name")
                continue
            }
            if await store.skill(directory: directory) != nil { continue }
            do {
                installed.append(
                    try await installLocalDirectory(
                        at: entry.url,
                        directoryName: directory,
                        enableFor: apps,
                        method: method
                    )
                )
            } catch {
                SafeLog.warn("Skills zip import skipped a skill: \(SafeLog.sanitize(error.localizedDescription))")
            }
        }
        return installed
    }

    // MARK: - Internals

    /// Installs one already-extracted skill directory as a `.local` skill and
    /// enables the requested apps. Filesystem first, store second.
    ///
    /// Internal rather than private: `SkillsService+SourceInstall` installs a
    /// directory the user pointed at through the same path.
    func installLocalDirectory(
        at source: URL,
        directoryName: String,
        enableFor apps: [SkillAppTarget],
        method: SkillSyncMethod
    ) async throws -> Skill {
        try SkillPathValidator.validate(directoryName: directoryName)
        try validateNativeInstallationSelection(apps, source: source, directoryName: directoryName)
        guard SkillTreeScanner.isSkillDirectory(source) else {
            throw SkillError.missingSkillMD(directoryName)
        }
        try copyIntoSSOT(from: source, directoryName: directoryName)

        let installed = ssotDirectory(for: directoryName)
        let frontmatter = SkillFrontmatterParser.parse(
            contentsOf: installed.appendingPathComponent("SKILL.md")
        )
        var skill = Skill(
            id: .local(directory: directoryName),
            name: frontmatter.name ?? directoryName,
            description: frontmatter.description,
            directory: directoryName,
            installedAt: Date(),
            contentHash: try SkillDirectoryHasher.hash(directory: installed)
        )
        for app in apps where app.supportsProjection {
            skill.apps[app] = try engine.materialize(
                skillDirectoryName: directoryName,
                into: app,
                method: method
            )
        }
        try applyNativeInstallationSelection(
            to: skill,
            selectedApps: apps,
            disableUnselected: true
        )
        try await store.upsert(skill)
        await clearCompanionOptOutAfterUserInstall(skill.directory)
        return skill
    }

    /// Repository layouts are not case-consistent (`PDF/` vs `pdf/`), and the
    /// SSOT lives on a case-insensitive filesystem, so matching an installed
    /// directory to a discovered one is case-insensitive too.
    static func match(directory: String, in discovered: [DiscoveredSkill]) -> DiscoveredSkill? {
        discovered.first { $0.directory == directory }
            ?? discovered.first { $0.directory.caseInsensitiveCompare(directory) == .orderedSame }
    }

    static func temporaryDirectory(prefix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarSkills-\(prefix)-\(UUID().uuidString)", isDirectory: true)
    }
}

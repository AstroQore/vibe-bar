import Foundation

/// Upstream update checks and updates for repository-backed skills.
///
/// **Checking never writes a skill.** It reads the shared copies, asks GitHub
/// which commit each tracked branch is at, downloads an archive only for a
/// repository whose branch moved (or whose commit was never recorded), and
/// compares directory hashes. The only things it persists are an upstream
/// baseline it has *proven* — the repository holds exactly the content the
/// baseline says — and the time the check finished.
///
/// **Updating never overwrites local edits silently.** `update(_:)` refuses a
/// shared copy that differs from the upstream content it was installed from,
/// or whose baseline is unknown, unless the caller passes
/// `overwritingLocalChanges: true` — the UI's "Update anyway" — and even then
/// the copy is backed up first, as every update does.
///
/// Network rules: one commits-API request per repository and branch (with
/// the previous ETag, so an unchanged branch costs no rate limit), one
/// archive download per repository that needs one, however many skills came
/// from it. A rate limit stops every further request for the pass and backs
/// off until GitHub's reset; a failure is reported as "unknown", never as
/// "no update", and is not remembered as an answer.
extension SkillsService {
    /// How long a rate limit without a reset time holds requests back.
    static let defaultRateLimitBackoff: TimeInterval = 15 * 60
    /// The longest a reset time GitHub names is honored: its window is an
    /// hour, so anything further out is a clock problem.
    static let maximumRateLimitBackoff: TimeInterval = 60 * 60

    // MARK: - Check

    /// Checks every owned, repository-backed skill against its upstream.
    /// Linked and source-less skills do not take part. A second call while a
    /// check is running joins it rather than asking GitHub twice.
    public func checkForUpdates() async -> [SkillUpdateState] {
        if let running = updateCheckInFlight { return await running.value }
        let task = Task { await self.runUpdateCheck() }
        updateCheckInFlight = task
        let states = await task.value
        updateCheckInFlight = nil
        return states
    }

    /// The last completed check, from memory, plus the persisted time it
    /// finished. No IO beyond the registry read; never reaches the network.
    public func lastUpdateCheck() async -> SkillUpdateCheckSnapshot {
        SkillUpdateCheckSnapshot(
            states: lastUpdateStates,
            checkedAt: await store.updateCheckedAt(),
            revision: updateCheckRevision
        )
    }

    /// Cheap poll for "did a check finish since I last looked".
    public func lastUpdateCheckRevision() -> Int { updateCheckRevision }

    public var isCheckingForUpdates: Bool { updateCheckInFlight != nil }

    private struct UpdateGroup {
        let key: String
        let ref: SkillRepoRef
        var skills: [Skill] = []
        var headCommit: String?
    }

    private enum HeadOutcome {
        case commit(String?)
        case failed(SkillUpdateUnavailableReason)
    }

    private struct RemoteMatch: Sendable {
        let hash: String
        let repoPath: String
    }

    private enum ArchiveOutcome: Sendable {
        case scanned(commit: String?, matches: [SkillID: RemoteMatch])
        case failed(SkillUpdateUnavailableReason)
    }

    private func runUpdateCheck() async -> [SkillUpdateState] {
        let checkedAt = now()
        let candidates = await store.all().filter { $0.upstreamEligibility == .tracked }
        var states: [SkillID: SkillUpdateState] = [:]
        var localHashes: [SkillID: String] = [:]
        var groups: [String: UpdateGroup] = [:]
        // Companion skills compare against the app bundle: no network.
        let bundled = Dictionary(
            bundledCompanionSkills().map { ($0.directory, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for skill in candidates {
            if skill.companion != nil {
                states[skill.id] = companionUpdateState(for: skill, bundled: bundled[skill.directory], at: checkedAt)
                continue
            }
            guard
                case let .repo(owner, repo, _) = skill.id,
                let ref = SkillRepoRef(owner: owner, repo: repo, branch: skill.repoBranch)
            else {
                states[skill.id] = Self.state(skill, local: nil, status: .unavailable(.sourceUnknown), at: checkedAt)
                continue
            }
            guard let local = currentSharedHash(for: skill.directory) else {
                states[skill.id] = Self.state(
                    skill,
                    local: nil,
                    status: .unavailable(.localCopyUnreadable),
                    at: checkedAt
                )
                continue
            }
            localHashes[skill.id] = local
            let key = Self.upstreamKey(for: ref)
            groups[key, default: UpdateGroup(key: key, ref: ref)].skills.append(skill)
        }

        // Phase 1, sequential on purpose: which commit is each branch at? A
        // rate limit here holds every later request back for the pass.
        var needArchive: [UpdateGroup] = []
        var rateLimitedUntil: Date??
        for key in groups.keys.sorted() {
            guard var group = groups[key] else { continue }
            switch await resolveHead(for: group.ref, key: key) {
            case let .failed(reason):
                if case let .rateLimited(retryAfter) = reason, rateLimitedUntil == nil {
                    rateLimitedUntil = .some(retryAfter)
                }
                for skill in group.skills {
                    states[skill.id] = Self.state(
                        skill,
                        local: localHashes[skill.id],
                        status: .unavailable(reason),
                        at: checkedAt
                    )
                }
                continue
            case let .commit(sha):
                group.headCommit = sha
            }
            var pending: [Skill] = []
            for skill in group.skills {
                // The branch has not moved since this baseline was recorded,
                // so the archive would hold the baseline: no download needed.
                if let sha = group.headCommit, let record = skill.upstream, record.commit == sha,
                   let local = localHashes[skill.id] {
                    states[skill.id] = Self.state(
                        skill,
                        local: local,
                        status: local == record.contentHash ? .upToDate : .locallyModified,
                        commit: sha,
                        at: checkedAt
                    )
                } else {
                    pending.append(skill)
                }
            }
            guard !pending.isEmpty else { continue }
            group.skills = pending
            needArchive.append(group)
        }

        // A rate limit anywhere in phase 1 holds back every archive this
        // pass has not started yet — including repositories that were queued
        // before the limit answered. They are "try later", and nothing about
        // them is recorded.
        if case let .some(retryAfter) = rateLimitedUntil {
            for group in needArchive {
                for skill in group.skills {
                    states[skill.id] = Self.state(
                        skill,
                        local: localHashes[skill.id],
                        status: .unavailable(.rateLimited(retryAfter: retryAfter)),
                        at: checkedAt
                    )
                }
            }
            needArchive = []
        }

        // Phase 2: one archive per repository that needs one, in parallel.
        var outcomes: [String: ArchiveOutcome] = [:]
        if !needArchive.isEmpty {
            let staging = Self.temporaryDirectory(prefix: "updates")
            defer { try? FileManager.default.removeItem(at: staging) }
            try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            let fetcher = self.fetcher
            outcomes = await withTaskGroup(of: (String, ArchiveOutcome).self) { taskGroup in
                for (index, group) in needArchive.enumerated() {
                    let directory = staging.appendingPathComponent("repo-\(index)", isDirectory: true)
                    let ref = group.ref
                    let wanted = group.skills.map { (id: $0.id, directory: $0.directory, repoPath: $0.upstream?.repoPath) }
                    let key = group.key
                    taskGroup.addTask {
                        do {
                            let download = try await fetcher.downloadRevision(ref, into: directory)
                            let discovered = try fetcher.scanSkills(
                                inRepoRoot: download.root,
                                ref: ref,
                                resolvedBranch: download.resolvedBranch
                            )
                            var matches: [SkillID: RemoteMatch] = [:]
                            for item in wanted {
                                guard
                                    let match = Self.match(
                                        directory: item.directory,
                                        repoPath: item.repoPath,
                                        in: discovered
                                    ),
                                    let hash = try? SkillDirectoryHasher.hash(directory: match.sourceRoot)
                                else { continue }
                                matches[item.id] = RemoteMatch(hash: hash, repoPath: match.repoRelativePath)
                            }
                            return (key, .scanned(commit: download.commit, matches: matches))
                        } catch {
                            SafeLog.warn(
                                "Skills update check skipped \(ref.slug): \(SafeLog.sanitize(error.localizedDescription))"
                            )
                            return (key, .failed(Self.unavailableReason(for: error)))
                        }
                    }
                }
                var collected: [String: ArchiveOutcome] = [:]
                for await (key, outcome) in taskGroup { collected[key] = outcome }
                return collected
            }
        }

        // Phase 3: classify, and persist only baselines the archive proved.
        for group in needArchive {
            let outcome = outcomes[group.key] ?? .failed(.network)
            for skill in group.skills {
                let local = localHashes[skill.id]
                switch outcome {
                case let .failed(reason):
                    states[skill.id] = Self.state(skill, local: local, status: .unavailable(reason), at: checkedAt)
                case let .scanned(archiveCommit, matches):
                    let commit = archiveCommit ?? group.headCommit
                    guard let remote = matches[skill.id] else {
                        states[skill.id] = Self.state(skill, local: local, status: .upstreamRemoved, commit: commit, at: checkedAt)
                        continue
                    }
                    guard let local else { continue }
                    let verdict = Self.classify(
                        record: skill.upstream,
                        recordedHash: skill.contentHash,
                        local: local,
                        remote: remote.hash
                    )
                    states[skill.id] = Self.state(
                        skill,
                        local: local,
                        remote: remote.hash,
                        status: verdict.status,
                        commit: commit,
                        at: checkedAt
                    )
                    guard verdict.remoteIsBaseline else { continue }
                    let proven = SkillUpstreamRecord(
                        repoPath: remote.repoPath,
                        commit: commit,
                        contentHash: remote.hash,
                        recordedAt: checkedAt
                    )
                    if let existing = skill.upstream,
                       existing.repoPath == proven.repoPath,
                       existing.commit == proven.commit,
                       existing.contentHash == proven.contentHash {
                        continue
                    }
                    do {
                        try await store.setUpstream(proven, for: skill.id, expected: skill.upstream)
                    } catch {
                        SafeLog.warn("Skills update check could not record an upstream baseline.")
                    }
                }
            }
        }

        do {
            try await store.setUpdateCheckedAt(checkedAt)
        } catch {
            SafeLog.warn("Skills update check could not record its time.")
        }
        let sorted = states.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        lastUpdateStates = sorted
        updateCheckRevision &+= 1
        return sorted
    }

    /// Grouping and ETag-cache key for one tracked branch. GitHub matches
    /// owner and repository names case-insensitively, so those fold; branch
    /// names are case-sensitive refs (`main` and `Main` can both exist) and
    /// are kept exactly as recorded. No branch means the default branch.
    static func upstreamKey(for ref: SkillRepoRef) -> String {
        let repository = "\(ref.owner.lowercased())/\(ref.repo.lowercased())"
        guard let branch = ref.branch else { return repository }
        return "\(repository)@\(branch)"
    }

    private func resolveHead(for ref: SkillRepoRef, key: String) async -> HeadOutcome {
        if let until = upstreamBackoffUntil {
            if now() < until { return .failed(.rateLimited(retryAfter: until)) }
            upstreamBackoffUntil = nil
        }
        let cached = upstreamHeadCache[key]
        do {
            switch try await fetcher.latestCommit(ref, ifNoneMatch: cached?.etag) {
            case nil:
                return .commit(nil)
            case .notModified?:
                return .commit(cached?.sha)
            case let .commit(sha, etag)?:
                upstreamHeadCache[key] = etag.map { UpstreamHeadCacheEntry(sha: sha, etag: $0) }
                return .commit(sha)
            }
        } catch {
            let reason = Self.unavailableReason(for: error)
            guard case let .rateLimited(retryAfter) = reason else { return .failed(reason) }
            let current = now()
            let until = min(
                max(retryAfter ?? current.addingTimeInterval(Self.defaultRateLimitBackoff), current.addingTimeInterval(60)),
                current.addingTimeInterval(Self.maximumRateLimitBackoff)
            )
            upstreamBackoffUntil = until
            SafeLog.warn("Skills update check hit GitHub's rate limit; holding requests back.")
            return .failed(.rateLimited(retryAfter: until))
        }
    }

    /// The verdict for one skill, and whether the remote content is now a
    /// proven baseline worth recording.
    ///
    /// With a recorded baseline `B`, local `L`, remote `R`: upstream changed
    /// iff `R ≠ B`, the copy was edited iff `L ≠ B`. A copy that already
    /// equals upstream is up to date whatever the history.
    ///
    /// Without one — a row from before update checks, or adopted from
    /// another installer — only two cases are provable: `L = R` (nothing to
    /// update), and `contentHash = R` while `L ≠ R` (the copy once matched
    /// today's upstream and has since been edited). Anything else could be
    /// an upstream change *or* a local edit, and is reported as exactly that.
    static func classify(
        record: SkillUpstreamRecord?,
        recordedHash: String?,
        local: String,
        remote: String
    ) -> (status: SkillUpdateStatus, remoteIsBaseline: Bool) {
        if local == remote { return (.upToDate, true) }
        guard let record else {
            if recordedHash == remote { return (.locallyModified, true) }
            return (.baselineUnknown, false)
        }
        let baseline = record.contentHash
        if remote == baseline { return (.locallyModified, true) }
        if local == baseline { return (.updateAvailable, false) }
        return (.locallyModifiedWithUpdate, false)
    }

    static func unavailableReason(for error: Error) -> SkillUpdateUnavailableReason {
        if let upstream = error as? SkillUpstreamError {
            switch upstream {
            case let .rateLimited(retryAfter): return .rateLimited(retryAfter: retryAfter)
            case .repositoryUnreachable: return .repositoryUnreachable
            case .httpStatus, .malformedResponse: return .network
            }
        }
        if let repo = error as? SkillRepoError {
            switch repo {
            case .branchNotFound: return .repositoryUnreachable
            case .invalidRepositoryReference: return .sourceUnknown
            case .malformedArchive, .timedOut: return .network
            }
        }
        if let download = error as? BoundedDownloader.DownloadError,
           case let .httpStatus(code) = download, code == 429 {
            return .rateLimited(retryAfter: nil)
        }
        return .network
    }

    private static func state(
        _ skill: Skill,
        local: String?,
        remote: String? = nil,
        status: SkillUpdateStatus,
        commit: String? = nil,
        at date: Date
    ) -> SkillUpdateState {
        SkillUpdateState(
            id: skill.id,
            name: skill.name,
            localHash: local,
            remoteHash: remote,
            status: status,
            upstreamCommit: commit,
            checkedAt: date
        )
    }

    /// The recorded repository path first — a repository can hold two
    /// skills whose folders share a last segment — then the directory name.
    static func match(directory: String, repoPath: String?, in discovered: [DiscoveredSkill]) -> DiscoveredSkill? {
        if let repoPath, let exact = discovered.first(where: { $0.repoRelativePath == repoPath }) {
            return exact
        }
        return match(directory: directory, in: discovered)
    }

    // MARK: - Update

    /// Re-downloads a repository-backed skill and replaces its SSOT directory.
    ///
    /// Refused with `localChangesWouldBeOverwritten` when the shared copy
    /// differs from upstream *and* from the upstream content it was installed
    /// from — or when that baseline is unknown — unless
    /// `overwritingLocalChanges` is set. A backup is taken first either way.
    /// Apps that had the skill enabled are re-materialized with the method
    /// they were already using, so an app holding a managed *copy* sees the
    /// new content rather than silently keeping the old one; links follow on
    /// their own.
    @discardableResult
    public func update(_ id: SkillID, overwritingLocalChanges: Bool = false) async throws -> Skill {
        guard let existing = await store.skill(with: id) else { throw SkillError.notInstalled(id) }
        // Replacing a linked skill's shared entry would write into the
        // folder it links to.
        guard !existing.isLinked else { throw SkillError.linkedSkillUnsupported(existing.directory) }
        // A companion skill's source is the app bundle, not a repository.
        if existing.companion != nil {
            return try await updateCompanionSkill(existing, overwritingLocalChanges: overwritingLocalChanges)
        }
        guard
            case let .repo(owner, repo, _) = id,
            let ref = SkillRepoRef(owner: owner, repo: repo, branch: existing.repoBranch)
        else { throw SkillError.notRepositoryBacked(id) }

        let staging = Self.temporaryDirectory(prefix: "update")
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        let download = try await fetcher.downloadRevision(ref, into: staging)
        let discovered = try fetcher.scanSkills(
            inRepoRoot: download.root,
            ref: ref,
            resolvedBranch: download.resolvedBranch
        )
        guard let match = Self.match(
            directory: existing.directory,
            repoPath: existing.upstream?.repoPath,
            in: discovered
        ) else {
            throw SkillError.updateSourceMissing(existing.directory)
        }
        guard SkillTreeScanner.isSkillDirectory(match.sourceRoot) else {
            throw SkillError.missingSkillMD(existing.directory)
        }

        let destination = ssotDirectory(for: existing.directory)
        guard SkillAppCatalog.isWriteAllowed(destination, homeDirectory: homeDirectory) else {
            throw SkillError.writeOutsideAllowedRoots(destination.path)
        }
        // A full re-read, never the stamp cache: this decides whether
        // someone's edits are about to be replaced.
        if !overwritingLocalChanges, SkillFileSystem.kind(of: destination) == .directory {
            let local = try SkillDirectoryHasher.hash(directory: destination)
            let remote = try SkillDirectoryHasher.hash(directory: match.sourceRoot)
            let editedSinceUpstream = existing.upstream.map { local != $0.contentHash } ?? true
            if local != remote, editedSinceUpstream {
                throw SkillError.localChangesWouldBeOverwritten(existing.directory)
            }
        }

        try backups.createBackup(of: existing.directory, skill: existing)
        try SkillFileSystem.replaceDirectory(at: destination, withCopyOf: match.sourceRoot)

        let hash = try SkillDirectoryHasher.hash(directory: destination)
        let updatedAt = now()
        var skill = existing
        skill.name = match.name
        skill.description = match.description
        skill.repoBranch = download.resolvedBranch
        skill.contentHash = hash
        skill.updatedAt = updatedAt
        skill.upstream = SkillUpstreamRecord(
            repoPath: match.repoRelativePath,
            commit: download.commit,
            contentHash: hash,
            recordedAt: updatedAt
        )
        for (app, materialization) in existing.apps where app.supportsProjection {
            skill.apps[app] = try engine.materialize(
                skillDirectoryName: skill.directory,
                into: app,
                method: materialization.method,
                recorded: materialization
            )
        }
        try await store.upsert(skill)

        // The last check's verdict for this row is settled by the update.
        if let index = lastUpdateStates.firstIndex(where: { $0.id == id }) {
            lastUpdateStates[index] = SkillUpdateState(
                id: id,
                name: skill.name,
                localHash: hash,
                remoteHash: hash,
                status: .upToDate,
                upstreamCommit: download.commit,
                checkedAt: updatedAt
            )
            updateCheckRevision &+= 1
        }
        return skill
    }

    /// What `updateAllWithoutLocalChanges()` did.
    public struct BulkUpdateResult: Sendable {
        public let updated: [SkillID]
        /// Skipped because updating would replace local changes found since
        /// the check ran.
        public let skippedForLocalChanges: [SkillID]
        public let failed: [SkillID]
    }

    /// The rows `updateAllWithoutLocalChanges()` would take, in order. The
    /// page reserves exactly these rows before it starts so no per-row action
    /// can run on one of them while the bulk update is downloading.
    public func safeUpdateCandidateIDs() -> [SkillID] {
        lastUpdateStates.filter { $0.status.updatesWithoutConfirmation }.map(\.id)
    }

    /// Updates every skill the last check found `updateAvailable` — upstream
    /// moved, no local edits — one at a time. A skill edited since the check
    /// is refused by `update(_:)` and reported, never overwritten. With
    /// `only`, rows outside that reservation are left alone, so a row a
    /// per-row action was already working on when the page reserved the rest
    /// is not updated underneath it.
    public func updateAllWithoutLocalChanges(only reserved: Set<SkillID>? = nil) async -> BulkUpdateResult {
        let ids = safeUpdateCandidateIDs().filter { reserved?.contains($0) ?? true }
        var updated: [SkillID] = []
        var skipped: [SkillID] = []
        var failed: [SkillID] = []
        for id in ids {
            do {
                _ = try await update(id)
                updated.append(id)
            } catch SkillError.localChangesWouldBeOverwritten {
                skipped.append(id)
            } catch {
                SafeLog.warn("Skills bulk update skipped one skill: \(SafeLog.sanitize(error.localizedDescription))")
                failed.append(id)
            }
        }
        return BulkUpdateResult(updated: updated, skippedForLocalChanges: skipped, failed: failed)
    }
}

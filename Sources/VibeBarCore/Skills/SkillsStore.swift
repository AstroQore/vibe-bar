import Foundation

/// Registry of installed skills at `~/.vibebar/skills.json`.
///
/// This file records *what Vibe Bar knows*, never the skill payloads — those
/// live in the SSOT. It is therefore disposable: deleting it loses the enable
/// bits and provenance, and the import scanner can rebuild both from the
/// filesystem.
///
/// Loading is deliberately forgiving. A skill entry that fails to decode is
/// dropped rather than taking the whole registry down with it, and app keys
/// this build does not know (a newer Vibe Bar learned another agent CLI) are
/// dropped per entry in `Skill`'s decoder.
public actor SkillsStore {
    /// 2 added the optional per-row `link` receipt of an adopted linked
    /// skill (`SkillOrigin.linked`). Nothing gates on the number: a version 1
    /// file decodes with every row `.owned`, and a build that predates links
    /// drops the key and sees the shared entry as a link it does not own —
    /// read-only, never written through.
    ///
    /// 3 added the optional per-row `upstream` record (the update-check
    /// baseline) and the top-level `updateCheckedAt`. Both are optional: an
    /// older file decodes with neither, and an older build ignores them.
    ///
    /// 4 added the optional per-row `companion` receipt (the hash of a
    /// bundled companion skill as Vibe Bar last wrote it) and the top-level
    /// `companionOptOuts` (companion skills the user uninstalled, which the
    /// launch sync then leaves uninstalled). Both optional, both ignored by
    /// older builds.
    public static let currentSchemaVersion = 4

    /// Repositories the discovery browser reads by default. These are *state*,
    /// not preferences — they live here rather than in `AppSettings` because
    /// the user edits the list from the skills UI and it only ever means
    /// "where to look for skills next".
    public static let defaultDiscoverRepos = [
        "anthropics/skills",
        "ComposioHQ/awesome-claude-skills@master",
        "cexll/myclaude@master",
        "JimLiu/baoyu-skills"
    ]

    struct Storage: Codable, Sendable {
        var schemaVersion: Int
        var skills: [Skill]
        var discoverRepos: [String]
        /// When the last update check finished, manual or periodic. The
        /// periodic check's 24-hour interval counts from here, so it has to
        /// survive a relaunch; per-skill results deliberately do not.
        var updateCheckedAt: Date?
        /// Directory names of companion skills the user uninstalled.
        var companionOptOuts: [String]

        init(
            schemaVersion: Int = SkillsStore.currentSchemaVersion,
            skills: [Skill],
            discoverRepos: [String] = SkillsStore.defaultDiscoverRepos,
            updateCheckedAt: Date? = nil,
            companionOptOuts: [String] = []
        ) {
            self.schemaVersion = schemaVersion
            self.skills = skills
            self.discoverRepos = discoverRepos
            self.updateCheckedAt = updateCheckedAt
            self.companionOptOuts = companionOptOuts
        }

        private enum CodingKeys: String, CodingKey {
            case schemaVersion, skills, discoverRepos, updateCheckedAt, companionOptOuts
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(schemaVersion, forKey: .schemaVersion)
            try c.encode(skills, forKey: .skills)
            try c.encode(discoverRepos, forKey: .discoverRepos)
            try c.encodeIfPresent(updateCheckedAt, forKey: .updateCheckedAt)
            if !companionOptOuts.isEmpty {
                try c.encode(companionOptOuts, forKey: .companionOptOuts)
            }
        }

        private struct LossySkill: Decodable {
            let skill: Skill?

            init(from decoder: Decoder) throws {
                skill = try? Skill(from: decoder)
            }
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
            let entries = try c.decodeIfPresent([LossySkill].self, forKey: .skills) ?? []
            self.skills = SkillsStore.deduplicatedByDirectory(entries.compactMap(\.skill))
            // Absent means "never configured" and seeds the defaults; an empty
            // array means the user cleared the list and is left empty.
            self.discoverRepos = try c.decodeIfPresent([String].self, forKey: .discoverRepos)
                ?? SkillsStore.defaultDiscoverRepos
            self.updateCheckedAt = try? c.decodeIfPresent(Date.self, forKey: .updateCheckedAt)
            self.companionOptOuts = (try? c.decodeIfPresent([String].self, forKey: .companionOptOuts)) ?? []
        }
    }

    private let fileURL: URL
    private let baseDirectory: URL
    private var cache: Storage?
    private var mutationRevision: UInt64 = 0

    public struct Snapshot: Sendable {
        public let skills: [Skill]
        public let revision: UInt64
    }

    public init(homeDirectory: String = RealHomeDirectory.path) {
        self.fileURL = VibeBarLocalStore.skillsStoreURL(homeDirectory: homeDirectory)
        self.baseDirectory = VibeBarLocalStore.baseDirectory(homeDirectory: homeDirectory)
    }

    public func all() -> [Skill] {
        loaded().skills
    }

    public func snapshot() -> Snapshot {
        Snapshot(skills: loaded().skills, revision: mutationRevision)
    }

    // MARK: - Discovery repositories

    /// The configured list, as typed. Invalid entries are filtered by
    /// `discoverRepoRefs()` rather than dropped from the file.
    public func discoverRepos() -> [String] {
        loaded().discoverRepos
    }

    public func discoverRepoRefs() -> [SkillRepoRef] {
        var seen = Set<String>()
        return discoverRepos().compactMap(SkillRepoRef.init).filter {
            seen.insert($0.descriptor.lowercased()).inserted
        }
    }

    /// Replaces the list, keeping only well-formed references in canonical
    /// `owner/repo[@branch]` form and dropping case-insensitive duplicates.
    public func setDiscoverRepos(_ repos: [String]) throws {
        var seen = Set<String>()
        let normalized = repos.compactMap(SkillRepoRef.init)
            .map(\.descriptor)
            .filter { seen.insert($0.lowercased()).inserted }
        var storage = loaded()
        storage.discoverRepos = normalized
        try save(storage)
    }

    /// Returns `false` when `raw` is malformed or already listed.
    @discardableResult
    public func addDiscoverRepo(_ raw: String) throws -> Bool {
        guard let ref = SkillRepoRef(raw) else { return false }
        var storage = loaded()
        let existing = Set(storage.discoverRepos.map { $0.lowercased() })
        guard !existing.contains(ref.descriptor.lowercased()) else { return false }
        storage.discoverRepos.append(ref.descriptor)
        try save(storage)
        return true
    }

    @discardableResult
    public func removeDiscoverRepo(_ raw: String) throws -> Bool {
        let needle = (SkillRepoRef(raw)?.descriptor ?? raw).lowercased()
        var storage = loaded()
        let remaining = storage.discoverRepos.filter { $0.lowercased() != needle }
        guard remaining.count != storage.discoverRepos.count else { return false }
        storage.discoverRepos = remaining
        try save(storage)
        return true
    }

    public func skill(with id: SkillID) -> Skill? {
        all().first { $0.id == id }
    }

    public func skill(directory: String) -> Skill? {
        all().first { $0.directory == directory }
    }

    /// Writes `skill`, replacing the row with the same id — or, when the
    /// skill's provenance changed (a lock file rewritten by another installer
    /// turned `owner/repo:x` into `local:x`), the row holding the same
    /// directory. One directory is one row: `installedSkills()` keys native
    /// state by directory and every app-side link is named after it, so a
    /// second row for the same directory is never a second skill. App
    /// materializations the displaced row knew and the new one does not are
    /// carried over rather than dropped.
    public func upsert(_ skill: Skill) throws {
        var storage = loaded()
        var next = skill
        let displaced = storage.skills.filter { $0.id != skill.id && $0.directory == skill.directory }
        for old in displaced {
            for (app, materialization) in old.apps
            where next.apps[app] == nil && Self.mayInherit(materialization, into: next) {
                next.apps[app] = materialization
            }
        }
        storage.skills.removeAll { $0.id != skill.id && $0.directory == skill.directory }
        if let index = storage.skills.firstIndex(where: { $0.id == skill.id }) {
            storage.skills[index] = next
        } else {
            storage.skills.append(next)
        }
        try save(storage)
    }

    /// Atomically applies one filesystem poll. Any store mutation since the
    /// poll's snapshot — even an ABA write of an equal materialization — makes
    /// the whole proposal stale; the caller gets current rows and retries from
    /// fresh disk evidence on its next pass.
    ///
    /// `contentHashBackfills` records the shared copy's hash for rows an older
    /// build left without one. It only ever fills a gap: a row that gained a
    /// hash by any other route keeps it.
    public func applyReconciliation(
        expectedRevision: UInt64,
        appsBySkill: [SkillID: [SkillAppTarget: SkillMaterialization]],
        contentHashBackfills: [SkillID: String] = [:]
    ) throws -> [Skill] {
        var storage = loaded()
        guard mutationRevision == expectedRevision else { return storage.skills }
        for index in storage.skills.indices {
            let id = storage.skills[index].id
            if let apps = appsBySkill[id] { storage.skills[index].apps = apps }
            if storage.skills[index].contentHash == nil, let hash = contentHashBackfills[id] {
                storage.skills[index].contentHash = hash
            }
        }
        guard !appsBySkill.isEmpty || !contentHashBackfills.isEmpty else { return storage.skills }
        try save(storage)
        return storage.skills
    }

    func tidySkills() throws -> [Skill] {
        try tidyRegistryData().map { try JSONDecoder().decode(Storage.self, from: $0).skills } ?? []
    }

    /// Keeps a tidy item's disk transaction and registry write in one actor
    /// turn. It also checks the current file, since another process may have
    /// updated the registry since the last inventory.
    func tidyMutation<Result: Sendable>(
        directory: String,
        _ mutate: @Sendable (Skill?) throws -> (Result, Skill?)
    ) throws -> Result {
        let original = try tidyRegistryData()
        var storage = try original.map { try JSONDecoder().decode(Storage.self, from: $0) } ?? Storage(skills: [])
        let current = storage.skills.first { $0.directory == directory }
        let (result, replacement) = try mutate(current)
        guard try tidyRegistryData() == original else { throw SkillResolutionError.contentChanged }
        if current != replacement {
            storage.skills.removeAll { $0.directory == directory }
            if let replacement { storage.skills.append(replacement) }
            try save(storage)
        } else {
            cache = storage
            mutationRevision &+= 1
        }
        return result
    }

    private func tidyRegistryData() throws -> Data? {
        let home = baseDirectory.deletingLastPathComponent().path
        try SkillFileSystem.validateExistingDirectoryAncestors(fileURL, homeDirectory: home)
        switch SkillFileSystem.presence(of: fileURL) {
        case .absent: return nil
        case .present(.regularFile): return try Data(contentsOf: fileURL)
        default: throw SkillTidyFailure.unavailable
        }
    }

    // MARK: - Update checks

    public func updateCheckedAt() -> Date? {
        loaded().updateCheckedAt
    }

    public func setUpdateCheckedAt(_ date: Date) throws {
        var storage = loaded()
        storage.updateCheckedAt = date
        try save(storage)
    }

    /// Writes `record` as the upstream baseline of the row `id`, but only
    /// while that row still carries `expected`. An update check reads the
    /// record, goes to the network, and comes back: an install, update, or
    /// uninstall that landed meanwhile wins, and the check's now-stale
    /// conclusion is dropped. Touches nothing else on the row.
    @discardableResult
    public func setUpstream(
        _ record: SkillUpstreamRecord,
        for id: SkillID,
        expected: SkillUpstreamRecord?
    ) throws -> Bool {
        var storage = loaded()
        guard
            let index = storage.skills.firstIndex(where: { $0.id == id }),
            !storage.skills[index].isLinked,
            storage.skills[index].upstream == expected
        else { return false }
        guard storage.skills[index].upstream != record else { return true }
        storage.skills[index].upstream = record
        try save(storage)
        return true
    }

    // MARK: - Companion skills

    /// Companion skills the user uninstalled. The launch sync never puts
    /// one of these back.
    public func companionOptOuts() -> Set<String> {
        Set(loaded().companionOptOuts)
    }

    public func addCompanionOptOut(_ directory: String) throws {
        var storage = loaded()
        guard !storage.companionOptOuts.contains(directory) else { return }
        storage.companionOptOuts.append(directory)
        storage.companionOptOuts.sort()
        try save(storage)
    }

    public func removeCompanionOptOut(_ directory: String) throws {
        var storage = loaded()
        guard storage.companionOptOuts.contains(directory) else { return }
        storage.companionOptOuts.removeAll { $0 == directory }
        try save(storage)
    }

    @discardableResult
    public func remove(id: SkillID) throws -> Bool {
        var storage = loaded()
        guard let index = storage.skills.firstIndex(where: { $0.id == id }) else { return false }
        storage.skills.remove(at: index)
        try save(storage)
        return true
    }

    public func replaceAll(_ skills: [Skill]) throws {
        var storage = loaded()
        storage.skills = skills
        try save(storage)
    }

    /// Drops the in-memory copy so the next read re-reads the file. Only
    /// needed when something outside this actor rewrote it.
    public func invalidate() {
        cache = nil
        mutationRevision &+= 1
    }

    private func loaded() -> Storage {
        if let cache { return cache }
        let storage = Self.load(from: fileURL)
        cache = storage
        return storage
    }

    private func save(_ storage: Storage) throws {
        var next = storage
        next.schemaVersion = Self.currentSchemaVersion
        next.skills = Self.deduplicatedByDirectory(next.skills)
        next.skills.sort { $0.directory.utf8.lexicographicallyPrecedes($1.directory.utf8) }
        try VibeBarLocalStore.writeJSON(next, to: fileURL, base: baseDirectory)
        cache = next
        mutationRevision &+= 1
    }

    /// Collapses rows that share a directory, keeping the most recently
    /// touched one and folding the others' app materializations into it.
    ///
    /// Older builds appended a fresh `local:` row when an import scan
    /// reported a directory under a different id than the one on file, and
    /// the resulting pair crashed every page load. The file is healed here so
    /// that reading it is enough; the next save writes the collapsed form.
    static func deduplicatedByDirectory(_ skills: [Skill]) -> [Skill] {
        var byDirectory: [String: Skill] = [:]
        var order: [String] = []
        for skill in skills {
            guard let existing = byDirectory[skill.directory] else {
                byDirectory[skill.directory] = skill
                order.append(skill.directory)
                continue
            }
            let (winner, loser) = touched(skill) > touched(existing) ? (skill, existing) : (existing, skill)
            var merged = winner
            for (app, materialization) in loser.apps
            where merged.apps[app] == nil && mayInherit(materialization, into: merged) {
                merged.apps[app] = materialization
            }
            byDirectory[skill.directory] = merged
        }
        return order.compactMap { byDirectory[$0] }
    }

    /// A linked row records only links to the shared path. A copy a
    /// displaced owned row made is not a projection of the link — carrying
    /// it over would make the link look projected through a folder its
    /// materialization refuses to touch.
    private static func mayInherit(_ materialization: SkillMaterialization, into row: Skill) -> Bool {
        !row.isLinked || materialization.method == .symlink
    }

    private static func touched(_ skill: Skill) -> Date {
        max(skill.updatedAt ?? .distantPast, skill.installedAt)
    }

    private static func load(from url: URL) -> Storage {
        guard
            let data = try? Data(contentsOf: url),
            let storage = try? JSONDecoder().decode(Storage.self, from: data)
        else {
            return Storage(skills: [])
        }
        return storage
    }
}

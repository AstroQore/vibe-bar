import Darwin
import Foundation

/// When the engine should get out of the way (§ 5: "yields under battery or
/// thermal pressure, like the session index").
public struct MemoryPressureProbe: Sendable {
    public let shouldYield: @Sendable () -> Bool

    public init(shouldYield: @escaping @Sendable () -> Bool) {
        self.shouldYield = shouldYield
    }

    /// Low Power Mode, or serious / critical thermal state.
    public static let system = MemoryPressureProbe {
        let info = ProcessInfo.processInfo
        return info.isLowPowerModeEnabled
            || info.thermalState == .serious
            || info.thermalState == .critical
    }

    public static let never = MemoryPressureProbe { false }
}

public struct MemoryEngineConfiguration: Sendable {
    public var vaultID: String
    public var vaultRoot: URL
    /// `~/.vibebar/memory/<vault id>/`.
    public var sidecarDirectory: URL
    public var deviceID: String
    public var judge: any MemoryJudge
    public var embedder: (any MemoryEmbedder)?
    public var now: @Sendable () -> Date
    public var pressure: MemoryPressureProbe
    /// Files parsed per index transaction.
    public var batchSize: Int
    var skillsHomeDirectory = RealHomeDirectory.path

    public init(
        vaultID: String,
        vaultRoot: URL,
        sidecarDirectory: URL,
        deviceID: String,
        judge: any MemoryJudge = MemoryRuleJudge(),
        embedder: (any MemoryEmbedder)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        pressure: MemoryPressureProbe = .system,
        batchSize: Int = 64
    ) {
        self.vaultID = vaultID
        self.vaultRoot = vaultRoot
        self.sidecarDirectory = sidecarDirectory
        self.deviceID = deviceID
        self.judge = judge
        self.embedder = embedder
        self.now = now
        self.pressure = pressure
        self.batchSize = max(1, batchSize)
    }
}

/// The domain part of a `scope` argument (§ 7): `"company"` keeps only that
/// segregated domain, `"-company"` leaves it out. Any other value is a
/// front-matter scope (`global`, `project:<slug>`, …) and filters on that.
public struct MemoryScopeFilter: Sendable, Equatable {
    public var onlyDomain: String?
    public var excludedDomains: Set<String> = []
    public var frontMatterScope: String?

    public init(onlyDomain: String? = nil, excludedDomains: Set<String> = [], frontMatterScope: String? = nil) {
        self.onlyDomain = onlyDomain
        self.excludedDomains = excludedDomains
        self.frontMatterScope = frontMatterScope
    }

    public static func parse(_ scope: String?, domains: [String]) -> MemoryScopeFilter {
        guard let raw = scope?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return MemoryScopeFilter() }
        if raw.hasPrefix("-") {
            let name = String(raw.dropFirst())
            return MemoryScopeFilter(excludedDomains: [name])
        }
        if domains.contains(raw) { return MemoryScopeFilter(onlyDomain: raw) }
        return MemoryScopeFilter(frontMatterScope: raw)
    }

    public func admits(_ record: MemoryNoteRecord) -> Bool {
        if let onlyDomain, record.domain != onlyDomain { return false }
        if let domain = record.domain, excludedDomains.contains(domain) { return false }
        if let frontMatterScope, record.scope != frontMatterScope { return false }
        return true
    }
}

public struct MemoryIndexReport: Sendable, Equatable {
    public var scanned = 0
    public var parsed = 0
    public var removed = 0
    public var cancelled = false
    public var paused = false
    /// Another pass was already running; this call only asked it to go
    /// again, so the report says nothing about the vault.
    public var deferred = false

    public init(scanned: Int = 0, parsed: Int = 0, removed: Int = 0, cancelled: Bool = false, paused: Bool = false, deferred: Bool = false) {
        self.scanned = scanned
        self.parsed = parsed
        self.removed = removed
        self.cancelled = cancelled
        self.paused = paused
        self.deferred = deferred
    }
}

/// `state.json` (§ 5).
public struct MemoryEngineState: Codable, Equatable, Sendable {
    public var lastFullScan: Date?
    public var lastBrief: Date?
    public var lastBriefDay: String?
    public var lastMaintenance: Date?
    /// Writes started and not finished (an interruption leaves them here for
    /// `memory.review`).
    public var pendingWrites: [String] = []
    /// When this Mac last claimed `generator` automatically and still holds
    /// that claim (§ 12): an automatic claim another Mac made later, under
    /// a sync delay, yields to it.
    public var generatorClaimedAt: String?

    public init() {}
}

/// The memory engine for one bound vault: index, retrieval, the write
/// pipeline and lifecycle (`docs/memory-engine.md`).
///
/// One actor per vault, and the only writer on this Mac (§ 9 step 6): every
/// write goes through `serializedWrite`, so tool calls from several agents
/// queue rather than race. Indexing runs in batches that `await` between
/// them, so reads interleave with a long first index instead of waiting it
/// out.
public actor MemoryEngine {
    public let configuration: MemoryEngineConfiguration
    let files: MemoryVaultFiles
    var index: MemoryIndexDatabase
    let usage: MemoryUsageDatabase?
    var corrections: MemoryCorrectionStore?
    var correctionStoreUnavailable = false
    private(set) var vaultConfig: MemoryVaultConfig
    var clock: MemoryClock
    private(set) var state: MemoryEngineState
    private var reconcileRunning = false
    private var reconcileRequested = false
    /// A rebuild asked for while a pass was running: the running loop swaps
    /// the index between passes instead of under its own feet.
    private var rebuildRequested = false
    var writeTail: Task<Void, Never>?
    /// Counts index files swapped in by `replaceIndexFile`: with the index's
    /// own `revision`, it names the index state a browse answer is for.
    private(set) var indexEpoch: UInt64 = 0
    /// The Workbench browse catalogs (`MemoryBrowse.swift`), per revision.
    var browseCache = MemoryBrowseCache()
    var contextSkills: (expires: ContinuousClock.Instant, entries: [SharedSkillDiscovery])?

    public enum OpenError: Error, LocalizedError {
        case vaultNotReady(String)
        case indexUnavailable

        public var errorDescription: String? {
            switch self {
            case let .vaultNotReady(why): return why
            case .indexUnavailable: return "The memory index could not be opened."
            }
        }
    }

    public init(configuration: MemoryEngineConfiguration) throws {
        self.configuration = configuration
        files = MemoryVaultFiles(root: configuration.vaultRoot)
        guard let data = FileManager.default.contents(
            atPath: configuration.vaultRoot.appendingPathComponent(MemoryVaultPaths.configPath).path
        ), let config = MemoryVaultConfig(data: data), config.isFormat2 else {
            throw OpenError.vaultNotReady("The vault has no format 2 _system/memory.json.")
        }
        vaultConfig = config
        clock = MemoryClock(timeZone: config.timeZone, now: configuration.now)
        try? FileManager.default.createDirectory(
            at: configuration.sidecarDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        Self.removeSwapLeftovers(in: configuration.sidecarDirectory)
        guard let database = MemoryIndexDatabase(
            url: configuration.sidecarDirectory.appendingPathComponent("index.sqlite3")
        ) else { throw OpenError.indexUnavailable }
        index = database
        usage = MemoryUsageDatabase(
            url: configuration.sidecarDirectory.appendingPathComponent("usage.sqlite3"), now: configuration.now()
        )
        state = Self.loadState(configuration.sidecarDirectory)
        let correctionsURL = configuration.sidecarDirectory.appendingPathComponent(MemoryCorrectionStore.fileName)
        if FileManager.default.fileExists(atPath: correctionsURL.path) {
            let store = MemoryCorrectionStore(url: correctionsURL)
            try? store?.maintain(at: configuration.now())
            corrections = store
            correctionStoreUnavailable = store == nil
        }
    }

    // MARK: State

    private static func stateURL(_ directory: URL) -> URL { directory.appendingPathComponent("state.json") }

    private static func loadState(_ directory: URL) -> MemoryEngineState {
        guard let data = try? Data(contentsOf: stateURL(directory)) else { return MemoryEngineState() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(MemoryEngineState.self, from: data)) ?? MemoryEngineState()
    }

    func updateState(_ change: (inout MemoryEngineState) -> Void) {
        change(&state)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(state) {
            try? data.write(to: Self.stateURL(configuration.sidecarDirectory), options: .atomic)
        }
    }

    public func currentState() -> MemoryEngineState { state }
    public func currentVaultConfig() -> MemoryVaultConfig { vaultConfig }
    public var isGenerator: Bool { vaultConfig.generator == configuration.deviceID }

    /// Tests only: runs between deciding on `_system/memory.json` and
    /// re-checking it before the write, to stage a concurrent change.
    var configWriteHook: (@Sendable () -> Void)?
    func setConfigWriteHook(_ hook: (@Sendable () -> Void)?) { configWriteHook = hook }

    /// Re-reads `_system/memory.json`. `false` when it is gone or no longer
    /// format 2 — the engine then pauses rather than guessing.
    @discardableResult
    func reloadVaultConfig() -> Bool {
        guard let text = try? files.read(MemoryVaultPaths.configPath),
              let config = MemoryVaultConfig(data: Data(text.utf8)), config.isFormat2
        else { return false }
        vaultConfig = config
        clock = MemoryClock(timeZone: config.timeZone, now: configuration.now)
        return true
    }

    // MARK: Indexing

    private struct FileEntry {
        let path: String
        let mtimeNs: Int64
        let size: Int64
        let folderClass: MemoryFolderClass
    }

    /// Walks the vault and brings the index in line with it: new and changed
    /// files (by size and mtime) are parsed, vanished ones removed. Batches
    /// commit separately, so an interrupted first index resumes where it
    /// stopped — the next run skips every file already recorded.
    @discardableResult
    public func reconcile() async -> MemoryIndexReport {
        if reconcileRunning {
            reconcileRequested = true
            return MemoryIndexReport(deferred: true)
        }
        reconcileRunning = true
        defer { reconcileRunning = false }
        var report = MemoryIndexReport()
        repeat {
            reconcileRequested = false
            if rebuildRequested {
                rebuildRequested = false
                replaceIndexFile()
            }
            report = await reconcileOnce()
        } while reconcileRequested && !report.cancelled && !report.paused
        return report
    }

    private func reconcileOnce() async -> MemoryIndexReport {
        var report = MemoryIndexReport()
        guard reloadVaultConfig() else {
            report.paused = true
            return report
        }
        let started = Date()
        let entries = walk()
        report.scanned = entries.count
        let known = index.fileStates()
        let present = Set(entries.map(\.path))
        let removed = known.keys.filter { !present.contains($0) }
        if !removed.isEmpty {
            index.begin()
            for path in removed { index.delete(path: path) }
            index.commit()
            report.removed = removed.count
        }
        // A file whose bytes did not move can still change class when the
        // user edits `restricted` or `cold` in memory.json; the class (and
        // the domain derived from it) comes from the path and the config, so
        // patch the stored record rather than re-reading the note.
        let reclassified = entries.filter { entry in
            guard let state = known[entry.path],
                  state.mtimeNs == entry.mtimeNs, state.size == entry.size
            else { return false }
            return state.folderClass != entry.folderClass
        }
        if !reclassified.isEmpty {
            index.begin()
            for entry in reclassified { index.updateFolderClass(path: entry.path, to: entry.folderClass) }
            index.commit()
        }
        // Cold folders are indexed lazily: after everything else.
        let changed = entries.filter { entry in
            guard let state = known[entry.path] else { return true }
            return state.mtimeNs != entry.mtimeNs || state.size != entry.size
        }
        .sorted { ($0.folderClass == .cold ? 1 : 0, $0.path) < ($1.folderClass == .cold ? 1 : 0, $1.path) }

        var offset = 0
        while offset < changed.count {
            if Task.isCancelled {
                report.cancelled = true
                break
            }
            while configuration.pressure.shouldYield() {
                if Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            let batch = changed[offset..<min(offset + configuration.batchSize, changed.count)]
            index.begin()
            for entry in batch {
                guard let text = try? files.read(entry.path) else { continue }
                let note = MemoryNoteParser.parse(relativePath: entry.path, text: text, folderClass: entry.folderClass)
                index.upsert(note, mtimeNs: entry.mtimeNs, fileSize: entry.size)
                report.parsed += 1
            }
            index.commit()
            offset += batch.count
            await Task.yield()
        }
        if !report.cancelled {
            updateState { $0.lastFullScan = configuration.now() }
        }
        SafeLog.info(
            "Memory index: \(report.scanned) files, \(report.parsed) parsed, \(report.removed) removed in "
                + "\(Int(Date().timeIntervalSince(started) * 1000)) ms"
        )
        return report
    }

    /// Every `.md` outside dot-folders and `_system/`, not through links.
    private func walk() -> [FileEntry] {
        var result: [FileEntry] = []
        forEachMarkdownFile { relative, info in
            let folderClass = vaultConfig.folderClass(ofRelativePath: relative)
            guard folderClass != .system, !vaultConfig.isDomainBrief(relative) else { return }
            let mtime = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
            result.append(FileEntry(path: relative, mtimeNs: mtime, size: Int64(info.st_size), folderClass: folderClass))
        }
        return result
    }

    /// Every regular `.md` file under the vault root as it is on disk now,
    /// `_system/` included, dot-folders and dot-files left out, never
    /// through a symbolic link: its vault-relative path and `lstat`.
    private func forEachMarkdownFile(_ visit: (String, stat) -> Void) {
        guard let rootPath = try? files.canonicalRoot() else { return }
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return }
        let prefix = rootPath + "/"
        for case let url as URL in enumerator {
            let path = url.path
            guard path.hasPrefix(prefix), url.pathExtension.lowercased() == "md" else { continue }
            let relative = String(path.dropFirst(prefix.count))
            guard !MemoryVaultPaths.hasDotComponent(relative) else { continue }
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            visit(relative, info)
        }
    }

    /// The vault-relative paths of every `.md` on disk whose basename has
    /// the link key `key` (case-insensitive, as `[[links]]` resolve), the
    /// index notwithstanding: a file Obsidian or Sync wrote since the last
    /// scan counts. A full walk, run on the engine's actor, never the main
    /// one; only hub creation calls it.
    func markdownFilesOnDisk(linkKey key: String) -> [String] {
        var matches: [String] = []
        forEachMarkdownFile { relative, _ in
            if MemoryMarkdown.linkKey(relative) == key { matches.append(relative) }
        }
        return matches.sorted()
    }

    /// Re-reads one file right after the engine wrote it.
    func reindex(path: String) {
        guard let rootPath = try? files.canonicalRoot() else { return }
        var info = stat()
        guard lstat(rootPath + "/" + path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let text = try? files.read(path) else {
            index.delete(path: path)
            return
        }
        let mtime = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        let note = MemoryNoteParser.parse(
            relativePath: path, text: text, folderClass: vaultConfig.folderClass(ofRelativePath: path)
        )
        index.begin()
        index.upsert(note, mtimeNs: mtime, fileSize: Int64(info.st_size))
        index.commit()
    }

    /// Deletes `index.sqlite3` and builds it again from the vault (§ 1
    /// principle 2: the index is a cache).
    @discardableResult
    public func rebuildIndex() async -> MemoryIndexReport {
        // Never swap the database under a running pass: ask it to rebuild
        // before its next round, like a coalesced reconcile.
        if reconcileRunning {
            rebuildRequested = true
            reconcileRequested = true
            return MemoryIndexReport(deferred: true)
        }
        replaceIndexFile()
        return await reconcile()
    }

    /// Prefix of the placeholder database `replaceIndexFile` opens while
    /// the old index is removed. It lives in the sidecar directory, never
    /// the system temp folder: the engine writes only under
    /// `~/.vibebar/memory/` and the bound vault.
    static let swapFilePrefix = "index-swap-"

    private func replaceIndexFile() {
        let directory = configuration.sidecarDirectory
        let url = directory.appendingPathComponent("index.sqlite3")
        // Swap in a throwaway handle first so the old file can be removed.
        let scratch = directory.appendingPathComponent("\(Self.swapFilePrefix)\(UUID().uuidString).sqlite3")
        indexEpoch &+= 1
        browseCache = MemoryBrowseCache()
        if let placeholder = MemoryIndexDatabase(url: scratch) { index = placeholder }
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        // Should the fresh index fail to open, the placeholder stays in use
        // and the next launch clears it.
        guard let fresh = MemoryIndexDatabase(url: url) else { return }
        indexEpoch &+= 1
        index = fresh
        Self.removeSwapLeftovers(in: directory)
    }

    /// Removes placeholder databases (and their -wal/-shm) left by an
    /// interrupted swap. The current index is never one of them.
    static func removeSwapLeftovers(in directory: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(swapFilePrefix) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    public func noteCount() -> Int { index.noteCount() }

    // MARK: Lookup

    func classes(includeCold: Bool) -> Set<MemoryFolderClass> {
        includeCold ? [.normal, .segregated, .cold] : [.normal, .segregated]
    }

    /// A note by id (or basename), never one in `_system/`.
    func record(handle: String) -> MemoryNoteRecord? {
        let trimmed = handle.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return index.records(handle: trimmed).first { $0.folderClass != .system }
    }

    func link(_ path: String) -> String {
        MemoryFormatting.obsidianLink(vaultID: configuration.vaultID, path: path)
    }

    func item(
        record: MemoryNoteRecord, chunk: MemoryChunk?, score: Double, extraFlags: [String] = [], matched: [String] = []
    ) -> MemorySearchItem {
        let trust = MemoryFormatting.trust(for: record, clock: clock)
        var flags = extraFlags
        if record.folderClass == .cold { flags.append("archive") }
        if trust.stale { flags.append("stale") }
        if record.statusValue == .candidate { flags.append("candidate") }
        if record.statusValue == .superseded { flags.append("superseded") }
        if record.pinned { flags.append("pinned") }
        if record.isHub { flags.append("hub") }
        var result = MemorySearchItem(
            id: record.handle,
            title: record.title,
            path: record.path,
            kind: record.kind,
            scope: record.scope,
            status: record.status,
            heading: chunk?.heading ?? "",
            text: chunk?.text ?? "",
            trust: trust.tag,
            link: link(record.path),
            flags: flags,
            score: score
        )
        result.matched = matched
        return result
    }

    func recordHits(_ handles: [String]) {
        usage?.record(notes: handles, device: configuration.deviceID, at: configuration.now())
    }

    public func usageCounts() -> [String: Int] { usage?.counts() ?? [:] }
}

import Foundation

/// One vault Obsidian has registered (`obsidian.json` → `vaults`).
public struct MemoryVaultCandidate: Hashable, Sendable, Identifiable {
    public let id: String
    public let path: String
    public let lastOpened: Date?
    public let isOpen: Bool

    public var name: String { (path as NSString).lastPathComponent }
}

/// Reads Obsidian's vault registry (§ 2). Read-only: Vibe Bar never writes
/// Obsidian's own files.
public enum MemoryVaultRegistry {
    /// `~/Library/Application Support/obsidian/obsidian.json`, under the
    /// injected home (demo mode redirects `RealHomeDirectory`, so a demo
    /// never sees the real registry).
    public static func registryURL(homeDirectory: String = RealHomeDirectory.path) -> URL {
        URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent("Library/Application Support/obsidian/obsidian.json")
    }

    public static func load(from url: URL) -> [MemoryVaultCandidate] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return parse(data)
    }

    public static func parse(_ data: Data) -> [MemoryVaultCandidate] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let vaults = object["vaults"] as? [String: Any]
        else { return [] }
        return vaults.compactMap { id, value -> MemoryVaultCandidate? in
            guard let entry = value as? [String: Any],
                  let path = entry["path"] as? String, path.hasPrefix("/"),
                  isSafeVaultID(id)
            else { return nil }
            let ts = (entry["ts"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
            let open = (entry["open"] as? Bool) ?? false
            return MemoryVaultCandidate(id: id, path: path, lastOpened: ts, isOpen: open)
        }
        .sorted { ($0.lastOpened ?? .distantPast) > ($1.lastOpened ?? .distantPast) }
    }

    /// A vault id becomes a folder name under `~/.vibebar/memory/`, so it
    /// must be a single safe path component. Obsidian's are 16 hex digits.
    public static func isSafeVaultID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64
            && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
}

/// Where a binding stands (§ 2).
public enum MemoryBindingState: Equatable, Sendable {
    case unbound
    /// `_system/memory.json` with `"format": 2`.
    case ready(MemoryVaultCandidate, MemoryVaultConfig)
    /// No Markdown outside dot-folders: initialise is offered.
    case initialisable(MemoryVaultCandidate)
    /// Notes in another shape. Only reported: migration is a separate tool.
    case needsMigration(MemoryVaultCandidate, reason: String)
    /// The id left the registry, or the folder is gone. The engine pauses.
    case missing(vaultID: String, path: String, reason: MissingReason)

    public enum MissingReason: String, Sendable {
        case notInRegistry
        case pathMissing
        case pathChanged
        case outsideDemoHome
    }

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    /// The registry entry behind a state that has one.
    public var candidate: MemoryVaultCandidate? {
        switch self {
        case let .ready(candidate, _), let .initialisable(candidate), let .needsMigration(candidate, _):
            return candidate
        case .unbound, .missing:
            return nil
        }
    }
}

public enum MemoryBindingEvaluator {
    /// - Parameter allowedRoot: when set (demo mode), a vault outside it is
    ///   treated as missing, so a demo can only ever bind a synthetic vault.
    public static func evaluate(
        binding: MemoryVaultBindingSettings?,
        registry: [MemoryVaultCandidate],
        allowedRoot: String? = nil,
        fileManager: FileManager = .default
    ) -> MemoryBindingState {
        guard let binding else { return .unbound }
        guard let candidate = registry.first(where: { $0.id == binding.vaultID }) else {
            return .missing(vaultID: binding.vaultID, path: binding.path, reason: .notInRegistry)
        }
        if let allowedRoot, !isInside(candidate.path, root: allowedRoot) {
            return .missing(vaultID: binding.vaultID, path: binding.path, reason: .outsideDemoHome)
        }
        guard candidate.path == binding.path else {
            return .missing(vaultID: binding.vaultID, path: binding.path, reason: .pathChanged)
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .missing(vaultID: binding.vaultID, path: binding.path, reason: .pathMissing)
        }
        return classify(candidate, fileManager: fileManager)
    }

    /// `path` is `root` or lies under it once both are canonical: symbolic
    /// links resolved and `.`/`..` removed. A plain prefix test would let
    /// `<root>/linked-vault -> /elsewhere` or `<root>/../elsewhere` through.
    public static func isInside(_ path: String, root: String) -> Bool {
        let resolvedRoot = canonicalPath(root)
        let resolvedPath = canonicalPath(path)
        if resolvedPath == resolvedRoot { return true }
        return resolvedPath.hasPrefix(resolvedRoot == "/" ? "/" : resolvedRoot + "/")
    }

    /// `realpath(3)` of `path`; for a path that does not exist (yet), the
    /// canonical form of its deepest existing ancestor with the remaining
    /// components applied, so `..` after a link still climbs the link's
    /// target, not its name.
    static func canonicalPath(_ path: String) -> String {
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let ns = path as NSString
        let parent = ns.deletingLastPathComponent
        let last = ns.lastPathComponent
        guard !parent.isEmpty, parent != path else { return path }
        let base = canonicalPath(parent)
        switch last {
        case "", ".": return base
        case "..": return (base as NSString).deletingLastPathComponent
        default: return base == "/" ? "/" + last : base + "/" + last
        }
    }

    public static func classify(_ candidate: MemoryVaultCandidate, fileManager: FileManager = .default) -> MemoryBindingState {
        let root = URL(fileURLWithPath: candidate.path, isDirectory: true)
        let configURL = root.appendingPathComponent(MemoryVaultPaths.configPath)
        if let data = fileManager.contents(atPath: configURL.path) {
            guard let config = MemoryVaultConfig(data: data) else {
                return .needsMigration(candidate, reason: "_system/memory.json is not a JSON object")
            }
            guard config.isFormat2 else {
                return .needsMigration(candidate, reason: "_system/memory.json declares format \(config.format.map(String.init) ?? "none"), not 2")
            }
            return .ready(candidate, config)
        }
        return containsMarkdown(root: root, fileManager: fileManager)
            ? .needsMigration(candidate, reason: "the vault has notes but no _system/memory.json")
            : .initialisable(candidate)
    }

    /// Any `.md` outside dot-folders. Stops at the first one.
    public static func containsMarkdown(root: URL, fileManager: FileManager = .default) -> Bool {
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return false }
        for case let url as URL in enumerator where url.pathExtension.lowercased() == "md" {
            return true
        }
        return false
    }
}

/// What a running engine's last reconcile says about the binding, and what
/// the memory tools may do because of it.
///
/// A pass that pauses (`_system/memory.json` deleted, unreadable or no longer
/// format 2) turns a `.ready` binding into the state the vault is actually in,
/// so the tools stop answering from the cached index; the engine and its
/// watcher stay up, and the next pass that succeeds makes it `.ready` again.
public enum MemoryEngineGate {
    public static func state(
        after report: MemoryIndexReport,
        current: MemoryBindingState,
        engineConfig: MemoryVaultConfig,
        fileManager: FileManager = .default
    ) -> MemoryBindingState {
        guard !report.deferred, let candidate = current.candidate else { return current }
        if report.paused {
            let actual = MemoryBindingEvaluator.classify(candidate, fileManager: fileManager)
            // Fixed again between the pass and this check: stay paused until
            // a pass has actually reloaded the config.
            if actual.isReady {
                return .needsMigration(candidate, reason: "_system/memory.json could not be read")
            }
            return actual
        }
        if report.cancelled { return current }
        return .ready(candidate, engineConfig)
    }

    public static func availability(
        engine: MemoryEngine?,
        state: MemoryBindingState,
        policy: MemoryMCPPolicy
    ) -> MemoryMCPAvailability {
        if let engine, state.isReady { return .ready(engine, policy) }
        switch state {
        case .unbound:
            return .unavailable("No Obsidian vault is bound. The user can bind one in Vibe Bar → Workbench → Memory.")
        case .initialisable:
            return .unavailable("The bound vault is not initialised yet. The user can initialise it in Vibe Bar → Workbench → Memory.")
        case let .needsMigration(_, reason):
            return .unavailable("The bound vault needs migrating to format 2 (\(reason)); memory is paused.")
        case let .missing(_, _, reason):
            return .unavailable("The bound vault is unavailable (\(reason.rawValue)); memory is paused.")
        case .ready:
            return .unavailable("The memory index is still opening. Try again in a moment.")
        }
    }
}

/// Initialise (§ 2): only for an empty vault. Writes the marker, the § 3
/// folders and the `_system/views/` files, all through `MemoryVaultFiles`.
public enum MemoryVaultInitializer {
    public static let folders = [
        MemoryVaultPaths.systemFolder,
        MemoryVaultPaths.viewsFolder,
        MemoryVaultPaths.hubsFolder,
        MemoryVaultPaths.notesFolder,
        MemoryVaultPaths.userFolder
    ]

    public static func initialise(
        vaultRoot: URL,
        deviceID: String,
        timeZone: TimeZone = .current,
        fileManager: FileManager = .default
    ) throws -> MemoryVaultConfig {
        guard !MemoryBindingEvaluator.containsMarkdown(root: vaultRoot, fileManager: fileManager) else {
            throw MemoryVaultWriteError("This vault already has notes. Initialise is only for an empty vault.")
        }
        guard !fileManager.fileExists(atPath: vaultRoot.appendingPathComponent(MemoryVaultPaths.configPath).path) else {
            throw MemoryVaultWriteError("This vault already has _system/memory.json.")
        }
        var config = MemoryVaultConfig(timezone: timeZone.identifier, generator: deviceID)
        let files = MemoryVaultFiles(root: vaultRoot)
        try files.write(config.encoded(), to: MemoryVaultPaths.configPath, target: .config, config: config, exclusive: true)
        // Folders listed in § 3 plus the restricted and cold ones it names.
        for folder in folders + config.restricted + config.cold {
            try files.createFolder(folder)
        }
        for view in MemoryVaultViews.all {
            let path = MemoryVaultPaths.viewsFolder + "/" + view.fileName
            try files.write(Data(view.contents.utf8), to: path, target: .view, config: config, exclusive: true)
        }
        config = MemoryVaultConfig(data: config.encoded()) ?? config
        return config
    }
}

/// The `.base` files shipped on initialise (§ 11). Obsidian Bases are YAML:
/// `filters`, then `views` with a `type`, `name` and column `order`. They are
/// kept deliberately small — plain files the user may edit or delete.
public enum MemoryVaultViews {
    public struct View: Sendable {
        public let fileName: String
        public let contents: String
    }

    public static let all: [View] = [
        View(fileName: "review-queue.base", contents: """
            # Generated by Vibe Bar on initialise. Edit or delete freely.
            # Candidates and notes flagged for review (see memory.review).
            filters:
              and:
                - file.ext == "md"
                - 'status == "candidate"'
            views:
              - type: table
                name: Review queue
                order:
                  - file.name
                  - kind
                  - scope
                  - updated

            """),
        View(fileName: "stale-notes.base", contents: """
            # Generated by Vibe Bar on initialise. Edit or delete freely.
            # Volatile notes; sort by `verified` to find the stale ones.
            filters:
              and:
                - file.ext == "md"
                - 'volatility == "volatile"'
            views:
              - type: table
                name: Stale notes
                order:
                  - file.name
                  - verified
                  - scope

            """),
        View(fileName: "by-project.base", contents: """
            # Generated by Vibe Bar on initialise. Edit or delete freely.
            # Active notes grouped by scope.
            filters:
              and:
                - file.ext == "md"
                - 'status == "active"'
            views:
              - type: table
                name: By project
                groupBy:
                  property: scope
                  direction: ASC
                order:
                  - file.name
                  - kind
                  - updated

            """)
    ]
}

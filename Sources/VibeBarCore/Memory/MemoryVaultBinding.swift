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
        if let allowedRoot, !(candidate.path == allowedRoot || candidate.path.hasPrefix(allowedRoot + "/")) {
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

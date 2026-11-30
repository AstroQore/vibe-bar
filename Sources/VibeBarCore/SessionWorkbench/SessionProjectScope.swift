import Foundation
import SQLite3

/// Where a session ran, as far as its project goes.
///
/// Three answers, kept apart on purpose: a session that ran in a project
/// folder, a session its harness started *outside* any project (a Codex
/// projectless chat, a Claude Desktop scratch workspace, an AntiGravity
/// "Outside of Project" conversation), and a session that recorded no
/// working directory at all — which says nothing about projects either way.
public enum SessionProjectPlacement: Hashable, Sendable {
    /// The session's working directory, as recorded.
    case project(String)
    /// Started outside a project, by the harness's own account.
    case projectless
    /// No working directory was recorded.
    case unknown
}

/// The facts the projectless decision reads beyond the session row itself.
///
/// Everything here is either derived from the home directory (the default
/// scratch roots each app uses) or read once, off the main actor, from the
/// harness's own settings (`SessionProjectlessSignalsLoader`). A row is
/// classified against a snapshot of this, never against the disk.
public struct SessionProjectlessSignals: Hashable, Sendable {
    public var homeDirectory: String
    /// Roots under which Codex Desktop creates a dated folder per chat
    /// outside a project: the configured `projectlessWorkspaceRoot` first,
    /// then every root Codex recorded for a past chat, then the built-in
    /// default `~/Documents/Codex`.
    public var codexProjectlessRoots: [String]
    /// Thread ids Codex Desktop itself lists as chats outside projects
    /// (`projectless-thread-ids` in its global state).
    public var codexProjectlessThreadIDs: Set<String>
    /// Projects the user assigned to sessions started outside any project
    /// (accepted project suggestions), by `SessionInsightKey`. Vibe Bar's
    /// own state — the session files are never touched.
    public var assignedProjects: [String: String] = [:]

    public init(
        homeDirectory: String,
        codexProjectlessRoots: [String] = [],
        codexProjectlessThreadIDs: Set<String> = []
    ) {
        self.homeDirectory = SessionProjectScope.normalized(homeDirectory)
        var roots: [String] = []
        for root in codexProjectlessRoots + [Self.codexDefaultRoot(homeDirectory: homeDirectory)] {
            let clean = SessionProjectScope.normalized(root)
            guard clean.hasPrefix("/"), clean != "/", !roots.contains(clean) else { continue }
            roots.append(clean)
        }
        self.codexProjectlessRoots = roots
        self.codexProjectlessThreadIDs = codexProjectlessThreadIDs
    }

    /// What is known without reading anything: the default roots only.
    public static func defaults(homeDirectory: String = RealHomeDirectory.path) -> Self {
        Self(homeDirectory: homeDirectory)
    }

    /// Codex Desktop's built-in default for "Folder for chats outside
    /// projects" (`projectlessWorkspaceRoot` unset): `~/Documents/Codex`.
    public static func codexDefaultRoot(homeDirectory: String) -> String {
        SessionProjectScope.normalized(homeDirectory) + "/Documents/Codex"
    }

    /// Claude Desktop's scratch workspaces live in its own `userData`
    /// directory, which the user cannot move.
    public var claudeScratchRoot: String {
        homeDirectory + "/Library/Application Support/Claude/scratch-workspaces"
    }

    /// AntiGravity's scratch folders, one per surface. The CLI (`agy`) runs
    /// a conversation started outside any folder in
    /// `~/.gemini/antigravity-cli/scratch`; the IDE surfaces keep the same
    /// directory beside their own data.
    public var antigravityScratchRoots: [String] {
        ["antigravity-cli", "antigravity", "antigravity-ide"].map { homeDirectory + "/.gemini/" + $0 + "/scratch" }
    }
}

/// The one place the Sessions page decides whether a session belongs to a
/// project. Pure: every input is the row and a signals snapshot.
///
/// Signals, most reliable first:
///
/// 1. What the harness itself recorded about the session — Codex Desktop's
///    list of projectless thread ids; an AntiGravity IDE conversation with
///    no workspace (its "Outside of Project" conversations).
/// 2. Whether the working directory sits in a folder an app creates for
///    work outside projects — Codex's configured (or remembered, or
///    default) projectless root, laid out `<root>/<YYYY-MM-DD>/<slug>`;
///    Claude Desktop's `scratch-workspaces/<a>/<b>/<scratch-…>`; AntiGravity's
///    `scratch` folders. These are facts about the folder, so they hold for
///    a session of any harness that ran there.
///
/// A folder that merely *looks* like one of those somewhere else on disk —
/// `~/code/Codex/2026-01-01/app` — is a project like any other: every root
/// is anchored, none is matched by its name alone.
public enum SessionProjectScope {
    public static func placement(
        for summary: SessionSummary,
        signals: SessionProjectlessSignals
    ) -> SessionProjectPlacement {
        if !signals.assignedProjects.isEmpty,
           let assigned = signals.assignedProjects[SessionInsightKey.of(summary)] {
            return .project(assigned)
        }
        let directory = summary.projectDir.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }

        switch summary.provider {
        case .codex:
            if signals.codexProjectlessThreadIDs.contains(summary.sessionID) { return .projectless }
        case .antigravity:
            // The IDE writes no workspace for an "Outside of Project"
            // conversation. The CLI's conversations often carry none either,
            // for no stated reason, so an empty CLI row stays unknown.
            if directory == nil, isAntigravityIDE(summary.providerVariant) { return .projectless }
        default:
            break
        }

        guard let directory else { return .unknown }
        if isProjectlessDirectory(directory, signals: signals) { return .projectless }
        return .project(directory)
    }

    /// Whether `path` is inside a folder an app made for work outside
    /// projects.
    public static func isProjectlessDirectory(_ path: String, signals: SessionProjectlessSignals) -> Bool {
        let clean = normalized(path)
        for root in signals.codexProjectlessRoots where isCodexProjectlessDirectory(clean, root: root) {
            return true
        }
        if let rest = components(of: clean, below: signals.claudeScratchRoot), rest.count >= 3 {
            // Claude's own test (`scratch-workspaces/<a>/<b>/<scratch>`):
            // three levels below the root, anything deeper is inside it.
            return true
        }
        for root in signals.antigravityScratchRoots where components(of: clean, below: root) != nil {
            return true
        }
        return false
    }

    /// `<root>/<YYYY-MM-DD>/<slug>[/…]` — the layout Codex Desktop creates
    /// for each chat outside a project.
    static func isCodexProjectlessDirectory(_ path: String, root: String) -> Bool {
        guard let rest = components(of: path, below: root), rest.count >= 2 else { return false }
        return isISODate(rest[0])
    }

    static func isAntigravityIDE(_ variant: String?) -> Bool {
        variant == "ide" || variant == "ide2"
    }

    /// The components of `path` strictly or exactly below `root`; nil when
    /// `path` is not inside it.
    static func components(of path: String, below root: String) -> [Substring]? {
        guard !root.isEmpty else { return nil }
        if path == root { return [] }
        guard path.hasPrefix(root + "/") else { return nil }
        return path.dropFirst(root.count + 1).split(separator: "/", omittingEmptySubsequences: true)
    }

    static func isISODate(_ text: Substring) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2 else { return false }
        return parts.allSatisfy { $0.allSatisfy(\.isASCII) && Int($0) != nil }
    }

    /// A lexical clean-up — repeated and trailing slashes, `.` and `..` —
    /// without touching the disk: this runs per row, and a symlink-resolving
    /// call would be a file-system round trip.
    public static func normalized(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return trimmed }
        var out: [Substring] = []
        for part in trimmed.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { _ = out.popLast(); continue }
            out.append(part)
        }
        return "/" + out.joined(separator: "/")
    }
}

// MARK: - Reading the signals

/// Reads the projectless signals from the harnesses' own settings. Every
/// read is read-only and best-effort: a missing or unreadable file means
/// "no signal from there", never an error.
///
/// - `~/.codex/config.toml`, table `[desktop]`, key `projectlessWorkspaceRoot`
///   — where Codex Desktop stores "Folder for chats outside projects". The
///   key is absent while the setting is at its default.
/// - `~/.codex/.codex-global-state.sqlite` (`settings`, scope `global`) —
///   `projectless-thread-ids` and the per-thread
///   `electron-owner-value:thread-workspace-root-hints:<owner>` map. Older
///   builds kept the same keys in `~/.codex/.codex-global-state.json`, which
///   is read only when the database is absent.
public enum SessionProjectlessSignalsLoader {
    public static func codexDirectory(homeDirectory: String) -> URL {
        URL(fileURLWithPath: homeDirectory, isDirectory: true).appendingPathComponent(".codex", isDirectory: true)
    }

    /// The files whose change invalidates a snapshot.
    public static func watchedFiles(homeDirectory: String) -> [URL] {
        let codex = codexDirectory(homeDirectory: homeDirectory)
        return [
            codex.appendingPathComponent("config.toml"),
            codex.appendingPathComponent(".codex-global-state.sqlite"),
            codex.appendingPathComponent(".codex-global-state.sqlite-wal"),
            codex.appendingPathComponent(".codex-global-state.json")
        ]
    }

    public static func load(homeDirectory: String) -> SessionProjectlessSignals {
        let codex = codexDirectory(homeDirectory: homeDirectory)
        var roots: [String] = []
        if let text = readText(codex.appendingPathComponent("config.toml"), limit: 4 * 1024 * 1024),
           let configured = codexConfiguredRoot(inConfigTOML: text) {
            roots.append(configured)
        }
        let state = codexGlobalState(codexDirectory: codex)
        roots.append(contentsOf: state.rootHints)
        return SessionProjectlessSignals(
            homeDirectory: homeDirectory,
            codexProjectlessRoots: roots,
            codexProjectlessThreadIDs: state.threadIDs
        )
    }

    // MARK: config.toml

    /// `projectlessWorkspaceRoot` from the `[desktop]` table (or a dotted
    /// `desktop.projectlessWorkspaceRoot` at the top level). A deliberately
    /// small reader: one string key, basic or literal quoting.
    public static func codexConfiguredRoot(inConfigTOML text: String) -> String? {
        var table: String? = ""
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") {
                if line.hasPrefix("[[") {
                    table = nil
                } else if let close = line.firstIndex(of: "]") {
                    table = line[line.index(after: line.startIndex)..<close]
                        .trimmingCharacters(in: .whitespaces)
                        .replacingOccurrences(of: "\"", with: "")
                } else {
                    table = nil
                }
                continue
            }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\"", with: "")
            let matches = (table == "desktop" && key == "projectlessWorkspaceRoot")
                || (table == "" && key == "desktop.projectlessWorkspaceRoot")
            guard matches else { continue }
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard let parsed = tomlString(value), parsed.hasPrefix("/") else { return nil }
            return parsed
        }
        return nil
    }

    static func tomlString(_ value: String) -> String? {
        guard let quote = value.first, quote == "\"" || quote == "'" else { return nil }
        var out = ""
        var escaping = false
        for character in value.dropFirst() {
            if quote == "\"", escaping {
                switch character {
                case "n": out.append("\n")
                case "t": out.append("\t")
                default: out.append(character)
                }
                escaping = false
                continue
            }
            if quote == "\"", character == "\\" { escaping = true; continue }
            if character == quote { return out }
            out.append(character)
        }
        return nil
    }

    // MARK: Global state

    struct CodexGlobalState: Equatable {
        var threadIDs: Set<String> = []
        var rootHints: [String] = []
    }

    static let threadIDsKey = "projectless-thread-ids"
    static let rootHintsKeyPrefix = "electron-owner-value:thread-workspace-root-hints:"

    static func codexGlobalState(codexDirectory: URL) -> CodexGlobalState {
        let database = codexDirectory.appendingPathComponent(".codex-global-state.sqlite")
        if FileManager.default.fileExists(atPath: database.path) {
            return globalState(fromDatabase: database) ?? CodexGlobalState()
        }
        let legacy = codexDirectory.appendingPathComponent(".codex-global-state.json")
        guard let data = try? Data(contentsOf: legacy, options: .mappedIfSafe),
              data.count <= 64 * 1024 * 1024,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return CodexGlobalState() }
        var values: [(key: String, value: Any)] = []
        for (key, value) in object where key == threadIDsKey || key.hasPrefix(rootHintsKeyPrefix) {
            values.append((key, value))
        }
        return state(from: values)
    }

    /// `settings(scope, key, value)` where `value` is JSON text. Opened
    /// read-only with a short busy timeout, like the other Codex stores.
    static func globalState(fromDatabase url: URL) -> CodexGlobalState? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let handle
        else {
            if handle != nil { sqlite3_close_v2(handle) }
            return nil
        }
        defer { sqlite3_close_v2(handle) }
        sqlite3_busy_timeout(handle, 100)
        let sql = "SELECT key, value FROM settings WHERE scope = 'global' AND (key = ?1 OR key LIKE ?2)"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            if statement != nil { sqlite3_finalize(statement) }
            return nil
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, threadIDsKey, -1, transient)
        sqlite3_bind_text(statement, 2, rootHintsKeyPrefix + "%", -1, transient)
        var values: [(key: String, value: Any)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let rawKey = sqlite3_column_text(statement, 0),
                  let rawValue = sqlite3_column_blob(statement, 1)
            else { continue }
            let key = String(cString: rawKey)
            let data = Data(bytes: rawValue, count: Int(sqlite3_column_bytes(statement, 1)))
            guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { continue }
            values.append((key, value))
        }
        return state(from: values)
    }

    static func state(from values: [(key: String, value: Any)]) -> CodexGlobalState {
        var out = CodexGlobalState()
        var hints: [String] = []
        for (key, value) in values {
            if key == threadIDsKey, let ids = value as? [Any] {
                for case let id as String in ids where !id.isEmpty { out.threadIDs.insert(id) }
            } else if key.hasPrefix(rootHintsKeyPrefix), let map = value as? [String: Any] {
                for case let root as String in map.values where root.hasPrefix("/") && !hints.contains(root) {
                    hints.append(root)
                }
            }
        }
        out.rootHints = hints.sorted()
        return out
    }

    static func readText(_ url: URL, limit: Int) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber, size.intValue <= limit,
              let data = try? Data(contentsOf: url)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// The process's current signals, refreshed off the main actor and read
/// cheaply from anywhere. A refresh re-reads only when one of the watched
/// files changed size or modification date.
public final class SessionProjectlessSignalsCache: @unchecked Sendable {
    public static let shared = SessionProjectlessSignalsCache(homeDirectory: RealHomeDirectory.path)

    private struct Stamp: Equatable {
        var size: Int64
        var modified: Date?
    }

    private let lock = NSLock()
    private let homeDirectory: String
    private var signals: SessionProjectlessSignals
    private var assignments: [String: String] = [:]
    private var stamps: [Stamp?]?

    public init(homeDirectory: String) {
        self.homeDirectory = homeDirectory
        self.signals = .defaults(homeDirectory: homeDirectory)
    }

    /// The latest snapshot (the defaults until the first refresh lands).
    public var current: SessionProjectlessSignals {
        lock.withLock {
            var merged = signals
            merged.assignedProjects = assignments
            return merged
        }
    }

    /// Replaces the user's project assignments. Returns whether they moved.
    @discardableResult
    public func setAssignments(_ assigned: [String: String]) -> Bool {
        lock.withLock {
            guard assigned != assignments else { return false }
            assignments = assigned
            return true
        }
    }

    /// Re-read the settings when they changed. Returns whether the snapshot
    /// moved. Blocking file I/O: call it from a background task.
    @discardableResult
    public func refresh() -> Bool {
        let now = Self.stamps(of: SessionProjectlessSignalsLoader.watchedFiles(homeDirectory: homeDirectory))
        if lock.withLock({ stamps == now }) { return false }
        let loaded = SessionProjectlessSignalsLoader.load(homeDirectory: homeDirectory)
        return lock.withLock {
            stamps = now
            guard loaded != signals else { return false }
            signals = loaded
            return true
        }
    }

    private static func stamps(of files: [URL]) -> [Stamp?] {
        files.map { url in
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            return Stamp(
                size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                modified: attributes[.modificationDate] as? Date
            )
        }
    }
}

import Darwin
import Foundation

/// Every file the engine writes into a vault goes through here.
///
/// The vault is the one place outside `~/.vibebar/` this feature writes
/// (`AGENTS.md` § 7), and § 11 of the spec lists exactly what it may write:
/// new notes under `notes/`, a new hub under `hubs/` (or `<domain>/hubs/`),
/// front-matter fields of a note a tool call named, a hub's marked block, the lead paragraph of a hub under `hubs/`
/// (with the previous lead kept under its `## History`), `_system/BRIEF.md`, a segregated domain's own
/// `<domain>/_BRIEF.md`, `_system/memory.json`, and the views on initialise. `MemoryWriteTarget` is that list; `resolveForWrite`
/// refuses any path that is not one of them, that leaves the bound vault
/// root, that passes through a symbolic link, or that enters a dot-folder.
public enum MemoryWriteTarget: String, Sendable {
    /// A new atomic note: `notes/<yyyy>/<file>.md`, or the same shape inside
    /// a segregated domain (`company/notes/<yyyy>/<file>.md`).
    case newNote
    /// A new hub created by `memory.save` with kind `hub`: `hubs/<slug>.md`,
    /// or `<domain>/hubs/<slug>.md` inside a segregated domain. Written
    /// exclusively, so it never replaces an existing file.
    case newHub
    /// Front-matter fields of an existing note, never in a cold or system folder.
    case frontMatter
    /// The marked block of a hub under `hubs/` (or `<domain>/hubs/`).
    case hubBlock
    /// The lead paragraph of a hub directly under `hubs/` (or
    /// `<domain>/hubs/`): the text between its H1 and its marked block,
    /// replaced through `memory.save` with kind `hub` and `replaceLead`. The
    /// previous lead is appended under the hub's closing `## History`
    /// section, so nothing is lost; no other byte of the body changes.
    case hubLead
    case brief
    /// `<domain>/_BRIEF.md` for a segregated domain.
    case domainBrief
    case config
    /// A `.base` file directly under `_system/views/`, on initialise only.
    case view
}

public struct MemoryVaultWriteError: LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct MemoryVaultFiles: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    /// The root with every symbolic link resolved. The containment check
    /// compares resolved paths, so a vault reached through a link still works
    /// while a link *inside* it cannot carry a write outside.
    public func canonicalRoot() throws -> String {
        guard let resolved = realpath(root.path, nil) else {
            throw MemoryVaultWriteError("The vault folder is missing.")
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: Path validation

    public static func components(of relativePath: String) throws -> [String] {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/"), !relativePath.contains("\0") else {
            throw MemoryVaultWriteError("Refused path: not vault-relative.")
        }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for part in parts {
            guard !part.isEmpty, part != ".", part != ".." else {
                throw MemoryVaultWriteError("Refused path: empty, '.' or '..' component.")
            }
            guard !part.hasPrefix(".") else {
                throw MemoryVaultWriteError("Refused path: dot-folders and dot-files are never touched.")
            }
        }
        return parts
    }

    public static func check(_ relativePath: String, target: MemoryWriteTarget, config: MemoryVaultConfig) throws {
        let parts = try components(of: relativePath)
        let lower = relativePath.lowercased()
        func refuse(_ why: String) -> MemoryVaultWriteError {
            MemoryVaultWriteError("Refused write to \(relativePath): \(why)")
        }
        switch target {
        case .newNote:
            guard lower.hasSuffix(".md") else { throw refuse("a note must be a .md file") }
            let underNotes = parts.count == 3 && parts[0] == MemoryVaultPaths.notesFolder
            let underDomainNotes = parts.count == 4 && config.restricted.contains(parts[0])
                && parts[1] == MemoryVaultPaths.notesFolder
            guard underNotes || underDomainNotes else { throw refuse("new notes go under notes/<yyyy>/") }
        case .newHub, .hubLead:
            guard lower.hasSuffix(".md") else { throw refuse("a hub is a .md file") }
            let inHubs = parts.count == 2 && parts[0] == MemoryVaultPaths.hubsFolder
            let inDomainHubs = parts.count == 3 && config.restricted.contains(parts[0])
                && parts[1] == MemoryVaultPaths.hubsFolder
            guard inHubs || inDomainHubs else { throw refuse(target == .newHub ? "new hubs go directly under hubs/ or <domain>/hubs/" : "a hub lead is rewritten only directly under hubs/ or <domain>/hubs/") }
        case .frontMatter:
            guard lower.hasSuffix(".md") else { throw refuse("only Markdown notes have front matter") }
            switch config.folderClass(ofRelativePath: relativePath) {
            case .cold: throw refuse("cold folders are never rewritten")
            case .system: throw refuse("_system/ holds no notes")
            case .normal, .segregated: break
            }
            if config.isDomainBrief(relativePath) { throw refuse("a domain brief is generated, not a note") }
        case .hubBlock:
            guard lower.hasSuffix(".md") else { throw refuse("a hub is a .md file") }
            let inHubs = parts.count == 2 && parts[0] == MemoryVaultPaths.hubsFolder
            let inDomainHubs = parts.count == 3 && config.restricted.contains(parts[0])
                && parts[1] == MemoryVaultPaths.hubsFolder
            let isUserHub = relativePath == "user/preferences.md"
            guard inHubs || inDomainHubs || isUserHub else { throw refuse("hub blocks live in hubs/") }
        case .brief:
            guard relativePath == MemoryVaultPaths.briefPath else { throw refuse("the brief is _system/BRIEF.md") }
        case .domainBrief:
            guard config.isDomainBrief(relativePath) else { throw refuse("a domain brief is <domain>/_BRIEF.md") }
        case .config:
            guard relativePath == MemoryVaultPaths.configPath else { throw refuse("the marker is _system/memory.json") }
        case .view:
            guard parts.count == 3, parts[0] == MemoryVaultPaths.systemFolder, parts[1] == "views",
                  lower.hasSuffix(".base")
            else { throw refuse("views are _system/views/*.base") }
        }
    }

    /// Validates `relativePath` for `target` and returns its URL. Every
    /// existing component on the way down must be a real directory (not a
    /// link), an existing final file must be a regular file (not a link), and
    /// the resolved parent must sit inside the resolved root.
    public func resolveForWrite(
        _ relativePath: String,
        target: MemoryWriteTarget,
        config: MemoryVaultConfig,
        mustNotExist: Bool = false
    ) throws -> URL {
        try Self.check(relativePath, target: target, config: config)
        let parts = try Self.components(of: relativePath)
        let rootPath = try canonicalRoot()
        var current = rootPath
        for (index, part) in parts.enumerated() {
            current += "/" + part
            var info = stat()
            let exists = lstat(current, &info) == 0
            let isLast = index == parts.count - 1
            guard exists else { continue }
            let type = info.st_mode & S_IFMT
            if type == S_IFLNK {
                throw MemoryVaultWriteError("Refused write to \(relativePath): it passes through a symbolic link.")
            }
            if isLast {
                if mustNotExist { throw MemoryVaultWriteError("Refused write: \(relativePath) already exists.") }
                guard type == S_IFREG else {
                    throw MemoryVaultWriteError("Refused write to \(relativePath): not a regular file.")
                }
            } else if type != S_IFDIR {
                throw MemoryVaultWriteError("Refused write to \(relativePath): \(part) is not a folder.")
            }
        }
        return URL(fileURLWithPath: rootPath + "/" + parts.joined(separator: "/"))
    }

    /// Creates the missing folders above `url`, one component at a time,
    /// re-checking that each is a real directory inside the root.
    public func createParents(of url: URL) throws {
        let rootPath = try canonicalRoot()
        let parent = url.deletingLastPathComponent().path
        guard parent == rootPath || parent.hasPrefix(rootPath + "/") else {
            throw MemoryVaultWriteError("Refused write: outside the vault.")
        }
        let relative = parent == rootPath ? "" : String(parent.dropFirst(rootPath.count + 1))
        var current = rootPath
        for part in relative.split(separator: "/") {
            current += "/" + part
            var info = stat()
            if lstat(current, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR else {
                    throw MemoryVaultWriteError("Refused write: \(part) is not a folder.")
                }
                continue
            }
            guard mkdir(current, 0o755) == 0 || errno == EEXIST else {
                throw MemoryVaultWriteError("Could not create folder \(part).")
            }
            guard lstat(current, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw MemoryVaultWriteError("Refused write: \(part) is not a folder.")
            }
        }
        guard let resolved = realpath(parent, nil) else {
            throw MemoryVaultWriteError("Could not resolve the note's folder.")
        }
        defer { free(resolved) }
        let resolvedParent = String(cString: resolved)
        guard resolvedParent == rootPath || resolvedParent.hasPrefix(rootPath + "/") else {
            throw MemoryVaultWriteError("Refused write: the folder resolves outside the vault.")
        }
    }

    /// Creates a vault folder (initialise only), with the same component and
    /// link checks as a file write.
    public func createFolder(_ relativePath: String) throws {
        _ = try Self.components(of: relativePath)
        let marker = URL(fileURLWithPath: try canonicalRoot())
            .appendingPathComponent(relativePath, isDirectory: true)
            .appendingPathComponent("placeholder")
        try createParents(of: marker)
    }

    // MARK: Writing

    /// Write `data` to a temporary dot-file beside the destination and rename
    /// it into place. `exclusive` refuses to replace an existing file (a new
    /// note can never overwrite one, even if another device just made it).
    public func write(
        _ data: Data,
        to relativePath: String,
        target: MemoryWriteTarget,
        config: MemoryVaultConfig,
        exclusive: Bool
    ) throws {
        let url = try resolveForWrite(relativePath, target: target, config: config, mustNotExist: exclusive)
        try createParents(of: url)
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".vibebar-\(UUID().uuidString).tmp").path
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard descriptor >= 0 else { throw MemoryVaultWriteError("Could not create a temporary file.") }
        var written = 0
        let ok: Bool = data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return true }
            while written < buffer.count {
                let result = Darwin.write(descriptor, base + written, buffer.count - written)
                if result <= 0 { return false }
                written += result
            }
            return true
        }
        fsync(descriptor)
        close(descriptor)
        guard ok else {
            unlink(temporary)
            throw MemoryVaultWriteError("Could not write the temporary file.")
        }
        let renamed = exclusive
            ? renamex_np(temporary, url.path, UInt32(RENAME_EXCL))
            : rename(temporary, url.path)
        guard renamed == 0 else {
            let code = errno
            unlink(temporary)
            if code == EEXIST { throw MemoryVaultWriteError("Refused write: \(relativePath) already exists.") }
            throw MemoryVaultWriteError("Could not move the file into place.")
        }
    }

    /// Reads a vault file, refusing a symbolic link or anything outside.
    public func read(_ relativePath: String) throws -> String {
        let parts = try Self.components(of: relativePath)
        let rootPath = try canonicalRoot()
        var current = rootPath
        for part in parts {
            current += "/" + part
            var info = stat()
            guard lstat(current, &info) == 0 else { throw MemoryVaultWriteError("\(relativePath) is missing.") }
            if info.st_mode & S_IFMT == S_IFLNK {
                throw MemoryVaultWriteError("Refused read of \(relativePath): symbolic link.")
            }
        }
        guard let data = FileManager.default.contents(atPath: current) else {
            throw MemoryVaultWriteError("\(relativePath) could not be read.")
        }
        return String(decoding: data, as: UTF8.self)
    }
}

import Foundation

/// `_system/memory.json` (`docs/memory-engine.md` § 2).
///
/// Decoded leniently and written back with every key it did not know about,
/// so a field a later engine (or the migration tool) adds survives this one.
public struct MemoryVaultConfig: Sendable, Equatable {
    public static let currentFormat = 2
    public static let defaultBriefMaxChars = 4_000

    public var format: Int?
    public var restricted: [String]
    public var cold: [String]
    public var timezone: String?
    public var briefMaxChars: Int
    /// The device id that generates `BRIEF.md` and hub blocks (§ 12).
    public var generator: String?
    /// When `generator` was claimed (ISO 8601, UTC) and how: `auto` (an
    /// unclaimed vault, at bind) or `takeover` (the user asked on this Mac).
    /// § 12 settles two automatic claims a sync delay let through.
    public var generatorClaimedAt: String?
    public var generatorClaim: String?
    /// The file as read, for keys this type does not model.
    private var rawJSON: Data

    public static func == (lhs: MemoryVaultConfig, rhs: MemoryVaultConfig) -> Bool {
        lhs.format == rhs.format && lhs.restricted == rhs.restricted && lhs.cold == rhs.cold
            && lhs.timezone == rhs.timezone && lhs.briefMaxChars == rhs.briefMaxChars
            && lhs.generator == rhs.generator && lhs.generatorClaimedAt == rhs.generatorClaimedAt
            && lhs.generatorClaim == rhs.generatorClaim
    }

    public init(
        format: Int? = currentFormat,
        restricted: [String] = ["company"],
        cold: [String] = ["archive"],
        timezone: String? = nil,
        briefMaxChars: Int = defaultBriefMaxChars,
        generator: String? = nil,
        generatorClaimedAt: String? = nil,
        generatorClaim: String? = nil
    ) {
        self.format = format
        self.restricted = restricted
        self.cold = cold
        self.timezone = timezone
        self.briefMaxChars = briefMaxChars
        self.generator = generator
        self.generatorClaimedAt = generatorClaimedAt
        self.generatorClaim = generatorClaim
        self.rawJSON = Data("{}".utf8)
    }

    public var isFormat2: Bool { format == Self.currentFormat }

    public var timeZone: TimeZone {
        timezone.flatMap(TimeZone.init(identifier:)) ?? .current
    }

    /// `nil` when the data is not a JSON object at all.
    public init?(data: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        rawJSON = data
        if let number = object["format"] as? NSNumber {
            format = number.intValue
        } else if let text = object["format"] as? String {
            format = Int(text)
        } else {
            format = nil
        }
        restricted = Self.folderList(object["restricted"]) ?? ["company"]
        cold = Self.folderList(object["cold"]) ?? ["archive"]
        timezone = object["timezone"] as? String
        if let brief = object["brief"] as? [String: Any], let max = brief["maxChars"] as? NSNumber, max.intValue > 0 {
            briefMaxChars = max.intValue
        } else {
            briefMaxChars = Self.defaultBriefMaxChars
        }
        generator = (object["generator"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        generatorClaimedAt = object["generatorClaimedAt"] as? String
        generatorClaim = object["generatorClaim"] as? String
    }

    /// Folder names only: one safe path component each, no dot-folders.
    private static func folderList(_ value: Any?) -> [String]? {
        guard let array = value as? [Any] else { return nil }
        return array.compactMap { $0 as? String }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) }
            .filter { !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("/") }
    }

    public func encoded() -> Data {
        var object = ((try? JSONSerialization.jsonObject(with: rawJSON)) as? [String: Any]) ?? [:]
        object["format"] = format ?? Self.currentFormat
        object["restricted"] = restricted
        object["cold"] = cold
        if let timezone { object["timezone"] = timezone }
        var brief = (object["brief"] as? [String: Any]) ?? [:]
        brief["maxChars"] = briefMaxChars
        object["brief"] = brief
        if let generator { object["generator"] = generator } else { object.removeValue(forKey: "generator") }
        if let generatorClaimedAt { object["generatorClaimedAt"] = generatorClaimedAt } else { object.removeValue(forKey: "generatorClaimedAt") }
        if let generatorClaim { object["generatorClaim"] = generatorClaim } else { object.removeValue(forKey: "generatorClaim") }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        return data + Data("\n".utf8)
    }

    /// The segregated domain a path belongs to (its first folder), if any.
    public func domain(ofRelativePath path: String) -> String? {
        let first = path.split(separator: "/").first.map(String.init) ?? ""
        return restricted.contains(first) ? first : nil
    }

    /// `<domain>/_BRIEF.md`: a domain's own brief, kept out of the index.
    public func isDomainBrief(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        return parts.count == 2 && restricted.contains(parts[0]) && parts[1] == MemoryVaultPaths.domainBriefName
    }

    public func folderClass(ofRelativePath path: String) -> MemoryFolderClass {
        let first = path.split(separator: "/").first.map(String.init) ?? ""
        if first == MemoryVaultPaths.systemFolder { return .system }
        if restricted.contains(first) { return .segregated }
        if cold.contains(first) { return .cold }
        return .normal
    }
}

/// Vault-relative path conventions (§ 3).
public enum MemoryVaultPaths {
    public static let systemFolder = "_system"
    public static let configPath = "_system/memory.json"
    public static let briefPath = "_system/BRIEF.md"
    public static let domainBriefName = "_BRIEF.md"
    public static let viewsFolder = "_system/views"
    public static let hubsFolder = "hubs"
    public static let notesFolder = "notes"
    public static let userFolder = "user"

    public static func basename(of relativePath: String) -> String {
        let last = relativePath.split(separator: "/").last.map(String.init) ?? relativePath
        return last.lowercased().hasSuffix(".md") ? String(last.dropLast(3)) : last
    }

    /// Any component starting with `.` — `.obsidian/`, `.git/`, `.trash/`,
    /// and every other dot-folder or dot-file (§ 2: never touched).
    public static func hasDotComponent(_ relativePath: String) -> Bool {
        relativePath.split(separator: "/").contains { $0.hasPrefix(".") }
    }

    /// Obsidian Sync and the common file-sync tools name a conflict copy with
    /// one of these markers.
    public static func isSyncConflictCopy(_ relativePath: String) -> Bool {
        let name = basename(of: relativePath).lowercased()
        return name.contains("(conflict") || name.contains("conflicted copy")
            || name.contains(".sync-conflict-") || name.contains("sync-conflict")
    }

    /// A note title as a filename fragment: lowercase, letters (any script)
    /// and digits kept, everything else a single `-`, at most 60 characters.
    public static func kebab(_ title: String) -> String {
        var out = ""
        var lastDash = true
        for scalar in title.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                lastDash = false
            } else if !lastDash {
                out.append("-")
                lastDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        if out.count > 60 {
            out = String(out.prefix(60))
            while out.hasSuffix("-") { out.removeLast() }
        }
        return out.isEmpty ? "note" : out
    }

    /// `<yyyy-mm-dd>-<kebab-title>-<4 hex>.md` (§ 3).
    public static func noteFileName(day: String, title: String, suffix: String) -> String {
        "\(day)-\(kebab(title))-\(suffix).md"
    }

    public static func randomSuffix() -> String {
        String(format: "%04x", UInt16.random(in: 0...UInt16.max))
    }

    /// What marks a git checkout's root: a `.git` directory (a repository)
    /// or a `.git` file (a worktree or submodule).
    public enum GitMarker: Sendable { case directory, file }

    /// A read-only stat of `<directory>/.git`; no git process.
    public static func gitMarker(inDirectory directory: String) -> GitMarker? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory + "/.git", isDirectory: &isDirectory) else { return nil }
        return isDirectory.boolValue ? .directory : .file
    }

    /// The project slugs a `cwd` may belong to, most specific first.
    ///
    /// Inside a git checkout (found by walking up to a `.git`): the checkout
    /// root's name and the folders between it and `cwd`, deepest first,
    /// leaving out dot folders and the folder right below one. A worktree
    /// (a `.git` file) under a dot folder of an enclosing repository
    /// (`<repo>/.agents/worktrees/<task>`, `<repo>/.claude/worktrees/<task>`)
    /// resolves to that repository. A checkout root at `/`, `/Users`,
    /// `/Users/<name>` or the home directory (a dotfiles repository) does not
    /// count; any other root does, however shallow (`/opt/my-project`).
    /// Outside a checkout only the cwd's own folder counts — a parent named
    /// like a hub (a `Codex` documents folder) says nothing about the task;
    /// a path that names `<repo>/.agents/worktrees/<x>` or
    /// `<repo>/.claude/worktrees/<x>` still resolves to `<repo>` lexically.
    public static func candidateSlugs(
        forWorkingDirectory cwd: String,
        gitMarker probe: (String) -> GitMarker? = { gitMarker(inDirectory: $0) },
        home: String = RealHomeDirectory.path
    ) -> [String] {
        let components = (cwd as NSString).standardizingPath.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return [] }
        func path(_ depth: Int) -> String { "/" + components[0..<depth].joined(separator: "/") }
        let homePath = (home as NSString).standardizingPath
        func excludedRoot(_ depth: Int) -> Bool {
            (components[0] == "Users" && depth <= 2) || path(depth) == homePath
        }
        var root: Int?
        var worktree: Int?
        for depth in stride(from: components.count, through: 1, by: -1) where !excludedRoot(depth) {
            switch probe(path(depth)) {
            case .directory?:
                // An enclosing repository counts for a worktree below one of
                // its dot folders; a nested repository is its own project.
                if let worktree {
                    let between = components[(depth)..<worktree]
                    root = between.contains(where: { $0.hasPrefix(".") }) ? depth - 1 : worktree
                } else {
                    root = depth - 1
                }
            case .file?:
                if worktree == nil { worktree = depth - 1 }
                continue
            case nil:
                continue
            }
            break
        }
        if root == nil { root = worktree }
        if root == nil,
           let marker = components.lastIndex(where: { $0 == ".agents" || $0 == ".claude" }),
           marker >= 1, marker + 1 < components.count, components[marker + 1] == "worktrees" {
            root = marker - 1
        }
        var picked: [String] = []
        if let root {
            for index in stride(from: components.count - 1, through: root, by: -1) {
                let name = components[index]
                if name.hasPrefix(".") { continue }
                if index > 0, components[index - 1].hasPrefix("."), index != root { continue }
                picked.append(name)
            }
        } else {
            picked = [components[components.count - 1]]
        }
        var seen = Set<String>()
        return picked.map { kebab($0) }.filter { $0 != "note" && seen.insert($0).inserted }
    }
}

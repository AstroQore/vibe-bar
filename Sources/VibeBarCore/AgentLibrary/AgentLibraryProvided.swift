import Darwin
import Foundation

/// Where an agent got something it loads on its own.
public enum AgentProvidedOrigin: Hashable, Sendable {
    /// Shipped with the agent.
    case builtIn
    /// Installed with one of the agent's plugins (its install name).
    case plugin(String)
}

public enum AgentProvidedKind: String, Sendable { case skill, mcpServer }

/// A skill or MCP server an agent loads through its own mechanism — its
/// bundled folder or a plugin it installed. Listed for reference only: it is
/// not a Library definition, has no revision or operation token, never
/// appears in a share circle and no write path accepts it. Only names,
/// descriptions and transport kinds are read; command lines, URLs, headers,
/// environment and tokens are never read into it.
public struct AgentProvidedItem: Sendable, Identifiable, Hashable {
    public let kind: AgentProvidedKind
    /// The agent that loads it.
    public let target: AgentLibraryTarget
    public let name: String
    public let description: String?
    public let origin: AgentProvidedOrigin
    /// MCP servers only.
    public let transport: AgentMCPTransport?
    /// The skill's folder, or the file declaring the server.
    public let path: String
    /// The plugin's on/off state where the agent records one in a file the
    /// Library reads; nil when unknown.
    public let enabled: Bool?
    public var id: String {
        let source: String
        switch origin {
        case .builtIn: source = "builtin"
        case .plugin(let name): source = "plugin:" + name
        }
        return [kind.rawValue, target.rawValue, source, path, name].joined(separator: "|")
    }
}

public struct AgentProvidedSource: Sendable, Identifiable {
    public let target: AgentLibraryTarget
    public let path: String
    public let status: AgentLibraryFileStatus
    public let errorCode: String?
    public var id: String { target.rawValue + "|" + path }
}

public struct AgentProvidedInventory: Sendable {
    public let items: [AgentProvidedItem]
    public let sources: [AgentProvidedSource]
    public static let empty = AgentProvidedInventory(items: [], sources: [])
    public var skills: [AgentProvidedItem] { items.filter { $0.kind == .skill } }
    public var mcpServers: [AgentProvidedItem] { items.filter { $0.kind == .mcpServer } }
}

extension AgentLibraryFiles {
    /// Inspection only: the names inside an in-home folder, nil when it does
    /// not exist. The folder and its ancestors must be real directories;
    /// nothing is followed and nothing here is in any write allowlist.
    func readOnlyDirectory(_ relative: String, limit: Int = 2_000) throws -> [String]? {
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else {
            throw AgentLibraryError.unsafePath
        }
        let url = home.appendingPathComponent(relative)
        try ancestors(url, create: false)
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }; throw AgentLibraryError.ioFailure
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw AgentLibraryError.unsafePath }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { throw AgentLibraryError.ioFailure }
        return Array(names.filter { !$0.hasPrefix(".") || $0 == ".claude-plugin" || $0 == ".codex-plugin" }.sorted().prefix(limit))
    }
    /// The home-relative form of an absolute path an agent recorded, or nil
    /// when it is outside `under`.
    func relativeInside(_ absolute: String, under prefix: String) -> String? {
        let url = normalized(URL(fileURLWithPath: absolute).standardizedFileURL)
        guard url.path.hasPrefix(home.path + "/" + prefix + "/") else { return nil }
        let relative = String(url.path.dropFirst(home.path.count + 1))
        return relative.split(separator: "/").contains("..") ? nil : relative
    }
}

extension AgentLibraryService {
    /// Every built-in and plugin-provided skill and MCP server found in the
    /// agents' own install records, checked on this Mac (2026-11-30):
    ///
    /// - Claude Code: `.claude/plugins/installed_plugins.json` (version 2,
    ///   `plugins.<name@marketplace>[].installPath`, user scope only) with
    ///   the on/off state from `enabledPlugins` in `.claude/settings.json`;
    ///   each plugin's `skills/` (or the `skills` paths of
    ///   `.claude-plugin/plugin.json`) and its `.mcp.json` / manifest
    ///   `mcpServers`.
    /// - Codex: `[plugins."<name>@<marketplace>"]` tables in
    ///   `.codex/config.toml` and the newest cached version under
    ///   `.codex/plugins/cache/<marketplace>/<name>/`, read through
    ///   `.codex-plugin/plugin.json` (`skills`, `mcpServers` paths).
    /// - Antigravity: bundled skills in `.gemini/antigravity/builtin/skills`
    ///   and `.gemini/antigravity-cli/builtin/skills` (also listed by the
    ///   Skills page as built-ins), and plugins in `.gemini/config/plugins/<dir>/`
    ///   and both `builtin/plugins/<dir>/`, each with `plugin.json`, `skills/`
    ///   and `mcp_config.json` (`mcpServers`).
    ///
    /// Read only, bounded and off the main thread. Servers are never started.
    public func agentProvidedInventory() -> AgentProvidedInventory {
        var items: [AgentProvidedItem] = []
        var sources: [AgentProvidedSource] = []
        func record(_ target: AgentLibraryTarget, _ relative: String, _ body: () throws -> Void) {
            do { try body(); sources.append(.init(target: target, path: files.home.appendingPathComponent(relative).path,
                                                  status: .ready, errorCode: nil)) }
            catch { sources.append(.init(target: target, path: files.home.appendingPathComponent(relative).path,
                                         status: Self.status(error), errorCode: Self.code(error))) }
        }
        record(.claude, ".claude/plugins/installed_plugins.json") { items += try claudePluginItems() }
        record(.codex, ".codex/plugins/cache") { items += try codexPluginItems() }
        for folder in [".gemini/antigravity/builtin/skills", ".gemini/antigravity-cli/builtin/skills"] {
            record(.antigravity, folder) { items += try providedSkills(folder: folder, target: .antigravity, origin: .builtIn, enabled: nil) }
        }
        for folder in [".gemini/config/plugins", ".gemini/antigravity/builtin/plugins", ".gemini/antigravity-cli/builtin/plugins"] {
            record(.antigravity, folder) { items += try antigravityPluginItems(folder) }
        }
        return .init(items: items, sources: sources)
    }

    // MARK: Claude Code

    func claudePluginItems() throws -> [AgentProvidedItem] {
        guard let data = try files.readOnly(".claude/plugins/installed_plugins.json").data else { return [] }
        guard let root = try? JSONDecoder().decode([String: AgentLibraryValue].self, from: data),
              let plugins = root["plugins"]?.object else { throw AgentLibraryError.invalidDocument }
        let enabled = (try? files.readOnly(".claude/settings.json").data)
            .flatMap { $0 }.flatMap { try? JSONDecoder().decode([String: AgentLibraryValue].self, from: $0) }?["enabledPlugins"]?.object
        var items: [AgentProvidedItem] = []
        for id in plugins.keys.sorted() {
            guard case .array(let installs)? = plugins[id] else { continue }
            let state: Bool? = enabled.map { if case .bool(true)? = $0[id] { true } else { false } }
            for install in installs {
                guard let fields = install.object, fields["scope"]?.string == "user",
                      let path = fields["installPath"]?.string,
                      let folder = files.relativeInside(path, under: ".claude/plugins") else { continue }
                let manifest = manifestObject(folder + "/.claude-plugin/plugin.json")
                for skills in declaredPaths(manifest?["skills"], default: "skills", in: folder) {
                    items += (try? providedSkills(folder: skills, target: .claude, origin: .plugin(id), enabled: state)) ?? []
                }
                items += providedServers(declared: manifest?["mcpServers"], defaultFile: folder + "/.mcp.json", folder: folder,
                                         decodeAs: .claude, target: .claude, origin: .plugin(id), enabled: state)
            }
        }
        return items
    }

    // MARK: Codex

    func codexPluginItems() throws -> [AgentProvidedItem] {
        var states: [String: Bool] = [:]
        if let data = try? files.snapshot(AgentLibraryTarget.codex.mcpRelativePath).data,
           let text = String(data: data, encoding: .utf8) {
            var current: String?
            for line in text.components(separatedBy: "\n") {
                let content = AgentLibraryTOML.withoutComment(line).trimmingCharacters(in: .whitespaces)
                if content.hasPrefix("[") {
                    current = nil
                    if !content.hasPrefix("[["), content.hasSuffix("]"),
                       let path = try? AgentLibraryTOML.keys(String(content.dropFirst().dropLast())),
                       path.count == 2, path[0] == "plugins" {
                        current = path[1]; states[path[1]] = states[path[1]] ?? true
                    }
                } else if let id = current, let eq = AgentLibraryTOML.separator("=", in: content).first,
                          content[..<eq].trimmingCharacters(in: .whitespaces) == "enabled" {
                    states[id] = AgentLibraryTOML.parse(String(content[content.index(after: eq)...])) != .bool(false)
                }
            }
        }
        var items: [AgentProvidedItem] = []
        for id in states.keys.sorted() {
            guard let at = id.lastIndex(of: "@") else { continue }
            let name = String(id[..<at]), market = String(id[id.index(after: at)...])
            let segment = #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#
            guard name.range(of: segment, options: .regularExpression) != nil,
                  market.range(of: segment, options: .regularExpression) != nil else { continue }
            let base = ".codex/plugins/cache/" + market + "/" + name
            guard let versions = try? files.readOnlyDirectory(base), !versions.isEmpty else { continue }
            // Codex keeps old versions beside the current one; the newest folder is the one it loads.
            let newest = versions.max { modified(base + "/" + $0) < modified(base + "/" + $1) }!
            let folder = base + "/" + newest
            let manifest = manifestObject(folder + "/.codex-plugin/plugin.json")
            guard manifest != nil else { continue }
            for skills in declaredPaths(manifest?["skills"], default: "skills", in: folder) {
                items += (try? providedSkills(folder: skills, target: .codex, origin: .plugin(id), enabled: states[id])) ?? []
            }
            items += providedServers(declared: manifest?["mcpServers"], defaultFile: folder + "/.mcp.json", folder: folder,
                                     decodeAs: .claude, target: .codex, origin: .plugin(id), enabled: states[id])
        }
        return items
    }

    // MARK: Antigravity

    func antigravityPluginItems(_ root: String) throws -> [AgentProvidedItem] {
        guard let names = try files.readOnlyDirectory(root) else { return [] }
        var items: [AgentProvidedItem] = []
        for dir in names where !dir.hasPrefix(".") {
            let folder = root + "/" + dir
            guard manifestObject(folder + "/plugin.json") != nil else { continue }
            let origin = AgentProvidedOrigin.plugin(dir)
            items += (try? providedSkills(folder: folder + "/skills", target: .antigravity, origin: origin, enabled: nil)) ?? []
            items += providedServers(declared: nil, defaultFile: folder + "/mcp_config.json", folder: folder,
                                     decodeAs: .antigravity, target: .antigravity, origin: origin, enabled: nil)
        }
        return items
    }

    // MARK: Shared readers

    /// Skills directly inside `folder`: each sub-folder with a `SKILL.md`,
    /// named by its frontmatter.
    func providedSkills(folder: String, target: AgentLibraryTarget, origin: AgentProvidedOrigin,
                        enabled: Bool?) throws -> [AgentProvidedItem] {
        guard let names = try files.readOnlyDirectory(folder) else { return [] }
        return names.filter { !$0.hasPrefix(".") }.compactMap { dir in
            guard (try? files.readOnlyDirectory(folder + "/" + dir)) != nil,
                  let read = try? files.readOnly(folder + "/" + dir + "/SKILL.md", limit: 256 * 1024), let data = read.data,
                  let text = String(data: data, encoding: .utf8) else { return nil }
            let front = SkillFrontmatterParser.parse(text)
            return .init(kind: .skill, target: target, name: front.name ?? dir, description: front.description,
                         origin: origin, transport: nil, path: files.home.appendingPathComponent(folder + "/" + dir).path,
                         enabled: enabled)
        }
    }

    /// Server names and transports from a plugin's MCP declaration: inline
    /// in the manifest, a manifest path, or the default file. Values other
    /// than the transport-deciding keys are dropped as soon as they are parsed.
    func providedServers(declared: AgentLibraryValue?, defaultFile: String, folder: String, decodeAs: AgentLibraryTarget,
                         target: AgentLibraryTarget, origin: AgentProvidedOrigin, enabled: Bool?) -> [AgentProvidedItem] {
        var servers: [String: [String: AgentLibraryValue]] = [:]
        var path = files.home.appendingPathComponent(defaultFile).path
        if let inline = declared?.object {
            servers = Self.serverTable(inline)
            path = files.home.appendingPathComponent(folder + "/.claude-plugin/plugin.json").path
        } else {
            let file = declaredPaths(declared, default: String(defaultFile.dropFirst(folder.count + 1)), in: folder).first ?? defaultFile
            path = files.home.appendingPathComponent(file).path
            if let object = manifestObject(file) { servers = Self.serverTable(object) }
        }
        return servers.keys.sorted().map { name in
            // Only the keys that decide the transport are kept.
            let fields = Dictionary(uniqueKeysWithValues: servers[name]!.compactMap { key, value -> (String, AgentLibraryValue)? in
                switch key {
                case "type", "transport": return (key, value)
                // Presence decides the transport; the value is never kept.
                case "command", "url", "httpUrl", "serverUrl": return (key, value.string == nil ? value : .string("x"))
                default: return nil
                }
            })
            var transport = Self.decode(name: name, fields: fields, target: decodeAs).transport
            if case .string(let type)? = servers[name]?["type"], type == "sse" { transport = .sse }
            return .init(kind: .mcpServer, target: target, name: name, description: nil, origin: origin,
                         transport: transport, path: path, enabled: enabled)
        }
    }

    /// `{"mcpServers": {...}}`, or the flat form some plugins ship.
    static func serverTable(_ object: [String: AgentLibraryValue]) -> [String: [String: AgentLibraryValue]] {
        if let wrapped = object["mcpServers"]?.object { return wrapped.compactMapValues(\.object) }
        let flat = object.compactMapValues(\.object)
        let looksLikeServers = !flat.isEmpty && flat.count == object.count && flat.values.allSatisfy {
            $0["command"] != nil || $0["url"] != nil || $0["type"] != nil || $0["serverUrl"] != nil
        }
        return looksLikeServers ? flat : [:]
    }

    func manifestObject(_ relative: String) -> [String: AgentLibraryValue]? {
        guard let read = try? files.readOnly(relative, limit: 1024 * 1024), let data = read.data else { return nil }
        return try? JSONDecoder().decode([String: AgentLibraryValue].self, from: data)
    }

    /// A manifest's relative path (or list of them) inside the plugin folder;
    /// anything absolute or climbing out is ignored.
    func declaredPaths(_ value: AgentLibraryValue?, default fallback: String, in folder: String) -> [String] {
        let raw: [String]
        switch value {
        case .string(let path)?: raw = [path]
        case .array?: raw = value?.strings ?? []
        default: raw = [fallback]
        }
        return raw.compactMap { path in
            var clean = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
            while clean.hasSuffix("/") { clean.removeLast() }
            guard !clean.isEmpty, !clean.hasPrefix("/"), !clean.split(separator: "/").contains("..") else { return nil }
            return folder + "/" + clean
        }
    }

    func modified(_ relative: String) -> Int {
        var info = stat()
        guard lstat(files.home.appendingPathComponent(relative).path, &info) == 0 else { return 0 }
        return Int(info.st_mtimespec.tv_sec)
    }
}

import Foundation

// MARK: - Header helpers

extension AgentLibraryTarget {
    /// The native key of a remote MCP server's header helper: a command the
    /// agent runs through `sh -c` whose standard output is one JSON object of
    /// string header names and values, added to the server's requests (at
    /// most 10 seconds; a header from it replaces a static one of the same
    /// name). Verified locally on 2026-12-01:
    ///
    /// - Codex 0.172.0 `http_headers_helper`: a non-empty string (an array or
    ///   table is a config error), Streamable HTTP only (`codex mcp get`
    ///   against a throwaway `CODEX_HOME`: "not supported for stdio"); binary
    ///   strings: `sh -c`, "must output a JSON object of strings", "timed
    ///   out after 10 seconds", 64 KiB output cap, reserved headers refused.
    /// - Claude Code 2.1.332 `headersHelper`: a string on `http`, `sse` and
    ///   `ws` entries, run with `shell: true`, 10 s, "must return a JSON
    ///   object with string key-value pairs"; it sets
    ///   `CLAUDE_CODE_MCP_SERVER_NAME` / `_URL` and expands `${VAR}` in the
    ///   command before the shell sees it.
    /// - Grok Build 1.0.92 `headers_helper` (bundled user guide, "Headers from
    ///   a command"): HTTP and SSE, `sh -c`, a JSON object of string values,
    ///   10 s, run at every connect; sets `GROK_MCP_SERVER_*` and
    ///   `CLAUDE_CODE_MCP_SERVER_*`; `${VAR}` is expanded first.
    ///
    /// Cursor (cursor-agent 2026.09.18 bundle), Antigravity (agy and app
    /// bundle), Mistral Vibe 3.1.4 (package source) carry no helper; Muse
    /// Code 1.4.25's bundled import guide lists `headersHelper` and
    /// `http_headers_helper` as not supported; Gemini CLI is not installed
    /// and no helper is assumed.
    public var headerHelperKey: String? {
        switch self {
        case .codex: "http_headers_helper"
        case .claude: "headersHelper"
        case .grok: "headers_helper"
        case .cursor, .gemini, .antigravity, .mistralVibe, .muse: nil
        }
    }
    /// The agent expands `${VAR}` in the helper text itself before running it
    /// (Claude Code, Grok Build); Codex hands the text to the shell as is.
    var expandsHelperReferences: Bool { self == .claude || self == .grok }
    /// Variables the agent sets for the helper, by name.
    var helperContextVariables: [String] {
        switch self {
        case .claude: ["CLAUDE_CODE_MCP_SERVER_NAME", "CLAUDE_CODE_MCP_SERVER_URL"]
        case .grok: ["GROK_MCP_SERVER_NAME", "GROK_MCP_SERVER_URL", "CLAUDE_CODE_MCP_SERVER_NAME", "CLAUDE_CODE_MCP_SERVER_URL"]
        default: []
        }
    }
}

extension AgentLibraryService {
    /// Why a helper written for `source` would not do the same in `target`,
    /// or nil. Never runs the command; looks only at its text.
    static func helperPortability(_ helper: String, from source: AgentLibraryTarget,
                                  to target: AgentLibraryTarget) -> AgentMCPShareBlocker.Reason? {
        if source.expandsHelperReferences != target.expandsHelperReferences, helper.contains("${") {
            return .helperExpansionDiffers
        }
        // A variable only one side sets changes what the helper sees, in
        // either direction: lost in the target, or newly set by it.
        let differing = Set(source.helperContextVariables).symmetricDifference(target.helperContextVariables)
        if differing.contains(where: { helper.contains($0) }) { return .helperContextDiffers }
        return nil
    }
}

// MARK: - Share blockers

/// One reason a definition cannot be shared into one agent, from structured
/// data: which setting (a key name, never a value), why the target cannot
/// carry it, and whether leaving it out would break authentication — in
/// which case sharing without it is never offered.
public struct AgentMCPShareBlocker: Hashable, Sendable {
    public enum Setting: Hashable, Sendable {
        case serverName
        case transport(AgentMCPTransport)
        /// The definition itself: unreadable here, or missing a required field.
        case definition
        case headerHelper
        /// A header, by name.
        case header(String)
        /// An environment variable, by name.
        case environment(String)
        /// A native key of the source agent with no known meaning elsewhere.
        case agentSetting(String)
        /// An explicit `enabled = false`.
        case enabled
        /// Mistral Vibe's shell-split command line.
        case command
    }
    public enum Reason: String, Hashable, Sendable {
        /// The target has no such feature (no header helper, no SSE, no off switch).
        case targetLacksFeature
        /// A variable reference the target sends as written.
        case targetDoesNotExpand
        /// Literal `${…}` text the target would expand.
        case targetWouldExpand
        /// A reference shape the target cannot spell (embedded, renamed, default).
        case referenceShapeUnsupported
        /// `${VAR}` in a helper: expanded by one agent, left to the shell by the other.
        case helperExpansionDiffers
        /// The helper names a variable only the source agent sets for it.
        case helperContextDiffers
        case unknownSetting
        case nameRules
        case unreadable
        case shellCommand
        /// Vibe refuses static headers beside an `auth` block.
        case conflictingAuth
        /// The write refused it for a reason not itemised above.
        case other
    }
    public let setting: Setting
    public let reason: Reason
    public let source: AgentLibraryTarget?
    public let target: AgentLibraryTarget
    /// Leaving this setting out would change how the server authenticates.
    public let affectsAuthentication: Bool
    /// The `AgentLibraryError` code the share fails with.
    public let code: String

    public init(setting: Setting, reason: Reason, source: AgentLibraryTarget?, target: AgentLibraryTarget,
                affectsAuthentication: Bool, code: String) {
        self.setting = setting; self.reason = reason; self.source = source; self.target = target
        self.affectsAuthentication = affectsAuthentication; self.code = code
    }

    /// Native keys that carry a server's sign-in.
    static let authenticationKeys: Set<String> = [
        "auth", "oauth", "bearer_token", "bearer_token_env_var", "bearer_token_file", "scopes", "oauth_resource",
        "env_http_headers", "headersHelper", "http_headers_helper", "headers_helper",
    ]
    static func secretLooking(_ name: String) -> Bool {
        name.range(of: "(?i)(token|key|secret|password|passwd|auth|credential|cookie|session)",
                   options: .regularExpression) != nil
    }
}

extension AgentLibraryService {
    /// A server name the target's own rules reject.
    static func nameError(_ name: String, target: AgentLibraryTarget) -> Bool {
        guard !name.isEmpty, name.count <= 128,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return true }
        if target == .grok {
            guard name.range(of: #"^[A-Za-z_][A-Za-z0-9_-]*$"#, options: .regularExpression) != nil,
                  !name.contains("__"), !name.hasSuffix("_") else { return true }
        }
        if target == .mistralVibe {
            guard name.count <= 256,
                  name.range(of: #"^[A-Za-z0-9](?:[A-Za-z0-9_-]*[A-Za-z0-9])?$"#, options: .regularExpression) != nil else {
                return true
            }
        }
        return false
    }

    /// Every reason `definition` cannot be written into `target`, itemised.
    /// Mirrors `validationError`, `fields` and `AgentMCPReferences.encode`;
    /// when the write refuses for a reason not itemised here, one `.other`
    /// blocker carries its code, so a refusal is never without a reason.
    static func shareBlockers(_ definition: AgentMCPDefinition, to target: AgentLibraryTarget) -> [AgentMCPShareBlocker] {
        let source = definition.sourceTarget
        var out: [AgentMCPShareBlocker] = []
        func add(_ setting: AgentMCPShareBlocker.Setting, _ reason: AgentMCPShareBlocker.Reason,
                 _ code: AgentLibraryError, auth: Bool = false) {
            out.append(.init(setting: setting, reason: reason, source: source, target: target,
                             affectsAuthentication: auth, code: code.code))
        }
        if let error = validationError(definition, target: target) {
            if nameError(definition.name, target: target) {
                add(.serverName, .nameRules, .invalidDefinition)
            } else if definition.transport == .unknown {
                add(.definition, .unreadable, error)
            } else if error == .unsupportedTransport {
                add(.transport(definition.transport), .targetLacksFeature, error)
            } else {
                add(.definition, .unreadable, error)
            }
            return out
        }
        let sourceKeys = source.map(nativeKeys) ?? commonKeys
        let extras = definition.rawFields.filter { !sourceKeys.contains($0.key) }
        if let source, source != target {
            if let enabled = extras["enabled"], enabled != .bool(true), !target.supportsEnabled {
                add(.enabled, .targetLacksFeature, .unsupportedConversion)
            }
            let portable: Set<String> = source.isTOML && target.isTOML
                ? ["enabled", "startup_timeout_sec", "tool_timeout_sec"] : ["enabled"]
            for key in extras.keys.sorted() where !portable.contains(key) {
                add(.agentSetting(key), .unknownSetting, .unsupportedConversion,
                    auth: AgentMCPShareBlocker.authenticationKeys.contains(key))
            }
            if (source == .mistralVibe || target == .mistralVibe) && !isPlainCommand(definition.command) {
                add(.command, .shellCommand, .unsupportedConversion)
            }
        }
        if target == .mistralVibe, extras["auth"] != nil, !definition.headers.isEmpty {
            add(.agentSetting("auth"), .conflictingAuth, .unsupportedConversion, auth: true)
        }
        if let helper = definition.headersHelper {
            if target.headerHelperKey == nil {
                add(.headerHelper, .targetLacksFeature, .unsupportedConversion, auth: true)
            } else if let source, source != target, let reason = helperPortability(helper, from: source, to: target) {
                add(.headerHelper, reason, reason == .helperExpansionDiffers ? .unsupportedReference : .unsupportedConversion,
                    auth: true)
            }
        }
        out += referenceBlockers(definition, to: target)
        // The write is the authority: anything it refuses that is not
        // itemised above still gets a reason.
        let actual: AgentLibraryError?
        do { _ = try fields(definition, target: target, existing: nil); actual = nil }
        catch { actual = error as? AgentLibraryError ?? .unsupportedConversion }
        if let actual, out.isEmpty { add(.definition, .other, actual) }
        return out
    }

    /// The per-value checks `AgentMCPReferences.encode` makes for a new entry.
    static func referenceBlockers(_ definition: AgentMCPDefinition, to target: AgentLibraryTarget) -> [AgentMCPShareBlocker] {
        let remote = definition.transport != .stdio
        var out: [AgentMCPShareBlocker] = []
        func add(_ prefix: String, _ key: String, _ reason: AgentMCPShareBlocker.Reason) {
            let setting: AgentMCPShareBlocker.Setting = prefix == "headers." ? .header(key) : .environment(key)
            out.append(.init(setting: setting, reason: reason, source: definition.sourceTarget, target: target,
                             affectsAuthentication: prefix == "headers." || AgentMCPShareBlocker.secretLooking(key),
                             code: AgentLibraryError.unsupportedReference.code))
        }
        let values: [(String, String, String)] = remote
            ? definition.headers.keys.sorted().map { ("headers.", $0, definition.headers[$0]!) }
            : definition.environment.keys.sorted().map { ("env.", $0, definition.environment[$0]!) }
        var bearerTaken = false
        for (prefix, key, value) in values {
            let literal = definition.literalValues.contains(prefix + key)
            let reference = !literal && AgentMCPReferences.hasReference(value)
            switch target.referenceSyntax {
            case .none:
                if reference { add(prefix, key, .targetDoesNotExpand) }
            case .dollar, .cursor:
                if target == .muse { continue }
                if literal { add(prefix, key, .targetWouldExpand); continue }
                if target == .gemini, AgentMCPReferences.hasBareName(value) { add(prefix, key, .targetWouldExpand); continue }
                if target == .cursor {
                    if AgentMCPReferences.cursorReference.firstMatch(in: value, range: AgentMCPReferences.range(value)) != nil {
                        add(prefix, key, .targetWouldExpand)
                    } else if reference, AgentMCPReferences.hasDefault(value) {
                        add(prefix, key, .referenceShapeUnsupported)
                    }
                }
            case .codex:
                guard reference else { continue }
                if prefix == "headers." {
                    if !bearerTaken, AgentMCPReferences.bearer(key, value) != nil { bearerTaken = true; continue }
                    if AgentMCPReferences.whole(value) != nil { continue }
                } else if AgentMCPReferences.whole(value) == key { continue }
                add(prefix, key, .referenceShapeUnsupported)
            }
        }
        return out
    }
}

// MARK: - Endpoint identity

/// What a server is, independent of its name: the normalised URL of a
/// remote server, or a command's file name plus its significant arguments.
/// When the significant part cannot be determined the endpoint is unknown,
/// and an unknown endpoint matches nothing — not even another unknown one.
public struct AgentMCPEndpoint: Hashable, Sendable {
    public enum Kind: String, Sendable { case remote, command, unknown }
    public let kind: Kind
    /// The normalised form. May hold a URL path, query or arguments, so it
    /// is never shown or logged; `id` is its digest.
    let key: String
    /// Host (and non-default port), or command file name and package.
    public let label: String?

    public static let unknown = AgentMCPEndpoint(kind: .unknown, key: "", label: nil)

    public var id: String? { kind == .unknown ? nil : "mcp-endpoint:" + AgentLibraryFiles.digest(Data(key.utf8)) }
    public func matches(_ other: AgentMCPEndpoint) -> Bool {
        kind != .unknown && kind == other.kind && key == other.key
    }

    public static func of(_ definition: AgentMCPDefinition) -> AgentMCPEndpoint {
        switch definition.transport {
        case .unknown: return .unknown
        case .http, .sse:
            guard let url = definition.url, let remote = remote(url) else { return .unknown }
            return remote
        case .stdio:
            guard let command = definition.command else { return .unknown }
            return Self.command(command, args: definition.args, shellSplit: definition.sourceTarget == .mistralVibe)
        }
    }

    /// Scheme and host case-folded, default port removed, trailing slashes
    /// and an empty query ignored, user info and fragment dropped; path
    /// case kept. A URL holding a variable reference is unknown.
    static func remote(_ text: String) -> AgentMCPEndpoint? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains("$"), let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(), !host.isEmpty else { return nil }
        var port = components.port
        if (scheme == "http" && port == 80) || (scheme == "https" && port == 443) { port = nil }
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        let query = components.percentEncodedQuery.flatMap { $0.isEmpty ? nil : $0 }
        let authority = host + (port.map { ":" + String($0) } ?? "")
        let key = "url:" + scheme + "://" + authority + path + (query.map { "?" + $0 } ?? "")
        return .init(kind: .remote, key: key, label: VisibleSecretRedactor.redact(authority))
    }

    /// Launchers that run whatever their arguments say, without a package
    /// argument the Library can single out.
    static let opaqueLaunchers: Set<String> = [
        "sh", "bash", "zsh", "fish", "dash", "env", "uv", "bun", "deno", "java", "go", "cargo", "ruby", "php",
        "perl", "dotnet", "npm", "pnpm", "yarn", "make", "just", "sudo", "nohup", "exec", "xargs", "cmd", "powershell", "pwsh",
    ]

    static func command(_ command: String, args: [String], shellSplit: Bool) -> AgentMCPEndpoint {
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.contains("$"),
              !(shellSplit && trimmed.contains(where: \.isWhitespace)) else { return .unknown }
        let file = (trimmed as NSString).lastPathComponent
        guard !file.isEmpty, !args.contains(where: { $0.contains("${") || $0.contains("$(") }) else { return .unknown }
        let base = file.lowercased()
        let significant: [String]?
        switch base {
        case "npx", "bunx", "pnpx":
            significant = npmPackage(args).map { [$0] }
        case "uvx":
            significant = uvxPackage(args)
        case "pipx":
            significant = pipxPackage(args)
        case "node", "nodejs":
            significant = scriptArgument(args, refused: ["-e", "--eval", "-p", "--print", "-r", "--require", "--import",
                                                         "--loader", "--experimental-loader", "-C", "--conditions"])
                .map { [$0] }
        case "docker", "podman":
            significant = containerImage(args).map { ["run", $0] }
        default:
            if Self.isPython(base) {
                significant = pythonTarget(args)
            } else if opaqueLaunchers.contains(base) {
                significant = nil
            } else {
                // A program of its own: the program is the server; its
                // arguments are settings.
                significant = []
            }
        }
        guard let significant else { return .unknown }
        let name = Self.isPython(base) ? "python" : file
        let words = [name] + significant
        return .init(kind: .command, key: "cmd:" + words.joined(separator: "\u{0}"),
                     label: VisibleSecretRedactor.redact(words.joined(separator: " ")))
    }

    /// A Python interpreter's own name (`python`, `python3`, `python3.12`,
    /// `pythonw`, `python3.12w`), not a program that merely starts with it.
    static func isPython(_ base: String) -> Bool {
        base.range(of: #"^python(\d+(\.\d+)?)?w?$"#, options: .regularExpression) != nil
    }

    /// The first positional argument after the options a runner takes, or
    /// nil when an option the Library does not know could take a value.
    static func firstPositional(_ args: ArraySlice<String>, flags: Set<String>, valued: Set<String>,
                                refused: Set<String> = []) -> (value: String, rest: ArraySlice<String>, options: [String: String])? {
        var options: [String: String] = [:]
        var index = args.startIndex
        while index < args.endIndex {
            let arg = args[index]
            if arg == "--" { index += 1; break }
            guard arg.hasPrefix("-"), arg.count > 1 else { break }
            let name = arg.split(separator: "=", maxSplits: 1).first.map(String.init) ?? arg
            if refused.contains(name) { return nil }
            if arg.contains("=") {
                guard valued.contains(name) || flags.contains(name) else { return nil }
                options[name] = String(arg.split(separator: "=", maxSplits: 1).last ?? "")
                index += 1
            } else if flags.contains(name) {
                index += 1
            } else if valued.contains(name) {
                guard index + 1 < args.endIndex else { return nil }
                options[name] = args[index + 1]
                index += 2
            } else {
                return nil
            }
        }
        guard index < args.endIndex, !args[index].isEmpty else { return nil }
        return (args[index], args[(index + 1)...], options)
    }

    /// `npx -y @scope/pkg@1.2.3` → `@scope/pkg`; a local path → its file name.
    static func npmPackage(_ args: [String]) -> String? {
        guard let found = firstPositional(args[...], flags: ["-y", "--yes", "-q", "--quiet", "--silent", "--no-install",
                                                                 "--prefer-offline", "--no"],
                                          valued: [], refused: ["-p", "--package", "-c", "--call"]) else { return nil }
        var spec = found.value
        // A URL, git or file spec can carry a credential in its query and
        // names no registry package: unknown, never shown.
        // A registry name or version never contains a colon, scoped or not.
        if spec.contains(":") { return nil }
        if spec.hasPrefix(".") || spec.hasPrefix("/") || spec.hasPrefix("~") { return (spec as NSString).lastPathComponent }
        if let at = spec.lastIndex(of: "@"), at != spec.startIndex { spec = String(spec[..<at]) }
        return spec.isEmpty ? nil : spec
    }

    /// `mcp-server-fetch==1.0`, `pkg[extra]@2` → `mcp-server-fetch`, `pkg` (case-folded, as PyPI compares).
    static func pythonPackage(_ spec: String) -> String? {
        if spec.contains("://") || spec.hasPrefix("git+") || spec.hasPrefix(".") || spec.hasPrefix("/") { return nil }
        let cut = spec.firstIndex { "=<>!~@[; ".contains($0) } ?? spec.endIndex
        let name = spec[..<cut].lowercased().replacingOccurrences(of: "_", with: "-")
        return name.isEmpty ? nil : name
    }

    static func uvxPackage(_ args: [String]) -> [String]? {
        guard let found = firstPositional(args[...], flags: ["-q", "--quiet", "--isolated", "--offline", "--no-cache",
                                                                 "-n", "--refresh", "--no-progress", "--native-tls"],
                                          valued: ["-p", "--python", "--with", "--index-url", "--extra-index-url",
                                                   "--index", "--default-index", "--from"]) else { return nil }
        if let from = found.options["--from"] {
            guard let package = pythonPackage(from) else { return nil }
            return [package, found.value]
        }
        return pythonPackage(found.value).map { [$0] }
    }

    static func pipxPackage(_ args: [String]) -> [String]? {
        guard args.first == "run",
              let found = firstPositional(args.dropFirst(), flags: ["--no-cache", "-q", "--quiet", "-v", "--verbose"],
                                          valued: ["--spec", "--python", "--pip-args", "--index-url"]) else { return nil }
        if let spec = found.options["--spec"] {
            guard let package = pythonPackage(spec) else { return nil }
            return ["run", package, found.value]
        }
        return pythonPackage(found.value).map { ["run", $0] }
    }

    /// The script a runtime starts, by file name.
    /// Node options known to take no value. Any other option written without
    /// `=` may take the next argument as its value (`--env-file a.env`), so
    /// the script cannot be located safely and the endpoint is unknown.
    static let nodeFlagOptions: Set<String> = [
        "--no-warnings", "--enable-source-maps", "--trace-warnings", "--no-deprecation", "--trace-deprecation",
        "--inspect", "--inspect-brk", "--experimental-modules", "--experimental-vm-modules",
        "--experimental-specifier-resolution", "--no-experimental-fetch", "--expose-gc", "--preserve-symlinks",
        "--harmony", "--abort-on-uncaught-exception", "--watch", "--use-strict", "--pending-deprecation",
        "--experimental-strip-types", "--experimental-transform-types", "--no-addons"
    ]

    static func scriptArgument(_ args: [String], refused: Set<String>) -> String? {
        var index = 0
        while index < args.count, args[index].hasPrefix("-") {
            let parts = args[index].split(separator: "=", maxSplits: 1).map(String.init)
            let name = parts.first ?? args[index]
            if refused.contains(name) { return nil }
            if parts.count == 1, !nodeFlagOptions.contains(name) { return nil }
            index += 1
        }
        guard index < args.count, !args[index].isEmpty else { return nil }
        return (args[index] as NSString).lastPathComponent
    }

    static func pythonTarget(_ args: [String]) -> [String]? {
        var index = 0
        while index < args.count, args[index].hasPrefix("-") {
            switch args[index] {
            case "-m":
                guard index + 1 < args.count, !args[index + 1].isEmpty else { return nil }
                return ["-m", args[index + 1]]
            case "-c", "-W", "-X", "--check-hash-based-pycs": return nil
            default: index += 1
            }
        }
        guard index < args.count, !args[index].isEmpty else { return nil }
        return [(args[index] as NSString).lastPathComponent]
    }

    /// `docker run -i --rm -e X ghcr.io/org/server:1.2` → `ghcr.io/org/server`.
    static func containerImage(_ args: [String]) -> String? {
        guard args.first == "run",
              let found = firstPositional(args.dropFirst(),
                                          flags: ["-i", "-t", "-it", "-ti", "--rm", "-d", "--init", "--interactive", "--tty",
                                                  "--detach", "--privileged", "--read-only"],
                                          valued: ["-e", "--env", "-v", "--volume", "--name", "-p", "--publish", "--network",
                                                   "--env-file", "-w", "--workdir", "-u", "--user", "--entrypoint",
                                                   "--mount", "--platform", "-l", "--label", "--pull"]) else { return nil }
        var image = found.value
        if let digest = image.range(of: "@") { image = String(image[..<digest.lowerBound]) }
        if let colon = image.lastIndex(of: ":"), !image[colon...].contains("/") { image = String(image[..<colon]) }
        return image.isEmpty ? nil : image.lowercased()
    }
}

// MARK: - Setting differences

/// One setting that differs between two definitions of the same server:
/// names only. Values that may be secrets (headers, environment, helper
/// output) are compared and reported as same or different, never shown.
public struct AgentMCPSettingDifference: Hashable, Sendable {
    public enum Setting: Hashable, Sendable {
        case transport
        /// The URL as written, or the command path, differs (same endpoint).
        case address
        case arguments
        /// How the server signs in: header helper, written-out or referenced
        /// `Authorization`, the agent's own sign-in keys, or none.
        case authentication
        case headerHelper
        case header(String)
        case environment(String)
        case timeout(String)
        case enabled
        case agentSetting(String)
    }
    public enum Change: String, Sendable {
        /// The base has it; this definition does not.
        case missing
        /// Only this definition has it.
        case added
        /// Both have it, with different values.
        case value
        /// Same text, but literal on one side and a variable reference on the other.
        case kind
    }
    public let setting: Setting
    public let change: Change
    public init(setting: Setting, change: Change) { self.setting = setting; self.change = change }
}

extension AgentLibraryService {
    static let timeoutKeys: Set<String> = ["startup_timeout_sec", "tool_timeout_sec", "startup_timeout_ms", "timeout",
                                           "request_timeout_ms", "timeout_ms"]

    enum AuthenticationMethod: Equatable { case none, helper, header(reference: Bool), agent }
    static func authentication(_ definition: AgentMCPDefinition) -> AuthenticationMethod {
        guard definition.transport != .stdio else { return .none }
        if definition.headersHelper != nil { return .helper }
        if let key = definition.headers.keys.first(where: { $0.caseInsensitiveCompare("Authorization") == .orderedSame }) {
            let value = definition.headers[key]!
            return .header(reference: !definition.literalValues.contains("headers." + key) && AgentMCPReferences.hasReference(value))
        }
        if comparableExtras(definition).keys.contains(where: AgentMCPShareBlocker.authenticationKeys.contains) { return .agent }
        return .none
    }
    static func disabled(_ definition: AgentMCPDefinition) -> Bool {
        let extras = comparableExtras(definition)
        return extras["enabled"] == .bool(false) || extras["disabled"] == .bool(true)
    }

    /// What differs in `compared` relative to `base`, both decoded into the
    /// neutral form: key spellings, reference syntax and header-name case
    /// are already equal there.
    static func differences(base: AgentMCPDefinition, compared: AgentMCPDefinition) -> [AgentMCPSettingDifference] {
        var out: [AgentMCPSettingDifference] = []
        func add(_ setting: AgentMCPSettingDifference.Setting, _ change: AgentMCPSettingDifference.Change) {
            out.append(.init(setting: setting, change: change))
        }
        if base.transport != compared.transport { add(.transport, .value) }
        if base.url != compared.url || base.command != compared.command { add(.address, .value) }
        if base.args != compared.args { add(.arguments, .value) }
        if authentication(base) != authentication(compared) { add(.authentication, .value) }
        switch (base.headersHelper, compared.headersHelper) {
        case (nil, nil): break
        case (.some, nil): add(.headerHelper, .missing)
        case (nil, .some): add(.headerHelper, .added)
        case let (left?, right?):
            if left != right { add(.headerHelper, .value) }
            // Same text, run differently by the two agents.
            else if !sameHelper(base, compared) { add(.headerHelper, .kind) }
        }
        func compare(_ prefix: String, _ left: [String: String], _ right: [String: String], fold: Bool,
                     _ setting: (String) -> AgentMCPSettingDifference.Setting) {
            func keyed(_ map: [String: String]) -> [String: String] {
                Dictionary(map.keys.map { (fold ? $0.lowercased() : $0, $0) }, uniquingKeysWith: { first, _ in first })
            }
            let l = keyed(left), r = keyed(right)
            // Every spelling under one folded name, so names that differ only
            // by case are all compared, never collapsed to one.
            func spellings(_ map: [String: String], _ folded: String) -> [String] {
                map.filter { (fold ? $0.key.lowercased() : $0.key) == folded }
                    .map { $0.key + "\u{0}" + $0.value }.sorted()
            }
            for folded in Set(l.keys).union(r.keys).sorted() {
                if fold, let lk = l[folded], r[folded] != nil,
                   spellings(left, folded).count > 1 || spellings(right, folded).count > 1 {
                    if spellings(left, folded) != spellings(right, folded) { add(setting(lk), .value) }
                    continue
                }
                switch (l[folded], r[folded]) {
                case let (lk?, nil): add(setting(lk), .missing)
                case let (nil, rk?): add(setting(rk), .added)
                case let (lk?, rk?):
                    let ll = base.literalValues.contains(prefix + lk), rl = compared.literalValues.contains(prefix + rk)
                    if left[lk] != right[rk] { add(setting(lk), .value) }
                    else if ll != rl { add(setting(lk), .kind) }
                default: break
                }
            }
        }
        compare("headers.", base.headers, compared.headers, fold: true) { .header($0) }
        compare("env.", base.environment, compared.environment, fold: false) { .environment($0) }
        if disabled(base) != disabled(compared) { add(.enabled, .value) }
        let left = comparableExtras(base).filter { $0.key != "enabled" && $0.key != "disabled" }
        let right = comparableExtras(compared).filter { $0.key != "enabled" && $0.key != "disabled" }
        for key in Set(left.keys).union(right.keys).sorted() {
            let setting: AgentMCPSettingDifference.Setting = timeoutKeys.contains(key) ? .timeout(key) : .agentSetting(key)
            switch (left[key], right[key]) {
            case (.some, nil): add(setting, .missing)
            case (nil, .some): add(setting, .added)
            case let (l?, r?): if l != r { add(setting, .value) }
            default: break
            }
        }
        return out
    }
}

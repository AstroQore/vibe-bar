import Foundation

/// No default home, background sync, command execution or network handshake.
/// The host explicitly supplies the home and invokes individual operations.
public actor AgentLibraryService {
    let files: AgentLibraryFiles
    var desktopExecutable = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("VibeBarHook").path

    init(homeDirectory: URL, desktopExecutable: String) throws {
        files = try AgentLibraryFiles(homeDirectory: homeDirectory)
        beforeMCPReceiptWrite = nil
        self.desktopExecutable = desktopExecutable
    }
    var mcpReceiptRevision: String?
    var instructionReceiptRevision: String?
    var aliasReceiptRevision: String?
    var resourceReceiptRevision: String?
    var hookReceiptRevision: String?
    var blockReceiptRevision: String?
    let beforeMCPReceiptWrite: (@Sendable (URL) throws -> Void)?
    public init(homeDirectory: URL) throws {
        files = try AgentLibraryFiles(homeDirectory: homeDirectory)
        beforeMCPReceiptWrite = nil
    }
    /// Internal filesystem-failure injection; application callers cannot
    /// replace the receipt writer or bypass its revision checks.
    init(homeDirectory: URL, beforeMCPReceiptWrite: @escaping @Sendable (URL) throws -> Void) throws {
        files = try AgentLibraryFiles(homeDirectory: homeDirectory)
        self.beforeMCPReceiptWrite = beforeMCPReceiptWrite
    }
    /// Internal lock-timing injection, so tests wait milliseconds, not seconds.
    init(homeDirectory: URL, beforeMCPReceiptWrite: (@Sendable (URL) throws -> Void)? = nil,
         claudeLock: ClaudeConfigLock) throws {
        var files = try AgentLibraryFiles(homeDirectory: homeDirectory)
        files.claudeLock = claudeLock
        self.files = files
        self.beforeMCPReceiptWrite = beforeMCPReceiptWrite
    }

    public func mcpInventory() -> AgentMCPInventory {
        let receipts = try? mcpReceipts()
        var summaries: [AgentLibraryFileSummary] = []
        var found: [(AgentLibraryTarget, AgentLibraryFileSnapshot, AgentMCPDefinition)] = []
        for target in AgentLibraryTarget.allCases {
            do {
                let document = try mcpFile(target)
                summaries.append(.init(target: target, path: document.snapshot.logical.path,
                                       revision: document.snapshot.revision,
                                       status: document.snapshot.data == nil ? .missing : .ready, errorCode: nil))
                for name in document.entries.keys.sorted() {
                    let definition = Self.decode(name: name, fields: document.entries[name]!, target: target)
                    found.append((target, document.snapshot, definition))
                }
            } catch {
                let code = Self.code(error)
                summaries.append(.init(target: target, path: files.home.appendingPathComponent(target.mcpRelativePath).path,
                                       revision: "unavailable", status: Self.status(error), errorCode: code))
            }
        }
        // Computed once per inventory, never in a view.
        let endpoints = found.map { AgentMCPEndpoint.of($0.2) }
        let definitions = found.indices.map { index in
            let (target, snapshot, definition) = found[index]
            let endpoint = endpoints[index]
            let peers = found.filter { $0.0 != target && $0.2.name == definition.name }
            let error = Self.validationError(definition, target: target)
            let token = Self.operationToken(target: target, name: definition.name)
            let receipt = receipts?[token]
            let owned = receipt?.fingerprint == Self.definitionFingerprint(definition.rawFields)
            var blockers: [AgentLibraryTarget: [AgentMCPShareBlocker]] = [:]
            var unsupported: [AgentLibraryTarget: String] = [:]
            for other in AgentLibraryTarget.allCases where other != target {
                let items = Self.shareBlockers(definition, to: other)
                guard !items.isEmpty else { continue }
                blockers[other] = items
                unsupported[other] = Self.shareProblem(definition, to: other)?.code ?? items[0].code
            }
            var differences: [AgentLibraryTarget: [AgentMCPSettingDifference]] = [:]
            var aliases = Set<String>()
            for other in found.indices where other != index && endpoints[other].matches(endpoint) {
                let (peerTarget, _, peer) = found[other]
                if peer.name == definition.name {
                    if !Self.same(definition, peer) {
                        differences[peerTarget] = Self.differences(base: definition, compared: peer)
                    }
                } else {
                    aliases.insert(VisibleSecretRedactor.redact(peer.name) ?? "<redacted>")
                }
            }
            return AgentMCPDefinitionSummary(
                id: token,
                name: VisibleSecretRedactor.redact(definition.name) ?? "<redacted>", operationName: token, target: target,
                path: snapshot.logical.path, revision: snapshot.revision, transport: definition.transport,
                // Values, command paths, URLs and arguments are deliberately
                // absent, including values that don't resemble known secrets.
                redactedDescription: definition.transport.rawValue + " · args:" + String(definition.args.count)
                    + " · env:" + String(definition.environment.count) + " · headers:" + String(definition.headers.count),
                sharedWith: peers.map(\.0),
                matchingTargets: peers.filter { Self.same(definition, $0.2) }.map(\.0),
                status: error == nil ? .ready : .unsupported, errorCode: error?.code,
                projectionOwned: owned, sharedSourceTarget: owned ? receipt?.source : nil,
                groupID: "mcp-name:" + AgentLibraryFiles.digest(Data(definition.name.utf8)),
                unsupportedTargets: unsupported, shareBlockers: blockers,
                endpointID: endpoint.id, endpointLabel: endpoint.label,
                differences: differences, sameEndpointNames: aliases.sorted())
        }
        return .init(files: summaries, definitions: definitions)
    }

    public func readMCPDefinition(target: AgentLibraryTarget, name: String, expectedRevision: String) throws -> AgentMCPEditDocument {
        let document = try mcpFile(target, expectedRevision: expectedRevision)
        let actualName = try Self.lookup(name, target: target, entries: document.entries)
        return .init(definition: Self.decode(name: actualName, fields: document.entries[actualName]!, target: target),
                     revision: document.snapshot.revision)
    }

    /// The definition for the Library's own form: header and environment
    /// values in the target's native spelling, exactly as the file holds
    /// them (Muse's `$$`, Cursor's `${env:…}`, Gemini CLI's `$NAME`).
    /// Codex's variable-naming keys are shown as the reference they make
    /// (`Authorization: Bearer ${NAME}`, `${NAME}`). `saveMCPDefinition`
    /// takes this spelling back; sharing and comparison use the neutral
    /// `readMCPDefinition`.
    public func readMCPDefinitionForEditing(target: AgentLibraryTarget, name: String,
                                            expectedRevision: String) throws -> AgentMCPEditDocument {
        let document = try mcpFile(target, expectedRevision: expectedRevision)
        let actualName = try Self.lookup(name, target: target, entries: document.entries)
        let fields = document.entries[actualName]!
        var definition = Self.decode(name: actualName, fields: fields, target: target)
        let native = Self.nativeValues(fields, definition: definition, target: target)
        definition.headers = native.headers
        definition.environment = native.environment
        return .init(definition: definition, revision: document.snapshot.revision)
    }

    static func nativeValues(_ fields: [String: AgentLibraryValue], definition: AgentMCPDefinition,
                             target: AgentLibraryTarget) -> (headers: [String: String], environment: [String: String]) {
        let headers = fields[target.headerKey]?.stringMap ?? [:]
        let environment = fields["env"]?.stringMap ?? [:]
        return (Dictionary(uniqueKeysWithValues: definition.headers.map { ($0.key, headers[$0.key] ?? $0.value) }),
                Dictionary(uniqueKeysWithValues: definition.environment.map { ($0.key, environment[$0.key] ?? $0.value) }))
    }

    /// The Library's own create/edit form, fed by
    /// `readMCPDefinitionForEditing`. What the user types is in the
    /// target's own syntax: a reference where the target expands it
    /// (Cursor `${env:NAME}`, `${NAME}`, Gemini CLI's `$NAME`, Muse's `$$`
    /// escape), text where the target sends it as written. A value left as
    /// the form showed it keeps what the entry made of it (a Codex
    /// `env_vars` name stays a reference). Sharing never comes through
    /// here: its cross-agent rules live in `shareMCPDefinition`.
    public func saveMCPDefinition(target: AgentLibraryTarget, definition: AgentMCPDefinition,
                                  expectedRevision: String, replaceExisting: Bool = false) throws -> AgentLibraryMutationResult {
        let document = try mcpFile(target, expectedRevision: expectedRevision)
        let entry = document.entries[definition.name]
        let current = entry.map { Self.decode(name: definition.name, fields: $0, target: target) }
        // Compared native to native, so nothing is decoded twice.
        let shown = entry.flatMap { fields in current.map { Self.nativeValues(fields, definition: $0, target: target) } }
        var edited = definition
        edited.sourceTarget = target
        edited.literalValues = []
        var typed: [String: String] = [:]
        func read(_ prefix: String, _ values: [String: String], _ shown: [String: String],
                  _ neutral: [String: String]) throws -> [String: String] {
            var out: [String: String] = [:]
            for (key, value) in values {
                if shown[key] == value, let kept = neutral[key] {
                    out[key] = kept
                    if current?.literalValues.contains(prefix + key) == true { edited.literalValues.insert(prefix + key) }
                    continue
                }
                switch target.referenceSyntax {
                case .codex, .none:
                    out[key] = value
                    if AgentMCPReferences.hasReference(value) { edited.literalValues.insert(prefix + key) }
                case .dollar, .cursor:
                    // Muse text that is neither a reference nor an escape is not guessed.
                    guard let native = AgentMCPReferences.decodeValue(value, target: target) else {
                        throw AgentLibraryError.unsupportedReference
                    }
                    out[key] = native.text
                    if native.literal { edited.literalValues.insert(prefix + key) }
                    typed[prefix + key] = value
                }
            }
            return out
        }
        edited.headers = try read("headers.", definition.headers, shown?.headers ?? [:], current?.headers ?? [:])
        edited.environment = try read("env.", definition.environment, shown?.environment ?? [:], current?.environment ?? [:])
        return try writeMCPDefinition(target: target, definition: edited, expectedRevision: expectedRevision,
                                      replaceExisting: replaceExisting, typed: typed)
    }

    /// Every native write first withdraws the old incoming permission. Only
    /// shareMCPDefinition publishes a new receipt after a successful write.
    /// `typed`: the editor's own native spellings (`headers.<key>`,
    /// `env.<key>`), written as typed; empty for every share.
    func writeMCPDefinition(target: AgentLibraryTarget, definition: AgentMCPDefinition,
                            expectedRevision: String, replaceExisting: Bool,
                            typed: [String: String] = [:],
                            replaceSettings: Bool = false) throws -> AgentLibraryMutationResult {
        if let error = Self.validationError(definition, target: target) { throw error }
        let document = try mcpFile(target, expectedRevision: expectedRevision)
        let old = document.entries[definition.name]
        let desired = try Self.fields(definition, target: target,
                                      existing: replaceSettings ? old.map(Self.replacementBase(target)) : old, typed: typed)
        if let old {
            if old == desired { return .init(unchanged: [target]) }
            guard replaceExisting else { throw AgentLibraryError.sameNameConflict }
        }
        let data = try document.replacing(definition.name, fields: desired)
        _ = try files.prepareWrite(target.mcpRelativePath, data: data, expectedRevision: expectedRevision)
        try revokeMCPReceipts(target: target, name: definition.name)
        let backup = try files.write(target.mcpRelativePath, data: data, expectedRevision: expectedRevision)
        return .init(changed: [target], backups: [backup])
    }

    public func deleteMCPDefinition(target: AgentLibraryTarget, name: String, expectedRevision: String) throws -> AgentLibraryMutationResult {
        let document = try mcpFile(target, expectedRevision: expectedRevision)
        let actualName = try Self.lookup(name, target: target, entries: document.entries)
        let data = try document.replacing(actualName, fields: nil)
        _ = try files.prepareWrite(target.mcpRelativePath, data: data, expectedRevision: expectedRevision)
        try revokeMCPReceipts(target: target, name: actualName)
        let backup = try files.write(target.mcpRelativePath, data: data, expectedRevision: expectedRevision)
        return .init(changed: [target], backups: [backup])
    }

    /// Withdraw a share Vibe Bar made. Unlike `deleteMCPDefinition`, this
    /// refuses unless the receipt still names the definition as it stands on
    /// disk: the inventory a toggle was drawn from can go stale when the
    /// receipts file changes under an unchanged config revision, and a
    /// one-click withdrawal must not delete a definition the Library no
    /// longer owns.
    public func withdrawMCPShare(target: AgentLibraryTarget, name: String, expectedRevision: String) throws -> AgentLibraryMutationResult {
        let document = try mcpFile(target, expectedRevision: expectedRevision)
        let actualName = try Self.lookup(name, target: target, entries: document.entries)
        guard let fields = document.entries[actualName],
              let receipt = try mcpReceipts()[Self.operationToken(target: target, name: actualName)],
              receipt.fingerprint == Self.definitionFingerprint(fields) else {
            throw AgentLibraryError.notOwnedProjection
        }
        return try deleteMCPDefinition(target: target, name: actualName, expectedRevision: expectedRevision)
    }

    public func shareMCPDefinition(source: AgentLibraryTarget, name: String, sourceRevision: String,
                                   targets: [AgentLibraryTarget: String]) throws -> AgentLibraryMutationResult {
        let sourceDocument = try readMCPDefinition(target: source, name: name, expectedRevision: sourceRevision)
        let name = sourceDocument.definition.name
        if let error = Self.validationError(sourceDocument.definition, target: source) { throw error }
        var result = AgentLibraryMutationResult()
        for target in AgentLibraryTarget.allCases where targets[target] != nil {
            if target == source { result.unchanged.append(target); continue }
            // Every refusal says which setting and why; nothing is dropped.
            let blockers = Self.shareBlockers(sourceDocument.definition, to: target)
            do {
                // A source changed during a multi-target operation must not
                // be copied into the next target using its stale content.
                _ = try files.guarded(source.mcpRelativePath, revision: sourceRevision)
                let document = try mcpFile(target, expectedRevision: targets[target]!)
                var replaceExisting = false
                if let old = document.entries[name] {
                    if Self.same(sourceDocument.definition, Self.decode(name: name, fields: old, target: target)) {
                        result.unchanged.append(target)
                        continue
                    }
                    // What the target cannot carry is the reason, before ownership.
                    if let first = blockers.first {
                        throw AgentLibraryError(rawValue: first.code) ?? .unsupportedConversion
                    }
                    let receipt = try mcpReceipts()[Self.operationToken(target: target, name: name)]
                    guard receipt?.source == source, receipt?.fingerprint == Self.definitionFingerprint(old) else {
                        throw AgentLibraryError.sameNameConflict
                    }
                    replaceExisting = true
                }
                if let first = blockers.first {
                    throw AgentLibraryError(rawValue: first.code) ?? .unsupportedConversion
                }
                let change = try writeMCPDefinition(target: target, definition: sourceDocument.definition,
                                                    expectedRevision: targets[target]!, replaceExisting: replaceExisting)
                result.changed += change.changed; result.unchanged += change.unchanged
                result.backups += change.backups
                let written = try mcpFile(target)
                guard let fields = written.entries[name] else { throw AgentLibraryError.ioFailure }
                let token = Self.operationToken(target: target, name: name)
                // Never re-publish a pre-revocation local snapshot: direct
                // edits/deletes and other selected writes may withdraw keys.
                var receipts = try mcpReceipts()
                receipts[token] = .init(source: source, target: target, name: name,
                                        fingerprint: Self.definitionFingerprint(fields))
                try saveMCPReceipts(receipts)
            } catch {
                let code = Self.code(error)
                result.problems.append(.init(target: target, code: code,
                                             blockers: blockers.contains { $0.code == code } ? blockers : []))
            }
        }
        return result
    }

    public func restoreBackup(id: String, expectedRevision: String) throws -> AgentLibraryMutationResult {
        let record = try files.backup(id)
        _ = try files.prepareRestore(record, expectedRevision: expectedRevision)
        if let target = AgentLibraryTarget.allCases.first(where: { $0.mcpRelativePath == record.relativePath }) {
            // Restoring a whole native config withdraws all incoming
            // permissions for this target, even if some values coincide.
            try revokeMCPReceipts(target: target)
        } else if let resource = AgentResourceFormatter.parse(relativePath: record.relativePath) {
            // Restoring a resource file hands it back to whoever wrote it.
            var receipts = try resourceReceipts()
            let key = AgentResourceReceipt.key(resource.kind, resource.target, resource.name)
            if receipts.removeValue(forKey: key) != nil { try saveResourceReceipts(receipts) }
        } else if let format = AgentHookFormat.writable.first(where: { $0.relativePath == record.relativePath }) {
            // Every hook entry in a restored file goes back to whoever wrote it.
            try revokeHookReceipts(target: format.target)
        } else if let target = AgentLibraryTarget.allCases.first(where: { $0.instructionRelativePath == record.relativePath }) {
            // This entry point replaces a projection leaf, unlike an
            // instruction edit through a link that only updates its source.
            var receipts = try instructionReceipts()
            if receipts.removeValue(forKey: target.rawValue) != nil { try saveInstructionReceipts(receipts) }
        } else if AgentLibraryTarget.allCases.contains(where: { $0.instructionAliasRelativePaths.contains(record.relativePath) }) {
            // A restored alias location is the user's again.
            try revokeAliasReceipt(relative: record.relativePath)
        }
        if files.instructionPaths.contains(record.relativePath) {
            // A restored instruction file's blocks are no longer as the Library wrote them.
            try revokeBlockReceipts(relative: record.relativePath)
        }
        let backup = try files.restore(record, expectedRevision: expectedRevision)
        let target = AgentLibraryTarget.allCases.first {
            $0.mcpRelativePath == record.relativePath || $0.instructionRelativePath == record.relativePath
        } ?? AgentResourceFormatter.parse(relativePath: record.relativePath)?.target
            ?? AgentHookFormat.writable.first { $0.relativePath == record.relativePath }?.target
            ?? AgentLibraryTarget.allCases.first { $0.instructionAliasRelativePaths.contains(record.relativePath) }
        var result = AgentLibraryMutationResult(changed: target.map { [$0] } ?? [], backups: [backup])
        // A restored host file that no longer leads to the shared file takes
        // Vibe Bar's alias links with it, as a withdrawal does.
        if let host = AgentLibraryTarget.allCases.first(where: { $0.instructionRelativePath == record.relativePath }),
           hostShares(host) == false {
            result.merge(withdrawInstructionAliases(host: host))
        }
        return result
    }

    struct MCPFile {
        let target: AgentLibraryTarget
        let snapshot: AgentLibraryFileSnapshot
        let entries: [String: [String: AgentLibraryValue]]
        let json: AgentLibraryJSONText?
        let toml: AgentLibraryTOML?
        /// The file with only `name`'s entry added, changed or removed; every
        /// other byte stays (`AgentLibraryJSONText`, `AgentLibraryTOML`).
        func replacing(_ name: String, fields: [String: AgentLibraryValue]?) throws -> Data {
            if let toml { return try toml.replacing(name, fields: fields, multilineArrays: target == .grok) }
            var root = json?.value ?? [:]
            var servers = entries.mapValues(AgentLibraryValue.object)
            if let fields { servers[name] = .object(fields) } else { servers.removeValue(forKey: name) }
            root["mcpServers"] = .object(servers)
            return try json?.patched(root) ?? AgentLibraryJSONText.render(root)
        }
    }
    func mcpFile(_ target: AgentLibraryTarget, expectedRevision: String? = nil) throws -> MCPFile {
        let snapshot = try expectedRevision.map { try files.guarded(target.mcpRelativePath, revision: $0) }
            ?? files.snapshot(target.mcpRelativePath)
        if target.isTOML {
            let toml = try AgentLibraryTOML(snapshot.data, arrayTables: target.tomlArrayTables)
            return .init(target: target, snapshot: snapshot, entries: toml.entries, json: nil, toml: toml)
        }
        let text = try snapshot.data.map { try AgentLibraryJSONText($0, allowComments: target.allowsJSONComments) }
        let root = text?.value ?? [:]
        var entries: [String: [String: AgentLibraryValue]] = [:]
        if let servers = root["mcpServers"] {
            guard let object = servers.object else { throw AgentLibraryError.invalidDocument }
            for (name, value) in object {
                guard let fields = value.object else { throw AgentLibraryError.invalidDefinition }
                entries[name] = fields
            }
        }
        return .init(target: target, snapshot: snapshot, entries: entries, json: text, toml: nil)
    }

    static let commonKeys: Set<String> = ["type", "transport", "command", "args", "env", "url", "httpUrl", "serverUrl",
                                          "headers", "http_headers", "headersHelper", "http_headers_helper", "headers_helper"]
    static func nativeKeys(_ target: AgentLibraryTarget) -> Set<String> {
        let base: Set<String> = ["command", "args", "env"]
        switch target {
        // Codex's variable-naming keys are written from the headers and
        // environment (`AgentMCPReferences`).
        case .codex: return base.union(["url", "http_headers", "type", "bearer_token_env_var", "env_http_headers", "env_vars",
                                        "http_headers_helper"])
        // `type` (`http` / `sse`) beside `url` is Gemini CLI's own transport name.
        case .gemini: return base.union(["url", "httpUrl", "headers", "type"])
        // No `type`: Antigravity's `url` (or legacy `serverUrl`) is always Streamable HTTP.
        case .antigravity: return base.union(["url", "serverUrl", "headers"])
        // The header helper is one of the agent's own keys (`headerHelperKey`).
        case .claude: return base.union(["type", "url", "headers", "headersHelper"])
        case .grok: return base.union(["type", "url", "headers", "headers_helper"])
        case .cursor: return base.union(["type", "url", "headers"])
        // `transport` is required by Vibe and names Muse's transport.
        case .mistralVibe, .muse: return base.union(["transport", "url", "headers"])
        }
    }
    /// A Vibe `command` string is split with shell rules; elsewhere it is a
    /// single executable. Only a command that splits into itself means the
    /// same in both places.
    static func isPlainCommand(_ command: String?) -> Bool {
        guard let command else { return true }
        return command.range(of: #"^[A-Za-z0-9_@%+=:,./~-]+$"#, options: .regularExpression) != nil
    }
    static func decode(name: String, fields: [String: AgentLibraryValue], target: AgentLibraryTarget) -> AgentMCPDefinition {
        let explicit = fields["type"]?.string
        let transport: AgentMCPTransport
        let url: String?
        if target == .antigravity {
            let remote = fields["url"]?.string ?? fields["serverUrl"]?.string
            transport = remote == nil ? .stdio : .http; url = remote
        } else if target == .mistralVibe || target == .muse {
            // An explicit transport: Vibe requires one; Muse's defaults to stdio.
            let named = fields["transport"]?.string ?? (target == .muse ? "stdio" : nil)
            let remote = fields["url"]?.string
            switch named {
            case "stdio": transport = remote == nil ? .stdio : .unknown
            case "streamable-http" where target == .mistralVibe, "http" where target == .mistralVibe,
                 "streamable_http" where target == .muse:
                transport = remote == nil ? .unknown : .http
            default: transport = .unknown
            }
            url = remote
        } else if target == .gemini, let http = fields["httpUrl"]?.string { transport = .http; url = http }
        else if target == .gemini, let remote = fields["url"]?.string {
            // Gemini CLI reads `url` as SSE unless `type` says `http`
            // (Streamable HTTP); any other explicit value is not guessed.
            switch explicit {
            case nil, "sse": transport = .sse
            case "http": transport = .http
            default: transport = .unknown
            }
            url = remote
        } else if let remote = fields["url"]?.string {
            transport = (target == .gemini || explicit == "sse") ? .sse : (explicit == nil || explicit == "http" ? .http : .unknown)
            url = remote
        } else { transport = explicit == nil || explicit == "stdio" ? .stdio : .unknown; url = nil }
        var definition = AgentMCPDefinition(name: name, transport: transport, command: fields["command"]?.string,
                                            args: fields["args"]?.strings ?? [], environment: fields["env"]?.stringMap ?? [:],
                                            url: url, headers: fields[target.headerKey]?.stringMap ?? [:],
                                            rawFields: fields, sourceTarget: target)
        for key in ["command", "url", "httpUrl", "serverUrl"] where fields[key] != nil && fields[key]?.string == nil {
            definition.transport = .unknown
        }
        if fields["args"] != nil && fields["args"]?.strings == nil { definition.transport = .unknown }
        if target != .antigravity && fields["type"] != nil && fields["type"]?.string == nil { definition.transport = .unknown }
        if fields["transport"] != nil && fields["transport"]?.string == nil { definition.transport = .unknown }
        if fields["env"] != nil && fields["env"]?.stringMap == nil { definition.transport = .unknown }
        if fields[target.headerKey] != nil && fields[target.headerKey]?.stringMap == nil { definition.transport = .unknown }
        if fields["httpUrl"] != nil && fields["url"] != nil { definition.transport = .unknown }
        if target == .antigravity, let serverURL = fields["serverUrl"], let url = fields["url"], serverURL != url {
            definition.transport = .unknown
        }
        if let key = target.headerHelperKey, let raw = fields[key] {
            // A helper that is not a non-blank command, or one on a command
            // server, is something the agent itself refuses or ignores: shown
            // read-only, never rewritten.
            if let helper = raw.string, !helper.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               definition.transport == .http || definition.transport == .sse {
                definition.headersHelper = helper
            } else {
                definition.transport = .unknown
            }
        }
        if definition.transport != .unknown { AgentMCPReferences.decode(&definition, fields: fields, target: target) }
        return definition
    }
    static func validationError(_ definition: AgentMCPDefinition, target: AgentLibraryTarget) -> AgentLibraryError? {
        // Grok's confirmed name rules; Vibe rewrites any other name
        // (`normalize_mcp_server_name`), so only its own normal form is written there.
        if nameError(definition.name, target: target) { return .invalidDefinition }
        if definition.transport == .unknown { return .unsupportedTransport }
        // Codex has no SSE; Antigravity, Vibe and Muse accept only Streamable HTTP remotes.
        if definition.transport == .sse && [.codex, .antigravity, .mistralVibe, .muse].contains(target) {
            return .unsupportedTransport
        }
        if definition.transport == .stdio {
            if definition.command?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
                || definition.url != nil || !definition.headers.isEmpty
                || definition.headersHelper != nil { return .invalidDefinition }
        } else {
            guard definition.command == nil, definition.args.isEmpty, definition.environment.isEmpty,
                  let url = definition.url, let components = URLComponents(string: url),
                  ["http", "https"].contains(components.scheme?.lowercased() ?? ""), components.host != nil else {
                return .invalidDefinition
            }
            if let helper = definition.headersHelper, helper.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .invalidDefinition
            }
        }
        return nil
    }
    /// Whether `definition` could be written into `target` at all, before
    /// any revision or same-name check: the capability the share toggle
    /// shows, from the same validation and conversion the write uses.
    static func shareProblem(_ definition: AgentMCPDefinition, to target: AgentLibraryTarget) -> AgentLibraryError? {
        if let error = validationError(definition, target: target) { return error }
        do { _ = try fields(definition, target: target, existing: nil) }
        catch { return error as? AgentLibraryError ?? .unsupportedConversion }
        return nil
    }
    static func fields(_ definition: AgentMCPDefinition, target: AgentLibraryTarget,
                        existing: [String: AgentLibraryValue]?,
                        typed: [String: String] = [:]) throws -> [String: AgentLibraryValue] {
        let sourceKeys = definition.sourceTarget.map(nativeKeys) ?? commonKeys
        var extras = definition.rawFields.filter { !sourceKeys.contains($0.key) }
        if let source = definition.sourceTarget, source != target {
            if case .bool(true)? = extras["enabled"] {
                if !target.supportsEnabled { extras.removeValue(forKey: "enabled") }
            } else if extras["enabled"] != nil && !target.supportsEnabled {
                throw AgentLibraryError.unsupportedConversion
            }
            let portable: Set<String> = source.isTOML && target.isTOML
                ? ["enabled", "startup_timeout_sec", "tool_timeout_sec"] : ["enabled"]
            if extras.keys.contains(where: { !portable.contains($0) }) { throw AgentLibraryError.unsupportedConversion }
            // A Vibe command is shell-split; any other agent's is one executable.
            if (source == .mistralVibe || target == .mistralVibe) && !isPlainCommand(definition.command) {
                throw AgentLibraryError.unsupportedConversion
            }
        }
        if target == .mistralVibe, extras["auth"] != nil, !definition.headers.isEmpty {
            // Vibe refuses top-level headers beside an `[auth]` block.
            throw AgentLibraryError.unsupportedConversion
        }
        let encoded = try AgentMCPReferences.encode(definition, target: target, existing: existing, typed: typed)
        var fields = (existing ?? [:]).filter { !nativeKeys(target).contains($0.key) }
        fields.merge(extras) { _, new in new }
        fields.merge(encoded.extra) { _, new in new }
        if definition.transport == .stdio {
            fields["command"] = .string(definition.command!)
            // Every target reads a missing `args` as none: written only when
            // there are some or the entry already spells it out.
            if !definition.args.isEmpty || existing?["args"] != nil {
                fields["args"] = .array(definition.args.map(AgentLibraryValue.string))
            }
            if !encoded.environment.isEmpty { fields["env"] = .object(encoded.environment.mapValues(AgentLibraryValue.string)) }
            // Gemini CLI: `type` is one of its own keys, so an in-place save
            // keeps a user's explicit `type = "stdio"`.
            if target == .gemini, existing?["type"]?.string == "stdio" { fields["type"] = .string("stdio") }
        } else {
            // Gemini CLI: keep a user's `url` + `type = "http"` spelling;
            // otherwise Streamable HTTP is `httpUrl` and SSE is `url`.
            let keepGeminiType = target == .gemini && existing?["type"]?.string == definition.transport.rawValue
                && existing?["url"] != nil && [.http, .sse].contains(definition.transport)
            fields[target == .gemini && definition.transport == .http && !keepGeminiType ? "httpUrl" : "url"] = .string(definition.url!)
            if keepGeminiType { fields["type"] = .string(definition.transport.rawValue) }
            if !encoded.headers.isEmpty { fields[target.headerKey] = .object(encoded.headers.mapValues(AgentLibraryValue.string)) }
            if let helper = definition.headersHelper {
                // Written in the target's own key; refused where the target
                // has none or would not run it the same way. Never dropped.
                guard let key = target.headerHelperKey else { throw AgentLibraryError.unsupportedConversion }
                if let source = definition.sourceTarget, source != target,
                   let reason = helperPortability(helper, from: source, to: target) {
                    throw reason == .helperExpansionDiffers ? AgentLibraryError.unsupportedReference
                        : AgentLibraryError.unsupportedConversion
                }
                fields[key] = .string(helper)
            }
        }
        // `type` only where the agent needs it to tell the transport: Claude
        // Code reads an entry without one as stdio, Grok and Cursor a `url`
        // without one as Streamable HTTP. A `type` the user's entry already
        // has, saying the same transport, stays.
        let needsType = (target == .claude && definition.transport != .stdio)
            || ((target == .cursor || target == .grok) && definition.transport == .sse)
        if [.claude, .cursor, .grok].contains(target),
           needsType || existing?["type"]?.string == definition.transport.rawValue {
            fields["type"] = .string(definition.transport.rawValue)
        }
        let kept = existing?["transport"]
        if target == .mistralVibe {
            // Vibe's `http` and `streamable-http` are the same client; keep the user's spelling.
            fields["transport"] = definition.transport == .stdio ? .string("stdio")
                : kept == .string("http") ? .string("http") : .string("streamable-http")
        } else if target == .muse {
            // Muse reads an entry without `transport` as stdio; only HTTP needs it.
            if definition.transport != .stdio { fields["transport"] = .string("streamable_http") }
            else if kept != nil { fields["transport"] = .string("stdio") }
        }
        return fields
    }
    /// For a replacement ("use this version everywhere"): only the target's
    /// own spellings of the settings the Library converts stay as a base,
    /// so their bytes are kept where the meaning is unchanged; every other
    /// key the target holds and the source does not is removed.
    static func replacementBase(_ target: AgentLibraryTarget) -> ([String: AgentLibraryValue]) -> [String: AgentLibraryValue] {
        { old in old.filter { nativeKeys(target).contains($0.key) } }
    }
    static func same(_ left: AgentMCPDefinition, _ right: AgentMCPDefinition) -> Bool {
        left.transport == right.transport && left.command == right.command && left.args == right.args
            && left.environment == right.environment && left.url == right.url
            && sameHelper(left, right)
            && sameHeaders(left.headers, right.headers)
            && sameLiterals(left.literalValues, right.literalValues)
            && comparableExtras(left) == comparableExtras(right)
    }
    /// The same helper text is the same helper only where both agents run it
    /// the same way: `${VAR}` expanded by one and left to the shell by the
    /// other, or a variable only one of them sets, makes it a different
    /// setting (`helperPortability`, both directions).
    static func sameHelper(_ left: AgentMCPDefinition, _ right: AgentMCPDefinition) -> Bool {
        guard left.headersHelper == right.headersHelper else { return false }
        guard let helper = left.headersHelper, let l = left.sourceTarget, let r = right.sourceTarget, l != r else { return true }
        return helperPortability(helper, from: l, to: r) == nil && helperPortability(helper, from: r, to: l) == nil
    }
    /// HTTP header names are case-insensitive; only comparison folds them.
    /// Two names that differ only in case stay two entries (nothing is
    /// merged): they are compared as a sorted list, not a folded dictionary.
    /// Environment-variable names stay case-sensitive.
    static func sameHeaders(_ left: [String: String], _ right: [String: String]) -> Bool {
        func folded(_ map: [String: String]) -> [String] {
            map.map { $0.key.lowercased() + "\u{0}" + $0.value }.sorted()
        }
        return folded(left) == folded(right)
    }
    static func sameLiterals(_ left: Set<String>, _ right: Set<String>) -> Bool {
        func folded(_ keys: Set<String>) -> [String] {
            keys.map { $0.hasPrefix("headers.") ? $0.lowercased() : $0 }.sorted()
        }
        return folded(left) == folded(right)
    }
    static func comparableExtras(_ definition: AgentMCPDefinition) -> [String: AgentLibraryValue] {
        let keys = definition.sourceTarget.map(nativeKeys) ?? commonKeys
        return definition.rawFields.filter {
            !keys.contains($0.key) && !($0.key == "enabled" && $0.value == .bool(true))
        }
    }
    static func code(_ error: Error) -> String { (error as? AgentLibraryError)?.code ?? AgentLibraryError.ioFailure.code }
    static func operationToken(target: AgentLibraryTarget, name: String) -> String {
        "mcp-id:" + AgentLibraryFiles.digest(Data((target.rawValue + "\n" + name).utf8))
    }
    static func lookup(_ input: String, target: AgentLibraryTarget,
                       entries: [String: [String: AgentLibraryValue]]) throws -> String {
        if input.hasPrefix("mcp-id:") {
            guard let name = entries.keys.first(where: { operationToken(target: target, name: $0) == input }) else {
                throw AgentLibraryError.notFound
            }
            return name
        }
        guard entries[input] != nil else { throw AgentLibraryError.notFound }
        return input
    }
    static func definitionFingerprint(_ fields: [String: AgentLibraryValue]) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return AgentLibraryFiles.digest((try? encoder.encode(fields)) ?? Data())
    }
    static func status(_ error: Error) -> AgentLibraryFileStatus {
        switch error as? AgentLibraryError {
        case .unsafePath, .symlinkLoop: .unsafe
        default: .invalid
        }
    }
}

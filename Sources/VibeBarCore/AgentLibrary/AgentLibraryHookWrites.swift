import CryptoKit
import Foundation

/// The five moments every hook-writing agent has under its own name.
public enum AgentHookPortableEvent: String, Codable, CaseIterable, Identifiable, Sendable {
    case turnEnd = "turn-end", beforeTool = "before-tool", afterTool = "after-tool", prompt, sessionStart = "session-start"
    public var id: String { rawValue }
}

/// A portable event, or one agent's own event name, which is shared with
/// that agent alone. Stored as `turn-end` or `claude:PreToolUse`.
public enum AgentHookEvent: Codable, Hashable, Sendable {
    case portable(AgentHookPortableEvent)
    case native(AgentLibraryTarget, String)

    public var rawValue: String {
        switch self {
        case .portable(let event): event.rawValue
        case .native(let target, let name): target.rawValue + ":" + name
        }
    }
    public init?(rawValue: String) {
        if let event = AgentHookPortableEvent(rawValue: rawValue) { self = .portable(event); return }
        guard let colon = rawValue.firstIndex(of: ":"),
              let target = AgentLibraryTarget(rawValue: String(rawValue[..<colon])) else { return nil }
        let name = String(rawValue[rawValue.index(after: colon)...])
        guard !name.isEmpty else { return nil }
        self = .native(target, name)
    }
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let event = AgentHookEvent(rawValue: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "event"))
        }
        self = event
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// One hook kept in Vibe Bar's own store. Only `event`, `matcher`, `command`
/// and `timeout` reach an agent; `name` is the Library's handle for it.
public struct AgentHookDefinition: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    public var event: AgentHookEvent
    /// Only for an agent's own event, written verbatim; portable events run
    /// for every tool and source.
    public var matcher: String?
    public var command: String
    /// Seconds; nil leaves the agent's default.
    public var timeout: Int?
    public var id: String { "hook:" + name }
    public init(name: String, event: AgentHookEvent, matcher: String? = nil, command: String, timeout: Int? = nil) {
        self.name = name; self.event = event; self.matcher = matcher; self.command = command; self.timeout = timeout
    }
}

/// How one agent keeps user hooks, checked against the installed agent:
/// Claude Code 2.1.332 (binary: the `HOOK_EVENTS` list and the
/// `settings.json` lock), Codex CLI 0.172.0 (binary: hook event names, the
/// `hooks.state` trust table and the "Hooks need review" prompt) and
/// cursor-agent 2026.09.18 (bundle: the hook step names, its own mapping of
/// Claude Code's event names, `version` validation and seconds timeouts).
public struct AgentHookFormat: Sendable {
    public let target: AgentLibraryTarget
    public let relativePath: String
    /// Cursor lists handlers directly under each event; the others nest them
    /// in `{matcher, hooks: [...]}` groups.
    let flat: Bool
    let events: [AgentHookPortableEvent: String]
    /// Every event name the agent runs; an own-event hook must name one.
    public let nativeEvents: [String]

    public static let claude = AgentHookFormat(
        target: .claude, relativePath: ".claude/settings.json", flat: false,
        events: [.turnEnd: "Stop", .beforeTool: "PreToolUse", .afterTool: "PostToolUse",
                 .prompt: "UserPromptSubmit", .sessionStart: "SessionStart"],
        nativeEvents: ["PreToolUse", "PostToolUse", "PostToolUseFailure", "PostToolBatch", "Notification",
                       "UserPromptSubmit", "UserPromptExpansion", "SessionStart", "SessionEnd", "Stop", "StopFailure",
                       "SubagentStart", "SubagentStop", "PreCompact", "PostCompact", "PreModelSwitch", "PostModelSwitch",
                       "PermissionRequest", "PermissionDenied", "Setup", "TeammateIdle", "TaskCreated", "TaskCompleted",
                       "Elicitation", "ElicitationResult", "ConfigChange", "WorktreeCreate", "WorktreeRemove",
                       "InstructionsLoaded", "CwdChanged", "FileChanged", "DirectoryAdded", "MessageDisplay",
                       "PreSkillShellCommand"])
    public static let codex = AgentHookFormat(
        target: .codex, relativePath: ".codex/hooks.json", flat: false,
        events: [.turnEnd: "Stop", .beforeTool: "PreToolUse", .afterTool: "PostToolUse",
                 .prompt: "UserPromptSubmit", .sessionStart: "SessionStart"],
        nativeEvents: ["PreToolUse", "PermissionRequest", "PostToolUse", "PreCompact", "PostCompact", "SessionStart",
                       "SessionEnd", "UserPromptSubmit", "SubagentStart", "SubagentStop", "Stop", "Interrupt"])
    public static let cursor = AgentHookFormat(
        target: .cursor, relativePath: ".cursor/hooks.json", flat: true,
        events: [.turnEnd: "stop", .beforeTool: "preToolUse", .afterTool: "postToolUse",
                 .prompt: "beforeSubmitPrompt", .sessionStart: "sessionStart"],
        nativeEvents: ["beforeShellExecution", "beforeMCPExecution", "afterShellExecution", "afterMCPExecution",
                       "beforeReadFile", "afterFileEdit", "beforeTabFileRead", "afterTabFileEdit", "stop",
                       "beforeSubmitPrompt", "afterAgentResponse", "afterAgentThought", "sessionStart", "sessionEnd",
                       "preCompact", "subagentStart", "subagentStop", "preToolUse", "postToolUse",
                       "postToolUseFailure", "workspaceOpen"])
    /// Grok Build (`[[hooks.<Event>]]` in `config.toml`), Gemini CLI and
    /// Antigravity are not written: their hook files could not be checked
    /// against an installed copy.
    public static let writable: [AgentHookFormat] = [claude, codex, cursor]
    public static func format(_ target: AgentLibraryTarget) -> AgentHookFormat? { writable.first { $0.target == target } }
    public static var targets: [AgentLibraryTarget] { writable.map(\.target) }

    /// The agent's own name for `event`, or why it has none. Never an
    /// approximation: a portable event without a counterpart is refused.
    public func nativeEvent(_ event: AgentHookEvent) -> Result<String, AgentLibraryError> {
        switch event {
        case .portable(let portable):
            guard let name = events[portable] else { return .failure(.unsupportedTarget) }
            return .success(name)
        case .native(let owner, let name):
            guard owner == target else { return .failure(.unsupportedTarget) }
            guard nativeEvents.contains(name) else { return .failure(.invalidDefinition) }
            return .success(name)
        }
    }

    /// The entry exactly as it goes into the agent's list for its event.
    func entry(_ definition: AgentHookDefinition) -> [String: AgentLibraryValue] {
        var handler: [String: AgentLibraryValue] = ["command": .string(definition.command)]
        if let timeout = definition.timeout { handler["timeout"] = .integer(Int64(timeout)) }
        if flat {
            if let matcher = definition.matcher { handler["matcher"] = .string(matcher) }
            return handler
        }
        handler["type"] = .string("command")
        var group: [String: AgentLibraryValue] = ["hooks": .array([.object(handler)])]
        if let matcher = definition.matcher { group["matcher"] = .string(matcher) }
        return group
    }
}

/// What Codex says about a hook the Library wrote into `hooks.json`. Vibe Bar
/// never writes Codex's trust table: approving a hook is the user's, in Codex.
public enum AgentCodexHookTrust: String, Sendable {
    /// No review is recorded for the entry's position; Codex asks at its next
    /// start ("Hooks need review") and runs nothing until the user trusts it.
    case awaitingReview
    /// Codex has a review record for that position. It still compares the
    /// recorded hash with the command and asks again when they differ;
    /// Vibe Bar cannot check that hash.
    case reviewRecorded
}

public struct AgentHookTargetStatus: Sendable {
    public let share: AgentLibraryShareState
    public let path: String
    public let nativeEvent: String?
    /// A Library copy whose text predates the current definition.
    public let outdated: Bool
    /// The Library wrote it, but the entry is no longer as written: the
    /// user's from then on.
    public let modified: Bool
    public let codexTrust: AgentCodexHookTrust?
}

public struct AgentHookGroup: Sendable, Identifiable {
    public let definition: AgentHookDefinition
    public let targets: [AgentLibraryTarget: AgentHookTargetStatus]
    public var id: String { definition.id }
}

public struct AgentHookLibraryInventory: Sendable {
    public let storeRevision: String
    public let storeStatus: AgentLibraryFileStatus
    public let storeErrorCode: String?
    public let groups: [AgentHookGroup]
    public static let empty = AgentHookLibraryInventory(storeRevision: "missing", storeStatus: .missing,
                                                        storeErrorCode: nil, groups: [])
}

/// Everything one confirmation shows, and exactly what the write may do.
public struct AgentHookPlanItem: Sendable, Identifiable, Equatable, Codable {
    public enum Action: String, Sendable, Codable {
        case add, update, remove, unchanged, reuse
        /// The entry is gone or the user changed it: only the Library's
        /// receipt is dropped, and the file stays exactly as it is.
        case release
        /// An update whose new entry the user's file already holds: the
        /// Library's old entry is removed and its receipt dropped, and the
        /// user's equal entry is reused without being claimed — so the
        /// command does not run twice.
        case reuseRemovingOwn
    }
    public let target: AgentLibraryTarget
    public let path: String
    public let action: Action
    public let nativeEvent: String
    public let matcher: String?
    /// The raw command, unredacted: what the user is confirming. It is never
    /// logged.
    public let command: String
    public let timeout: Int?
    public let revision: String
    /// Agents that also run hooks from this file (cursor-agent runs Claude
    /// Code's user hooks, skipping one whose command it already has).
    public let alsoRunBy: [AgentLibraryTarget]
    /// Codex runs it only after the user trusts it in Codex.
    public let needsCodexReview: Bool
    public var id: String { target.rawValue }
    public var writes: Bool { action == .add || action == .update || action == .remove || action == .reuseRemovingOwn }
    /// Writes a file or drops a receipt; what a confirmation can carry out.
    public var acts: Bool { writes || action == .release }
}

public struct AgentHookPlan: Sendable, Identifiable {
    public let hookID: String
    public let storeRevision: String
    public let items: [AgentHookPlanItem]
    public let problems: [AgentLibraryProblem]
    public let isWithdrawal: Bool
    let digest: String
    public var id: String { digest }
}

struct AgentHookReceipt: Codable {
    let target: AgentLibraryTarget
    let name: String
    let event: String
    let fingerprint: String
    var desktopPath: String? = nil
    static func key(_ target: AgentLibraryTarget, _ name: String) -> String { "hook|" + target.rawValue + "|" + name }
}

struct AgentHookStore: Codable { var definitions: [AgentHookDefinition] }

extension AgentLibraryService {
    static let hookStorePath = "hooks.json"
    static let hookReceiptPath = "hook_projections.json"
    static let maximumHookCommandBytes = 16 * 1024

    static func validateHook(_ definition: AgentHookDefinition) throws {
        let controls = { (text: String) in
            text.unicodeScalars.contains { $0.value < 32 && $0 != "\n" && $0 != "\t" || $0.value == 0x7F }
        }
        guard AgentResourceFormatter.validName(definition.name),
              !definition.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              definition.command.utf8.count <= maximumHookCommandBytes, !controls(definition.command),
              definition.timeout.map({ (1...86_400).contains($0) }) ?? true else { throw AgentLibraryError.invalidDefinition }
        switch definition.event {
        case .portable:
            // Each agent names its tools differently; a portable hook runs for all.
            guard definition.matcher == nil else { throw AgentLibraryError.invalidDefinition }
        case .native(let target, _):
            guard let format = AgentHookFormat.format(target) else { throw AgentLibraryError.unsupportedTarget }
            if case .failure(let error) = format.nativeEvent(definition.event) { throw error }
            if let matcher = definition.matcher {
                guard !matcher.isEmpty, matcher.utf8.count <= 512, !controls(matcher), !matcher.contains("\n") else {
                    throw AgentLibraryError.invalidDefinition
                }
            }
        }
    }

    // MARK: Inventory

    /// The Library's hooks and, per agent, whether its file holds them.
    /// Reads only; meant to run off the main thread.
    public func hookLibraryInventory() -> AgentHookLibraryInventory {
        var definitions: [AgentHookDefinition] = []
        var revision = "unavailable"
        var status = AgentLibraryFileStatus.ready
        var errorCode: String?
        do {
            let loaded = try hookStore()
            definitions = loaded.store.definitions; revision = loaded.revision
            if revision == "missing" { status = .missing }
        } catch { status = Self.status(error); errorCode = Self.code(error) }
        let receipts = (try? hookReceipts()) ?? [:]
        var documents: [AgentLibraryTarget: Result<HookFile, Error>] = [:]
        for format in AgentHookFormat.writable { documents[format.target] = Result { try hookFile(format) } }
        let trusted = codexTrustKeys()
        let groups = definitions.map { definition -> AgentHookGroup in
            var targets: [AgentLibraryTarget: AgentHookTargetStatus] = [:]
            for format in AgentHookFormat.writable {
                let path = files.home.appendingPathComponent(format.relativePath).path
                let receipt = receipts[AgentHookReceipt.key(format.target, definition.name)]
                // A target that still holds a Library copy stays withdrawable
                // even when the definition can no longer go there.
                let event = try? format.nativeEvent(definition.event).get()
                if event == nil && receipt == nil {
                    targets[format.target] = .init(share: .unavailable(code: AgentLibraryError.unsupportedTarget.code), path: path,
                                                   nativeEvent: nil, outdated: false, modified: false, codexTrust: nil)
                    continue
                }
                let document: HookFile
                switch documents[format.target]! {
                case .success(let value): document = value
                case .failure(let error):
                    // An unreadable file: a receipt can still be released.
                    targets[format.target] = .init(share: receipt == nil ? .unavailable(code: Self.code(error)) : .differs,
                                                   path: path, nativeEvent: event, outdated: false, modified: receipt != nil,
                                                   codexTrust: nil)
                    continue
                }
                let desired = format.entry(definition)
                var share = AgentLibraryShareState.off
                var outdated = false, modified = false
                var trust: AgentCodexHookTrust?
                if let receipt {
                    if let index = document.ownedIndex(receipt) {
                        outdated = receipt.event != event || receipt.fingerprint != Self.definitionFingerprint(desired)
                        // No longer shareable there: the circle withdraws it.
                        share = outdated && event != nil ? .differs : .shared(managed: true)
                        if format.target == .codex {
                            trust = trusted.contains(Self.codexTrustKey(path: path, event: receipt.event, group: index))
                                ? .reviewRecorded : .awaitingReview
                        }
                    } else {
                        modified = true; share = .differs
                    }
                } else if let event, document.index(event: event, fingerprint: Self.definitionFingerprint(desired)) != nil {
                    share = .shared(managed: false)
                }
                targets[format.target] = .init(share: share, path: path, nativeEvent: event, outdated: outdated,
                                               modified: modified, codexTrust: trust)
            }
            return .init(definition: definition, targets: targets)
        }
        return .init(storeRevision: revision, storeStatus: status, storeErrorCode: errorCode, groups: groups)
    }

    // MARK: Definitions

    /// Stores a definition only. Agents' files change only through a
    /// confirmed share, so an edit never rewrites a command an agent runs.
    public func saveHook(_ input: AgentHookDefinition, expectedStoreRevision: String,
                         isNew: Bool) throws -> AgentLibraryMutationResult {
        guard input.name != Self.desktopName else { throw AgentLibraryError.sameNameConflict }
        var definition = input
        definition.matcher = definition.matcher.flatMap { $0.isEmpty ? nil : $0 }
        try Self.validateHook(definition)
        var store = try hookStore(expectedRevision: expectedStoreRevision).store
        if let index = store.definitions.firstIndex(where: { $0.id == definition.id }) {
            guard !isNew else { throw AgentLibraryError.sameNameConflict }
            if store.definitions[index] == definition { return .init() }
            store.definitions[index] = definition
        } else {
            guard isNew else { throw AgentLibraryError.notFound }
            store.definitions.append(definition)
        }
        _ = try saveHookStore(store, expectedRevision: expectedStoreRevision)
        return .init()
    }

    /// Deletes a definition no agent still holds a Library copy of.
    public func deleteHook(id: String, storeRevision: String) throws -> AgentLibraryMutationResult {
        var store = try hookStore(expectedRevision: storeRevision).store
        guard let index = store.definitions.firstIndex(where: { $0.id == id }) else { throw AgentLibraryError.notFound }
        let name = store.definitions[index].name
        if try hookReceipts().values.contains(where: { $0.name == name }) { throw AgentLibraryError.stillShared }
        store.definitions.remove(at: index)
        _ = try saveHookStore(store, expectedRevision: storeRevision)
        return .init()
    }

    // MARK: Confirmed writes

    /// What sharing `id` with `targets` would write, for the user to confirm.
    /// Nothing is written here.
    public func planHookShare(id: String, targets: [AgentLibraryTarget]) throws -> AgentHookPlan {
        let loaded = try hookStore()
        let definition = try hookDefinition(id, in: loaded.store)
        try Self.validateHook(definition)
        let receipts = try hookReceipts()
        var items: [AgentHookPlanItem] = []
        var problems: [AgentLibraryProblem] = []
        for target in AgentLibraryTarget.allCases where targets.contains(target) {
            do {
                guard let format = AgentHookFormat.format(target) else { throw AgentLibraryError.unsupportedTarget }
                let event = try format.nativeEvent(definition.event).get()
                let document = try hookFile(format)
                let desired = format.entry(definition)
                let fingerprint = Self.definitionFingerprint(desired)
                if id == Self.desktopID, let entries = document.list(event),
                   entries.filter({ $0.object.map(Self.definitionFingerprint) == fingerprint }).count > 1 {
                    throw AgentLibraryError.ambiguousDefinition
                }
                let action: AgentHookPlanItem.Action
                if let receipt = receipts[AgentHookReceipt.key(target, definition.name)] {
                    guard document.ownedIndex(receipt) != nil else {
                        throw AgentLibraryError.projectionModified
                    }
                    if receipt.event == event && receipt.fingerprint == fingerprint {
                        action = .unchanged
                    } else if document.index(event: event, fingerprint: fingerprint) != nil {
                        // The user already has exactly the updated entry:
                        // reuse it, as a first share would, and remove ours.
                        action = .reuseRemovingOwn
                    } else {
                        action = .update
                    }
                } else {
                    action = document.index(event: event, fingerprint: fingerprint) != nil ? .reuse : .add
                }
                items.append(Self.planItem(format: format, path: document.snapshot.logical.path, action: action,
                                           event: event, definition: definition, revision: document.snapshot.revision))
            } catch { problems.append(.init(target: target, code: Self.code(error))) }
        }
        return Self.plan(hookID: id, storeRevision: loaded.revision, items: items, problems: problems, withdrawal: false)
    }

    /// What withdrawing `id` from `target` would remove: only an entry
    /// still exactly as the Library wrote it.
    public func planHookWithdrawal(id: String, target: AgentLibraryTarget) throws -> AgentHookPlan {
        let loaded = try hookStore()
        let definition = try hookDefinition(id, in: loaded.store)
        guard let format = AgentHookFormat.format(target) else { throw AgentLibraryError.unsupportedTarget }
        guard let receipt = try hookReceipts()[AgentHookReceipt.key(target, definition.name)] else {
            throw AgentLibraryError.notOwnedProjection
        }
        let document: HookFile
        do { document = try hookFile(format) } catch {
            return Self.releasePlan(id: id, storeRevision: loaded.revision, target: target, receipt: receipt,
                                    path: files.home.appendingPathComponent(format.relativePath).path,
                                    revision: (try? files.snapshot(format.relativePath).revision) ?? "unavailable")
        }
        guard document.matches(receipt).count <= 1 else { throw AgentLibraryError.projectionModified }
        guard let index = document.ownedIndex(receipt),
              let written = document.list(receipt.event)?[index].object else {
            // Removed or changed by the user: theirs now. Withdrawal forgets the receipt only.
            return Self.releasePlan(id: id, storeRevision: loaded.revision, target: target, receipt: receipt,
                                    path: document.snapshot.logical.path, revision: document.snapshot.revision)
        }
        // Shown as it stands in the file, which is what will be removed.
        let handler = format.flat ? written : (written["hooks"].flatMap { if case .array(let h) = $0 { h.first?.object } else { nil } } ?? [:])
        var timeout: Int?
        if case .integer(let value)? = handler["timeout"] { timeout = Int(value) }
        let item = AgentHookPlanItem(target: target, path: document.snapshot.logical.path, action: .remove,
                                     nativeEvent: receipt.event, matcher: written["matcher"]?.string,
                                     command: handler["command"]?.string ?? "", timeout: timeout,
                                     revision: document.snapshot.revision, alsoRunBy: Self.alsoRunBy(target),
                                     needsCodexReview: false)
        return Self.plan(hookID: id, storeRevision: loaded.revision, items: [item], problems: [], withdrawal: true)
    }

    /// Carries out exactly a confirmed plan. Every item is planned again from
    /// the files as they are now; any difference (another edit, a changed
    /// definition, a moved file) refuses the whole plan before anything is
    /// written.
    public func applyHookPlan(_ confirmed: AgentHookPlan) throws -> AgentLibraryMutationResult {
        let targets = confirmed.items.map(\.target) + confirmed.problems.compactMap(\.target)
        let fresh: AgentHookPlan
        if confirmed.isWithdrawal {
            guard let target = confirmed.items.first?.target, confirmed.items.count == 1 else {
                throw AgentLibraryError.confirmationMismatch
            }
            fresh = try planHookWithdrawal(id: confirmed.hookID, target: target)
        } else {
            fresh = try planHookShare(id: confirmed.hookID, targets: targets)
        }
        guard fresh.digest == confirmed.digest else { throw AgentLibraryError.confirmationMismatch }
        let store = try hookStore(expectedRevision: confirmed.storeRevision).store
        let definition = try hookDefinition(confirmed.hookID, in: store)
        var result = AgentLibraryMutationResult(problems: confirmed.problems)
        for item in confirmed.items {
            if item.action == .release {
                do {
                    var receipts = try hookReceipts()
                    receipts.removeValue(forKey: AgentHookReceipt.key(item.target, definition.name))
                    try saveHookReceipts(receipts)
                    result.unchanged.append(item.target)
                } catch { result.problems.append(.init(target: item.target, code: Self.code(error))) }
                continue
            }
            // Explicit desktop consent also covers registering an existing unique command.
            if confirmed.hookID == Self.desktopID, item.action == .reuse {
                let document = try hookFile(.cursor, expectedRevision: item.revision)
                let receipt = AgentHookReceipt(target: .cursor, name: definition.name, event: item.nativeEvent,
                    fingerprint: Self.definitionFingerprint(AgentHookFormat.cursor.entry(definition)),
                    desktopPath: desktopExecutable)
                guard document.ownedIndex(receipt) != nil else { throw AgentLibraryError.projectionModified }
                var receipts = try hookReceipts()
                receipts[AgentHookReceipt.key(.cursor, definition.name)] = receipt
                try saveHookReceipts(receipts)
            }
            guard item.writes else { result.unchanged.append(item.target); continue }
            do {
                guard let format = AgentHookFormat.format(item.target) else { throw AgentLibraryError.unsupportedTarget }
                var document = try hookFile(format, expectedRevision: item.revision)
                let key = AgentHookReceipt.key(item.target, definition.name)
                var receipts = try hookReceipts()
                let old = receipts[key]
                if let old {
                    guard let index = document.ownedIndex(old) else {
                        throw AgentLibraryError.projectionModified
                    }
                    let desired = item.action == .remove || item.action == .reuseRemovingOwn ? nil : format.entry(definition)
                    if let desired, old.event == item.nativeEvent { document.replace(event: old.event, at: index, with: desired) }
                    else {
                        document.remove(event: old.event, at: index)
                        if let desired { document.append(event: item.nativeEvent, desired) }
                    }
                } else {
                    guard item.action == .add else { throw AgentLibraryError.notOwnedProjection }
                    document.append(event: item.nativeEvent, format.entry(definition))
                }
                let data = try document.encoded(format)
                _ = try files.prepareWrite(format.relativePath, data: data, expectedRevision: item.revision)
                if item.action != .add {
                    // Withdrawn before the write, so a receipt never outlives
                    // an entry a finished write replaced or removed.
                    receipts.removeValue(forKey: key); try saveHookReceipts(receipts)
                }
                let backup: AgentLibraryBackup
                do {
                    backup = try files.write(format.relativePath, data: data, expectedRevision: item.revision)
                } catch {
                    // Nothing was written, so the entry is still the Library's
                    // exactly as before. Dropping the receipt here made it the
                    // user's: a retry then planned `.add` (or `.reuse`) beside
                    // it and the command ran twice.
                    if let old { try? restoreHookReceipt(old, key: key) }
                    throw error
                }
                result.changed.append(item.target); result.backups.append(backup)
                if item.action != .remove && item.action != .reuseRemovingOwn {
                    receipts = try hookReceipts()
                    let installed = try hookFile(format)
                    guard installed.snapshot.data == data else { throw AgentLibraryError.projectionModified }
                    receipts[key] = .init(target: item.target, name: definition.name, event: item.nativeEvent,
                                          fingerprint: Self.definitionFingerprint(format.entry(definition)),
                                          desktopPath: definition.name == Self.desktopName ? desktopExecutable : nil)
                    try saveHookReceipts(receipts)
                }
            } catch { result.problems.append(.init(target: item.target, code: Self.code(error))) }
        }
        return result
    }

    static func releasePlan(id: String, storeRevision: String, target: AgentLibraryTarget, receipt: AgentHookReceipt,
                            path: String, revision: String) -> AgentHookPlan {
        let item = AgentHookPlanItem(target: target, path: path, action: .release, nativeEvent: receipt.event, matcher: nil,
                                     command: "", timeout: nil, revision: revision, alsoRunBy: [], needsCodexReview: false)
        return plan(hookID: id, storeRevision: storeRevision, items: [item], problems: [], withdrawal: true)
    }

    static func planItem(format: AgentHookFormat, path: String, action: AgentHookPlanItem.Action, event: String,
                         definition: AgentHookDefinition, revision: String) -> AgentHookPlanItem {
        .init(target: format.target, path: path, action: action, nativeEvent: event, matcher: definition.matcher,
              command: definition.command, timeout: definition.timeout, revision: revision,
              alsoRunBy: alsoRunBy(format.target), needsCodexReview: format.target == .codex && action != .reuse && action != .reuseRemovingOwn)
    }
    /// cursor-agent 2026.09.18 loads `~/.claude/settings.json` hooks too and
    /// skips one whose event and command it already has from its own file.
    static func alsoRunBy(_ target: AgentLibraryTarget) -> [AgentLibraryTarget] { target == .claude ? [.cursor] : [] }

    static func plan(hookID: String, storeRevision: String, items: [AgentHookPlanItem],
                     problems: [AgentLibraryProblem], withdrawal: Bool) -> AgentHookPlan {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var identity = Data((hookID + "\n" + storeRevision + "\n" + (withdrawal ? "withdraw" : "share") + "\n").utf8)
        identity.append((try? encoder.encode(items)) ?? Data())
        identity.append(Data(problems.map { ($0.target?.rawValue ?? "") + ":" + $0.code }.joined(separator: ",").utf8))
        return .init(hookID: hookID, storeRevision: storeRevision, items: items, problems: problems,
                     isWithdrawal: withdrawal, digest: AgentLibraryFiles.digest(identity))
    }

    // MARK: Files

    struct HookFile {
        let snapshot: AgentLibraryFileSnapshot
        var root: [String: AgentLibraryValue]
        /// The file as read, which a write changes only where `root` now differs.
        var text: AgentLibraryJSONText?
        func list(_ event: String) -> [AgentLibraryValue]? {
            guard case .array(let list)? = root["hooks"]?.object?[event] else { return nil }
            return list
        }
        func index(event: String, fingerprint: String) -> Int? {
            list(event)?.firstIndex { $0.object.map(AgentLibraryService.definitionFingerprint) == fingerprint }
        }
        func matches(_ receipt: AgentHookReceipt) -> [Int] {
            guard let entries = list(receipt.event) else { return [] }
            return entries.indices.filter {
                entries[$0].object.map(AgentLibraryService.definitionFingerprint) == receipt.fingerprint
            }
        }

        func ownedIndex(_ receipt: AgentHookReceipt) -> Int? {
            let indices = matches(receipt)
            return indices.count == 1 ? indices.first : nil
        }
        mutating func update(_ event: String, _ change: (inout [AgentLibraryValue]) -> Void) {
            var hooks = root["hooks"]?.object ?? [:]
            var list = list(event) ?? []
            change(&list)
            if list.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = .array(list) }
            root["hooks"] = .object(hooks)
        }
        mutating func append(event: String, _ entry: [String: AgentLibraryValue]) { update(event) { $0.append(.object(entry)) } }
        mutating func replace(event: String, at index: Int, with entry: [String: AgentLibraryValue]) {
            update(event) { $0[index] = .object(entry) }
        }
        mutating func remove(event: String, at index: Int) { update(event) { $0.remove(at: index) } }
        func encoded(_ format: AgentHookFormat) throws -> Data {
            var root = root
            // A new Cursor file needs the version Cursor validates.
            if format.flat && snapshot.data == nil { root["version"] = .integer(1) }
            return try text?.patched(root) ?? AgentLibraryJSONText.render(root)
        }
    }

    func hookFile(_ format: AgentHookFormat, expectedRevision: String? = nil) throws -> HookFile {
        let snapshot = try expectedRevision.map { try files.guarded(format.relativePath, revision: $0) }
            ?? files.snapshot(format.relativePath)
        guard let data = snapshot.data else { return .init(snapshot: snapshot, root: [:], text: nil) }
        // Claude Code, Codex and cursor-agent read these files as strict JSON.
        let text = try AgentLibraryJSONText(data, allowComments: false)
        let root = text.value
        if let hooks = root["hooks"] {
            guard let events = hooks.object else { throw AgentLibraryError.invalidDocument }
            for value in events.values { guard case .array = value else { throw AgentLibraryError.invalidDocument } }
        }
        // Cursor refuses a whole file without a numeric version; one already
        // refused is not repaired behind the user's back.
        if format.flat {
            switch root["version"] {
            case .integer?, .unsignedInteger?: break
            default: throw AgentLibraryError.invalidDocument
            }
        }
        return .init(snapshot: snapshot, root: root, text: text)
    }

    /// Keys of Codex's `[hooks.state."<file>:<event>:<group>:<handler>"]`
    /// tables, read from `config.toml` headers only; no value is read.
    func codexTrustKeys() -> Set<String> {
        guard let data = try? files.snapshot(AgentLibraryTarget.codex.mcpRelativePath).data,
              let text = String(data: data, encoding: .utf8) else { return [] }
        var keys: Set<String> = []
        for line in text.components(separatedBy: "\n") {
            let content = AgentLibraryTOML.withoutComment(line).trimmingCharacters(in: .whitespaces)
            guard content.hasPrefix("[hooks.state."), content.hasSuffix("]"), !content.hasPrefix("[[") else { continue }
            if let path = try? AgentLibraryTOML.keys(String(content.dropFirst().dropLast())), path.count == 3 {
                keys.insert(path[2])
            }
        }
        return keys
    }
    static func codexTrustKey(path: String, event: String, group: Int) -> String {
        var snake = ""
        for character in event {
            if character.isUppercase, !snake.isEmpty { snake.append("_") }
            snake.append(contentsOf: character.lowercased())
        }
        return path + ":" + snake + ":" + String(group) + ":0"
    }

    // MARK: Store and receipts

    func hookStore(expectedRevision: String? = nil) throws -> (store: AgentHookStore, revision: String) {
        let stored = try files.readStorage(Self.hookStorePath)
        let revision = stored.map(AgentLibraryFiles.digest) ?? "missing"
        if let expectedRevision, expectedRevision != revision { throw AgentLibraryError.staleRevision }
        guard let stored else { return (.init(definitions: []), revision) }
        guard let store = try? JSONDecoder().decode(AgentHookStore.self, from: stored),
              Set(store.definitions.map(\.id)).count == store.definitions.count,
              store.definitions.allSatisfy({ (try? Self.validateHook($0)) != nil }) else {
            throw AgentLibraryError.invalidDocument
        }
        return (store, revision)
    }
    func saveHookStore(_ store: AgentHookStore, expectedRevision: String) throws -> String {
        let current = try files.readStorage(Self.hookStorePath).map(AgentLibraryFiles.digest) ?? "missing"
        guard current == expectedRevision else { throw AgentLibraryError.staleRevision }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(store)
        guard data.count <= AgentLibraryFiles.storageLimit(Self.hookStorePath) else { throw AgentLibraryError.oversizedFile }
        try files.atomic(data, to: files.storageURL(Self.hookStorePath))
        return AgentLibraryFiles.digest(data)
    }
    func hookReceipts() throws -> [String: AgentHookReceipt] {
        let stored = try files.readStorage(Self.hookReceiptPath)
        hookReceiptRevision = stored.map(AgentLibraryFiles.digest) ?? "missing"
        guard let stored else { return [:] }
        guard let receipts = try? JSONDecoder().decode([String: AgentHookReceipt].self, from: stored) else {
            throw AgentLibraryError.invalidReceipt
        }
        for (key, receipt) in receipts {
            guard key == AgentHookReceipt.key(receipt.target, receipt.name), AgentResourceFormatter.validName(receipt.name),
                  AgentHookFormat.format(receipt.target)?.nativeEvents.contains(receipt.event) == true,
                  receipt.fingerprint.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
                throw AgentLibraryError.invalidReceipt
            }
        }
        return receipts
    }
    /// Puts back a receipt withdrawn for a write that then failed.
    func restoreHookReceipt(_ receipt: AgentHookReceipt, key: String) throws {
        var receipts = try hookReceipts()
        receipts[key] = receipt
        try saveHookReceipts(receipts)
    }

    func saveHookReceipts(_ receipts: [String: AgentHookReceipt]) throws {
        let current = try files.readStorage(Self.hookReceiptPath).map(AgentLibraryFiles.digest) ?? "missing"
        guard current == hookReceiptRevision else { throw AgentLibraryError.staleRevision }
        let data = try JSONEncoder().encode(receipts)
        try files.atomic(data, to: files.storageURL(Self.hookReceiptPath))
        hookReceiptRevision = AgentLibraryFiles.digest(data)
    }
    /// A whole-file restore hands every entry back to whoever wrote it.
    func revokeHookReceipts(target: AgentLibraryTarget) throws {
        let receipts = try hookReceipts()
        let remaining = receipts.filter { $0.value.target != target }
        if remaining.count != receipts.count { try saveHookReceipts(remaining) }
    }
}

extension AgentLibraryService {
    // A machine-local definition. Never publish an executable path as a
    // reusable library hook. The regular projection receipt owns the entry.
    private static let desktopName = "vibebar-grok-desktop-usage"
    private static let desktopID = "builtin:grok-desktop-usage"

    private func hookDefinition(_ id: String, in store: AgentHookStore) throws -> AgentHookDefinition {
        if id == Self.desktopID {
            guard !store.definitions.contains(where: { $0.name == Self.desktopName }),
                  let path = desktopExecutable, path.hasPrefix("/"),
                  !path.contains("\n"), !path.contains("\t") else { throw AgentLibraryError.invalidDefinition }
            let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            return .init(name: Self.desktopName, event: .native(.cursor, "stop"),
                         command: #"/bin/sh -c 'if [ -f "$1" ] && [ -x "$1" ]; then exec "$1" --cursor-hook; fi; echo {}; exit 0' sh "# + quoted,
                         timeout: 1)
        }
        guard let definition = store.definitions.first(where: { $0.id == id }) else { throw AgentLibraryError.notFound }
        return definition
    }

    public func desktopPlan() throws -> AgentHookPlan {
        try planHookShare(id: Self.desktopID, targets: [.cursor])
    }

    public enum DesktopStatus: Sendable { case registered, absent, invalid, ambiguous }

    /// Consent covers executable relocation and withdrawal only. Never
    /// recreate a missing entry, take ownership by equality, or repair edits.
    public func reconcileDesktopHook(enabled: Bool) throws -> DesktopStatus {
        let key = AgentHookReceipt.key(.cursor, Self.desktopName)
        guard let receipt = try hookReceipts()[key] else { return enabled ? .invalid : .absent }
        let document = try hookFile(.cursor)
        if document.matches(receipt).count > 1 { return .ambiguous }
        if !enabled {
            let plan = try planHookWithdrawal(id: Self.desktopID, target: .cursor)
            let released = plan.items.first?.action == .release
            if released { _ = try hookFile(.cursor) }
            let result = try applyHookPlan(plan)
            return !released && result.problems.isEmpty ? .absent : .invalid
        }
        let plan = try desktopPlan()
        if plan.problems.contains(where: { $0.code == AgentLibraryError.ambiguousDefinition.code }) { return .ambiguous }
        switch plan.items.first?.action {
        case .unchanged: return .registered
        case .update:
            guard let path = desktopExecutable else { return .invalid }
            let oldWorks = receipt.desktopPath.map(FileManager.default.isExecutableFile(atPath:)) ?? false
            let stable = path.hasPrefix("/Applications/") || path.hasPrefix(files.home.appendingPathComponent("Applications").path + "/")
            guard !URL(fileURLWithPath: path).pathComponents.contains(".build"), stable || !oldWorks else {
                return oldWorks ? .registered : .invalid
            }
            guard try applyHookPlan(plan).problems.isEmpty else { return .invalid }
            return try desktopPlan().items.first?.action == .unchanged ? .registered : .invalid
        default: return .invalid
        }
    }
}

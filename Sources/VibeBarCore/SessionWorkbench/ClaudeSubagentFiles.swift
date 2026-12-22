import Foundation

/// Claude Code's subagent transcripts, which the session index never lists.
///
/// Claude writes a Task subagent's conversation beside the parent log, at
/// `<project>/<parent session id>/subagents/agent-<agent id>.jsonl`, with a
/// small `agent-<agent id>.meta.json` naming its type and the task it was
/// given. agent-session-kit indexes only the top-level logs, so the
/// Sessions page reaches these from the parent: from the subagent steps of
/// its structure (`Step.childSessionID` is the agent id) or by listing the
/// folder when a parent row is expanded.
///
/// The Workflow tool's agents sit one fixed level further down, at
/// `<…>/subagents/workflows/wf_<run id>/agent-<agent id>.jsonl`, beside a
/// `journal.jsonl` (the run's log, not an agent) — they are listed with the
/// direct ones. Nothing below that level is walked, and
/// `subagents/model-calls/` (requests outside any conversation) is not an
/// agent.
///
/// Read-only, and only ever inside the parent log's own sibling folder.
public enum ClaudeSubagentFiles {
    /// `providerVariant` the synthetic summaries carry, so the host can tell
    /// a subagent transcript from an indexed session: it has no resume
    /// command and cannot be deleted on its own.
    public static let variant = "claude-subagent"

    public struct Entry: Sendable, Hashable {
        public var agentID: String
        public var path: String
        public var sizeBytes: Int64
        public var modifiedAt: Date?
        public var agentType: String?
        public var description: String?
        /// `wf_<run id>` for an agent the Workflow tool started.
        public var workflowRunID: String? = nil
    }

    /// Workflow run folders looked at per session (in name order), so a
    /// session with an unusual number of runs costs a bounded listing.
    static let maxWorkflowRuns = 512

    /// Whether `url` is an agent transcript in either layout:
    /// `subagents/agent-<id>.jsonl` or
    /// `subagents/workflows/wf_<run>/agent-<id>.jsonl`.
    public static func isAgentTranscript(_ url: URL) -> Bool {
        let stem = url.deletingPathExtension().lastPathComponent
        guard url.pathExtension == "jsonl", stem.hasPrefix("agent-"), stem.count > "agent-".count else { return false }
        return isAgentFolder(url.deletingLastPathComponent())
    }

    static func isAgentFolder(_ folder: URL) -> Bool {
        if folder.lastPathComponent == "subagents" { return true }
        let workflows = folder.deletingLastPathComponent()
        return folder.lastPathComponent.hasPrefix("wf_")
            && workflows.lastPathComponent == "workflows"
            && workflows.deletingLastPathComponent().lastPathComponent == "subagents"
    }

    /// `subagents/workflows/wf_*` folders, real directories only, at most
    /// `maxWorkflowRuns`.
    static func workflowRunFolders(in directory: URL) -> [URL] {
        workflowRunListing(in: directory).folders
    }

    /// `workflowRunFolders(in:)`, and whether every folder on the way could
    /// be looked at: `complete` is false when `workflows/` (or a `wf_*`
    /// entry in it) exists but cannot be listed or examined — not the same
    /// as a session that never ran a workflow.
    static func workflowRunListing(in directory: URL) -> (folders: [URL], complete: Bool) {
        guard isRealSubagentFolder(directory) else { return ([], subagentFolderState(directory) != .inaccessible) }
        let workflows = directory.appendingPathComponent("workflows", isDirectory: true)
        // `contentsOfDirectory` would list what a linked `workflows` points
        // at, wherever that is.
        switch entryKind(workflows.path) {
        case .directory: break
        case .inaccessible: return ([], false)
        case .missing, .regularFile, .other: return ([], true)
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: workflows.path) else { return ([], false) }
        var folders: [URL] = []
        var complete = true
        for name in names.sorted() where name.hasPrefix("wf_") && isSafeSegment(name) {
            let folder = workflows.appendingPathComponent(name, isDirectory: true)
            switch entryKind(folder.path) {
            case .directory: break
            case .inaccessible: complete = false; continue
            case .missing, .regularFile, .other: continue
            }
            folders.append(folder)
            if folders.count >= maxWorkflowRuns { break }
        }
        return (folders, complete)
    }

    /// Every agent transcript of the session whose subagent folder is
    /// `directory`: the direct ones, then each workflow run's, each folder
    /// in name order. Regular files only, in real directories only, checked
    /// level by level from the session folder (`<id>/`, `subagents/`,
    /// `workflows/`, `wf_*/`) — a symbolic link anywhere on the way is not
    /// followed and nothing behind it is listed — and the agent id must be
    /// a plain segment. The session total (`ClaudeSubagentUsage`), the
    /// thread tree (`list`) and `path(agentID:parentLog:)` all go by these
    /// rules, so they see the same files.
    static func transcripts(in directory: URL) -> [(agentID: String, url: URL, workflowRunID: String?)] {
        transcriptListing(in: directory).transcripts
    }

    /// `transcripts(in:)`, and whether the listing is the whole truth:
    /// `complete` is false when a folder on the way exists but could not be
    /// listed or examined (permissions, an I/O error) — what it holds is
    /// then unknown, which the session total must not read as "no agents".
    /// A folder that does not exist is complete and empty.
    static func transcriptListing(in directory: URL) -> (
        transcripts: [(agentID: String, url: URL, workflowRunID: String?)], complete: Bool
    ) {
        var out: [(agentID: String, url: URL, workflowRunID: String?)] = []
        guard isRealSubagentFolder(directory) else { return (out, subagentFolderState(directory) != .inaccessible) }
        var complete = true
        func scan(_ folder: URL, run: String?) {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
                complete = false
                return
            }
            for name in names.sorted() where name.hasPrefix("agent-") && name.hasSuffix(".jsonl") {
                let agentID = String(name.dropFirst("agent-".count).dropLast(".jsonl".count))
                guard isSafeSegment(agentID) else { continue }
                let file = folder.appendingPathComponent(name)
                switch entryKind(file.path) {
                case .regularFile: out.append((agentID, file, run))
                case .inaccessible: complete = false
                case .missing, .directory, .other: continue
                }
            }
        }
        scan(directory, run: nil)
        let runs = workflowRunListing(in: directory)
        if !runs.complete { complete = false }
        for folder in runs.folders {
            scan(folder, run: folder.lastPathComponent)
        }
        return (out, complete)
    }

    /// What `lstat(2)` says is at a path, never following a link.
    /// `inaccessible` is a failure other than "no such entry" — a folder on
    /// the way that cannot be searched, an I/O error — where something may
    /// well be there.
    enum EntryKind: Equatable {
        case missing, directory, regularFile, other, inaccessible
    }

    static func entryKind(_ path: String) -> EntryKind {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return errno == ENOENT || errno == ENOTDIR ? .missing : .inaccessible
        }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFREG: return .regularFile
        default: return .other
        }
    }

    /// For a `directory` that is not a real subagent folder: `inaccessible`
    /// when the session folder or `subagents/` could not be examined, else
    /// whatever is there (missing, a link, a file — all "no agents").
    static func subagentFolderState(_ directory: URL) -> EntryKind {
        let session = entryKind(directory.deletingLastPathComponent().path)
        guard session == .directory else { return session }
        return entryKind(directory.path)
    }

    /// `lstat(2)`: a regular file, never what a link points at.
    static func isRegularFileNoFollow(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    /// `lstat(2)`: a directory, never what a link points at.
    static func isDirectoryNoFollow(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// `directory` (`<…>/<id>/subagents`) and the session folder holding it
    /// are both real directories.
    static func isRealSubagentFolder(_ directory: URL) -> Bool {
        isDirectoryNoFollow(directory.deletingLastPathComponent().path) && isDirectoryNoFollow(directory.path)
    }

    /// `subagents/model-calls/calls.jsonl.record` of the session whose
    /// subagent folder is `directory`, when every folder on the way is a
    /// real directory and the record a regular file (the same rules as
    /// `transcripts(in:)`).
    static func modelCallsRecord(in directory: URL) -> URL? {
        modelCallsListing(in: directory).record
    }

    /// `modelCallsRecord(in:)`, and whether its absence is known:
    /// `complete` is false when `model-calls/` or the record could not be
    /// examined.
    static func modelCallsListing(in directory: URL) -> (record: URL?, complete: Bool) {
        guard isRealSubagentFolder(directory) else { return (nil, subagentFolderState(directory) != .inaccessible) }
        let folder = directory.appendingPathComponent("model-calls", isDirectory: true)
        let record = folder.appendingPathComponent("calls.jsonl.record")
        switch entryKind(folder.path) {
        case .directory: break
        case .inaccessible: return (nil, false)
        case .missing, .regularFile, .other: return (nil, true)
        }
        switch entryKind(record.path) {
        case .regularFile: return (record, true)
        case .inaccessible: return (nil, false)
        case .missing, .directory, .other: return (nil, true)
        }
    }

    /// `<dir>/<id>.jsonl` → `<dir>/<id>/subagents`. Nil when the parent is
    /// itself a subagent transcript or not a `.jsonl` log.
    public static func directory(forParentLog path: String) -> URL? {
        let url = URL(fileURLWithPath: path)
        guard url.pathExtension == "jsonl",
              !isAgentFolder(url.deletingLastPathComponent())
        else { return nil }
        let stem = url.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty else { return nil }
        return url.deletingLastPathComponent()
            .appendingPathComponent(stem, isDirectory: true)
            .appendingPathComponent("subagents", isDirectory: true)
    }

    /// The transcript of one agent, when the agent id is a plain file-name
    /// segment and the file exists.
    public static func path(agentID: String, parentLog path: String) -> String? {
        guard isSafeSegment(agentID), let directory = directory(forParentLog: path) else { return nil }
        // The rules `transcripts(in:)` lists by: real folders, a regular file.
        guard isRealSubagentFolder(directory) else { return nil }
        let name = "agent-\(agentID).jsonl"
        let candidate = directory.appendingPathComponent(name).path
        if isRegularFileNoFollow(candidate) { return candidate }
        for folder in workflowRunFolders(in: directory) {
            let nested = folder.appendingPathComponent(name).path
            if isRegularFileNoFollow(nested) { return nested }
        }
        return nil
    }

    /// Every agent transcript beside `path`, newest first. Blocking: call it
    /// off the main actor.
    public static func list(parentLog path: String, limit: Int = 200) -> [Entry] {
        guard let directory = directory(forParentLog: path) else { return [] }
        var entries: [Entry] = []
        for transcript in transcripts(in: directory) {
            let file = transcript.url
            let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
            guard (attributes?[.type] as? FileAttributeType) == .typeRegular else { continue }
            let meta = readMeta(file.deletingPathExtension().appendingPathExtension("meta.json"))
            entries.append(Entry(
                agentID: transcript.agentID,
                path: file.path,
                sizeBytes: (attributes?[.size] as? NSNumber)?.int64Value ?? 0,
                modifiedAt: attributes?[.modificationDate] as? Date,
                agentType: meta.agentType,
                description: meta.description,
                workflowRunID: transcript.workflowRunID
            ))
        }
        entries.sort { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
        return Array(entries.prefix(max(0, limit)))
    }

    /// A summary the Workbench can open like any other session.
    public static func summary(for entry: Entry, parent: SessionSummary) -> SessionSummary {
        SessionSummary(
            provider: .claude,
            sessionID: entry.agentID,
            providerVariant: variant,
            harness: parent.effectiveHarness,
            model: nil,
            title: entry.description.flatMap { $0.isEmpty ? nil : $0 },
            summary: entry.agentType,
            projectDir: parent.projectDir,
            createdAt: nil,
            lastActiveAt: entry.modifiedAt,
            sourcePath: entry.path,
            sizeBytes: entry.sizeBytes
        )
    }

    /// The summary for one agent id, read from disk. Blocking.
    public static func summary(agentID: String, parent: SessionSummary) -> SessionSummary? {
        guard let path = path(agentID: agentID, parentLog: parent.sourcePath) else { return nil }
        let url = URL(fileURLWithPath: path)
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let meta = readMeta(url.deletingPathExtension().appendingPathExtension("meta.json"))
        return summary(
            for: Entry(
                agentID: agentID,
                path: path,
                sizeBytes: (attributes?[.size] as? NSNumber)?.int64Value ?? 0,
                modifiedAt: attributes?[.modificationDate] as? Date,
                agentType: meta.agentType,
                description: meta.description
            ),
            parent: parent
        )
    }

    public static func isSubagentSummary(_ summary: SessionSummary) -> Bool {
        summary.provider == .claude && summary.providerVariant == variant
    }

    static func isSafeSegment(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 128
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// `{"agentType": …, "description": …}` — the only fields read, and only
    /// from a small file.
    static func readMeta(_ url: URL) -> (agentType: String?, description: String?) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              ((attributes[.size] as? NSNumber)?.intValue ?? .max) <= 64 * 1024,
              let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return (nil, nil) }
        let type = (object["agentType"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let description = (object["description"] as? String).map {
            SessionStructureText.preview($0, limit: SessionStructure.Prompt.previewLimit)
        }
        return (type, description)
    }
}

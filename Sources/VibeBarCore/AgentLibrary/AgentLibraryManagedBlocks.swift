import Foundation

/// An instruction file the Library can keep a managed block in: the shared
/// `~/.agents/AGENTS.md` or one agent's own global file.
public enum AgentInstructionFile: Hashable, Sendable, Identifiable {
    case canonical
    case agent(AgentLibraryTarget)
    public var id: String {
        switch self {
        case .canonical: "canonical"
        case .agent(let target): target.rawValue
        }
    }
    public static var all: [AgentInstructionFile] {
        [.canonical] + AgentLibraryTarget.allCases.filter { $0.instructionRelativePath != nil }.map { .agent($0) }
    }
}

/// What saving a block across several instruction files does. Rows that
/// resolve to the same file (the shared source and every agent file linked
/// to it) are one destination: it keeps the block while any of its rows is
/// selected and loses it only when none is.
public struct AgentManagedBlockChange: Equatable, Sendable {
    /// The row the write goes through.
    public let file: AgentInstructionFile
    public let upsert: Bool
    /// The revision of `file` when the editor was opened. The write must use
    /// it, never a fresh read: a file that changed while the editor was open
    /// is refused (`staleRevision`) rather than overwritten with the draft.
    public let expectedRevision: String

    public init(file: AgentInstructionFile, upsert: Bool, expectedRevision: String) {
        self.file = file; self.upsert = upsert; self.expectedRevision = expectedRevision
    }

    /// Plans a block save from the files as the editor read them. Files that
    /// resolve to one destination are written once, through the first row
    /// that wants the block, with that row's captured revision.
    public static func plan(files: [AgentManagedBlockFile], selected: Set<AgentInstructionFile>,
                            present: Set<AgentInstructionFile>) -> [AgentManagedBlockChange] {
        var order: [String] = []
        var groups: [String: [AgentManagedBlockFile]] = [:]
        for file in files {
            let destination = file.resolvedPath ?? file.path
            if groups[destination] == nil { order.append(destination) }
            groups[destination, default: []].append(file)
        }
        return order.compactMap { destination in
            let rows = groups[destination]!
            if let chosen = rows.first(where: { selected.contains($0.file) }) {
                return .init(file: chosen.file, upsert: true, expectedRevision: chosen.revision)
            }
            if let held = rows.first(where: { present.contains($0.file) }) {
                return .init(file: held.file, upsert: false, expectedRevision: held.revision)
            }
            return nil
        }
    }
}

/// One managed block found in a file.
public struct AgentManagedBlock: Sendable, Identifiable, Equatable {
    public let blockID: String
    /// A Library receipt covers this block and its text is still as written.
    public let owned: Bool
    /// The Library wrote it and the text changed since: the user's now.
    public let modified: Bool
    public var id: String { blockID }
}

public struct AgentManagedBlockFile: Sendable, Identifiable {
    public let file: AgentInstructionFile
    public let path: String
    /// The file a write lands in: the shared source when `path` is a link.
    public let resolvedPath: String?
    public let revision: String
    public let status: AgentLibraryFileStatus
    public let errorCode: String?
    public let blocks: [AgentManagedBlock]
    /// Marker lines that are broken, repeated or nested: no block is written.
    public let hasCorruptMarkers: Bool
    /// Every agent that reads the file a write lands in, including agents
    /// whose own file links to it and compatibility readers.
    public let affectedTargets: [AgentLibraryTarget]
    public var id: String { file.id }
}

/// The marker grammar and the text edits, independent of the filesystem.
///
/// A block is the lines between `<!-- vibebar:begin <id> -->` and
/// `<!-- vibebar:end <id> -->`, each alone on its line. A content line that
/// looks like a marker (`<!--`, optional spaces and backslashes, then
/// `vibebar:`) is escaped by one more backslash before `vibebar:` and
/// unescaped on read, so the content can never open, close or fake a block.
struct AgentManagedBlockText {
    static let idPattern = #"^[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?$"#
    static let maximumContentBytes = 64 * 1024
    static func begin(_ id: String) -> String { "<!-- vibebar:begin " + id + " -->" }
    static func end(_ id: String) -> String { "<!-- vibebar:end " + id + " -->" }

    let lines: [String]
    let newline: String
    let endsWithNewline: Bool

    init(_ text: String) {
        newline = text.contains("\r\n") ? "\r\n" : "\n"
        var parts = text.isEmpty ? [] : text.components(separatedBy: newline)
        endsWithNewline = parts.last == "" && !parts.isEmpty
        if endsWithNewline { parts.removeLast() }
        lines = parts
    }
    init(lines: [String], newline: String, endsWithNewline: Bool) {
        self.lines = lines; self.newline = newline; self.endsWithNewline = endsWithNewline
    }
    var text: String { lines.isEmpty ? "" : lines.joined(separator: newline) + (endsWithNewline ? newline : "") }

    static func validID(_ id: String) -> Bool { id.range(of: idPattern, options: .regularExpression) != nil }

    /// Escaped, marker-free body lines for `content`.
    static func body(_ content: String) -> [String] {
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .newlines)
        guard !normalized.isEmpty else { return [] }
        return normalized.components(separatedBy: "\n").map { line in
            line.replacingOccurrences(of: #"^(\s*<!--\s*)(\\*)([Vv][Ii][Bb][Ee][Bb][Aa][Rr]:)"#,
                                      with: "$1\\\\$2$3", options: .regularExpression)
        }
    }
    static func content(_ body: [String]) -> String {
        body.map { line in
            line.replacingOccurrences(of: #"^(\s*<!--\s*)\\(\\*[Vv][Ii][Bb][Ee][Bb][Aa][Rr]:)"#,
                                      with: "$1$2", options: .regularExpression)
        }.joined(separator: "\n")
    }

    enum Marker: Equatable { case begin(String), end(String), corrupt }
    /// An exact marker, a line that tries to be one and fails, or nil.
    static func marker(_ line: String) -> Marker? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.range(of: #"^<!--\s*vibebar:"#, options: [.regularExpression, .caseInsensitive]) != nil else {
            return nil
        }
        for (prefix, make) in [("<!-- vibebar:begin ", Marker.begin), ("<!-- vibebar:end ", Marker.end)] as [(String, (String) -> Marker)] {
            if trimmed.hasPrefix(prefix), trimmed.hasSuffix(" -->") {
                let id = String(trimmed.dropFirst(prefix.count).dropLast(4))
                if validID(id) { return make(id) }
            }
        }
        return .corrupt
    }

    /// Every well-formed block, or nil when any marker is broken, repeated,
    /// unmatched or nested — then nothing is guessed and nothing written.
    func blocks() -> [String: ClosedRange<Int>]? {
        var result: [String: ClosedRange<Int>] = [:]
        var open: (String, Int)?
        for (index, line) in lines.enumerated() {
            switch Self.marker(line) {
            case nil: continue
            case .corrupt?: return nil
            case .begin(let id)?:
                guard open == nil, result[id] == nil else { return nil }
                open = (id, index)
            case .end(let id)?:
                guard let current = open, current.0 == id else { return nil }
                result[id] = current.1...index; open = nil
            }
        }
        return open == nil ? result : nil
    }

    /// Whether `inserting` puts a blank line before the block: only after a
    /// last line that is not already blank.
    var insertionAddsBlankLine: Bool { lines.last.map { !$0.isEmpty } ?? false }
    func inserting(_ id: String, body: [String]) -> AgentManagedBlockText {
        var lines = lines
        if insertionAddsBlankLine { lines.append("") }
        lines += [Self.begin(id)] + body + [Self.end(id)]
        return .init(lines: lines, newline: newline, endsWithNewline: true)
    }
    func replacing(_ range: ClosedRange<Int>, body: [String]) -> AgentManagedBlockText {
        var lines = lines
        lines.replaceSubrange((range.lowerBound + 1)..<range.upperBound, with: body)
        return .init(lines: lines, newline: newline, endsWithNewline: endsWithNewline)
    }
    /// Drops the block with its markers and, only when `inserting` added it,
    /// the blank line before it, so an inserted-then-removed block leaves the
    /// file as it was — a blank line the user already had stays.
    func removing(_ range: ClosedRange<Int>, dropBlankLine: Bool, dropTrailingNewline: Bool) -> AgentManagedBlockText {
        var lines = lines
        lines.removeSubrange(range)
        let start = range.lowerBound
        let atEnd = start == lines.count
        if dropBlankLine, start > 0, lines[start - 1].isEmpty { lines.remove(at: start - 1) }
        return .init(lines: lines, newline: newline, endsWithNewline: endsWithNewline && !(atEnd && dropTrailingNewline))
    }
}

struct AgentManagedBlockReceipt: Codable {
    /// The file the block is in (the resolved, allowlisted path).
    let relativePath: String
    let blockID: String
    /// SHA-256 of the escaped body lines joined with `\n`.
    let fingerprint: String
    /// The file had no final newline before the block was appended.
    let addedTrailingNewline: Bool
    /// Insertion put a blank line before the begin marker. Receipts written
    /// before this was recorded decode as nil and keep the old rule.
    let addedBlankLine: Bool?
    static func key(_ relative: String, _ id: String) -> String { relative + "|" + id }
}

extension AgentLibraryService {
    static let blockReceiptPath = "managed_blocks.json"

    /// Blocks in every instruction file, without writing anything.
    public func managedBlockInventory() -> [AgentManagedBlockFile] {
        let receipts = (try? blockReceipts()) ?? [:]
        let instructions = instructionInventory()
        return AgentInstructionFile.all.map { file in
            let row = instructions.first { $0.id == file.id }
            let affected = instructions.filter { $0.resolvedPath != nil && $0.resolvedPath == row?.resolvedPath }
                .compactMap(\.target)
            let readers = affected.flatMap { $0.instructionReaders + $0.instructionCompatReaders }
            let targets = AgentLibraryTarget.allCases.filter { readers.contains($0) }
            do {
                let relative = try instructionPath(file.id)
                let snapshot = try files.snapshot(relative)
                let resolved = try files.relative(snapshot.resolved)
                let document = try Self.blockDocument(snapshot.data)
                guard let found = document.blocks() else {
                    return .init(file: file, path: snapshot.logical.path, resolvedPath: snapshot.resolved.path,
                                 revision: snapshot.revision, status: snapshot.data == nil ? .missing : .ready,
                                 errorCode: AgentLibraryError.corruptMarkers.code, blocks: [], hasCorruptMarkers: true,
                                 affectedTargets: targets)
                }
                let blocks = found.keys.sorted().map { id -> AgentManagedBlock in
                    let range = found[id]!
                    let body = Array(document.lines[(range.lowerBound + 1)..<range.upperBound])
                    let receipt = receipts[AgentManagedBlockReceipt.key(resolved, id)]
                    let same = receipt?.fingerprint == Self.blockFingerprint(body)
                    return .init(blockID: id, owned: receipt != nil && same, modified: receipt != nil && !same)
                }
                return .init(file: file, path: snapshot.logical.path, resolvedPath: snapshot.resolved.path,
                             revision: snapshot.revision, status: snapshot.data == nil ? .missing : .ready, errorCode: nil,
                             blocks: blocks, hasCorruptMarkers: false, affectedTargets: targets)
            } catch {
                return .init(file: file, path: row?.path ?? "", resolvedPath: nil, revision: "unavailable",
                             status: Self.status(error), errorCode: Self.code(error), blocks: [],
                             hasCorruptMarkers: false, affectedTargets: targets)
            }
        }
    }

    /// The block's text as written (unescaped).
    public func readManagedBlock(file: AgentInstructionFile, id: String, expectedRevision: String) throws -> String {
        let (_, _, document, range) = try locateBlock(file: file, id: id, expectedRevision: expectedRevision)
        guard let range else { throw AgentLibraryError.notFound }
        return AgentManagedBlockText.content(Array(document.lines[(range.lowerBound + 1)..<range.upperBound]))
    }

    /// Inserts the block (appended after one blank line) or replaces its
    /// lines. Everything outside the markers stays byte for byte. A file
    /// that is a link to the shared source is written through: every agent
    /// reading that source sees the block, and the link stays a link.
    public func upsertManagedBlock(file: AgentInstructionFile, id: String, content: String,
                                   expectedRevision: String) throws -> AgentLibraryMutationResult {
        guard content.utf8.count <= AgentManagedBlockText.maximumContentBytes, !content.contains("\0") else {
            throw AgentLibraryError.invalidDefinition
        }
        let (relative, resolved, document, range) = try locateBlock(file: file, id: id, expectedRevision: expectedRevision)
        let body = AgentManagedBlockText.body(content)
        let key = AgentManagedBlockReceipt.key(resolved, id)
        var receipts = try blockReceipts()
        let updated: AgentManagedBlockText
        var addedNewline = false
        var addedBlank: Bool?
        if let range {
            let current = Array(document.lines[(range.lowerBound + 1)..<range.upperBound])
            guard let receipt = receipts[key] else { throw AgentLibraryError.sameNameConflict }
            guard receipt.fingerprint == Self.blockFingerprint(current) else { throw AgentLibraryError.projectionModified }
            if current == body { return .init(unchanged: file.target.map { [$0] } ?? []) }
            updated = document.replacing(range, body: body)
            addedNewline = receipt.addedTrailingNewline
            addedBlank = receipt.addedBlankLine
        } else {
            updated = document.inserting(id, body: body)
            addedNewline = !document.lines.isEmpty && !document.endsWithNewline
            addedBlank = document.insertionAddsBlankLine
        }
        let backup = try files.write(relative, data: Data(updated.text.utf8), expectedRevision: expectedRevision,
                                     allowInstructionLink: true)
        receipts = try blockReceipts()
        receipts[key] = .init(relativePath: resolved, blockID: id, fingerprint: Self.blockFingerprint(body),
                              addedTrailingNewline: addedNewline, addedBlankLine: addedBlank)
        try saveBlockReceipts(receipts)
        return .init(changed: file.target.map { [$0] } ?? [], backups: [backup])
    }

    /// Removes a block the Library still owns, markers included, and the
    /// blank line it added before it.
    public func removeManagedBlock(file: AgentInstructionFile, id: String,
                                   expectedRevision: String) throws -> AgentLibraryMutationResult {
        let (relative, resolved, document, range) = try locateBlock(file: file, id: id, expectedRevision: expectedRevision)
        guard let range else { throw AgentLibraryError.notFound }
        let key = AgentManagedBlockReceipt.key(resolved, id)
        var receipts = try blockReceipts()
        guard let receipt = receipts[key] else { throw AgentLibraryError.notOwnedProjection }
        let current = Array(document.lines[(range.lowerBound + 1)..<range.upperBound])
        guard receipt.fingerprint == Self.blockFingerprint(current) else { throw AgentLibraryError.projectionModified }
        // A receipt from before `addedBlankLine` was recorded: the blank line
        // goes only where the old rule put it (end of file or before a blank).
        let after = range.upperBound + 1
        let legacyBlank = after == document.lines.count || (after < document.lines.count && document.lines[after].isEmpty)
        let updated = document.removing(range, dropBlankLine: receipt.addedBlankLine ?? legacyBlank,
                                        dropTrailingNewline: receipt.addedTrailingNewline)
        _ = try files.prepareWrite(relative, data: Data(updated.text.utf8), expectedRevision: expectedRevision,
                                   allowInstructionLink: true)
        receipts.removeValue(forKey: key)
        try saveBlockReceipts(receipts)
        let backup: AgentLibraryBackup
        do {
            backup = try files.write(relative, data: Data(updated.text.utf8), expectedRevision: expectedRevision,
                                     allowInstructionLink: true)
        } catch {
            // The block is still in the file exactly as the Library wrote it;
            // without its receipt it could never be updated or removed again.
            if var restored = try? blockReceipts() {
                restored[key] = receipt
                try? saveBlockReceipts(restored)
            }
            throw error
        }
        return .init(changed: file.target.map { [$0] } ?? [], backups: [backup])
    }

    func locateBlock(file: AgentInstructionFile, id: String, expectedRevision: String) throws
        -> (relative: String, resolved: String, document: AgentManagedBlockText, range: ClosedRange<Int>?) {
        guard AgentManagedBlockText.validID(id) else { throw AgentLibraryError.invalidDefinition }
        let relative = try instructionPath(file.id)
        let snapshot = try files.guarded(relative, revision: expectedRevision)
        let resolved = try files.relative(snapshot.resolved)
        let document = try Self.blockDocument(snapshot.data)
        guard let blocks = document.blocks() else { throw AgentLibraryError.corruptMarkers }
        return (relative, resolved, document, blocks[id])
    }
    static func blockDocument(_ data: Data?) throws -> AgentManagedBlockText {
        guard let data else { return .init("") }
        guard let text = String(data: data, encoding: .utf8) else { throw AgentLibraryError.invalidDocument }
        return .init(text)
    }
    static func blockFingerprint(_ body: [String]) -> String { AgentLibraryFiles.digest(Data(body.joined(separator: "\n").utf8)) }

    func blockReceipts() throws -> [String: AgentManagedBlockReceipt] {
        let stored = try files.readStorage(Self.blockReceiptPath)
        blockReceiptRevision = stored.map(AgentLibraryFiles.digest) ?? "missing"
        guard let stored else { return [:] }
        guard let receipts = try? JSONDecoder().decode([String: AgentManagedBlockReceipt].self, from: stored) else {
            throw AgentLibraryError.invalidReceipt
        }
        for (key, receipt) in receipts {
            guard key == AgentManagedBlockReceipt.key(receipt.relativePath, receipt.blockID),
                  files.instructionPaths.contains(receipt.relativePath), AgentManagedBlockText.validID(receipt.blockID),
                  receipt.fingerprint.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
                throw AgentLibraryError.invalidReceipt
            }
        }
        return receipts
    }
    func saveBlockReceipts(_ receipts: [String: AgentManagedBlockReceipt]) throws {
        let current = try files.readStorage(Self.blockReceiptPath).map(AgentLibraryFiles.digest) ?? "missing"
        guard current == blockReceiptRevision else { throw AgentLibraryError.staleRevision }
        let data = try JSONEncoder().encode(receipts)
        try files.atomic(data, to: files.storageURL(Self.blockReceiptPath))
        blockReceiptRevision = AgentLibraryFiles.digest(data)
    }
    /// Restoring a whole instruction file hands its blocks back to the user.
    func revokeBlockReceipts(relative: String) throws {
        let receipts = try blockReceipts()
        let remaining = receipts.filter { $0.value.relativePath != relative }
        if remaining.count != receipts.count { try saveBlockReceipts(remaining) }
    }
}

extension AgentInstructionFile {
    var target: AgentLibraryTarget? { if case .agent(let target) = self { target } else { nil } }
}

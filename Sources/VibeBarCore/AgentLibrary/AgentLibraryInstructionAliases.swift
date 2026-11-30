import Darwin
import Foundation

/// Ownership of one extra rule-file link (`instructionAliasRelativePaths`),
/// kept apart from `projections.json` so an older build reading that file
/// never meets a key it would refuse.
struct AgentInstructionAliasReceipt: Codable {
    let relativePath: String
    let destination: String
    let backupID: String
    let installed: Bool
}

extension AgentLibraryMutationResult {
    mutating func merge(_ other: AgentLibraryMutationResult) {
        for target in other.changed where !changed.contains(target) { changed.append(target) }
        for target in other.unchanged where !unchanged.contains(target) { unchanged.append(target) }
        problems += other.problems
        backups += other.backups
    }
}

/// Antigravity reads `~/.gemini/GEMINI.md`, `~/.gemini/AGENTS.md` and their
/// `~/.gemini/config/` counterparts, and loads files that resolve to one
/// file once. The Library therefore only ever writes the extra locations as
/// links to the shared file, and only while the host row (Gemini CLI's
/// `GEMINI.md`) itself reads the shared file — itself a link. A copy is
/// never written: a regular file with other text, or a link somewhere else,
/// is left as it is and reported, and while the host is a regular file or a
/// managed-block destination the extra locations are not touched at all.
extension AgentLibraryService {
    static let aliasReceiptPath = "instruction_aliases.json"

    /// The aliases read beside `host`'s file, with the agent that reads each.
    static func aliasPaths(host: AgentLibraryTarget) -> [(reader: AgentLibraryTarget, relative: String)] {
        // Only a row with a file of its own is a host.
        guard host.instructionRelativePath != nil else { return [] }
        return host.instructionReaders.flatMap { reader in reader.instructionAliasRelativePaths.map { (reader, $0) } }
    }

    /// Whether `host`'s own instruction file currently leads to the shared
    /// file (by path, whoever made the link), with the shared file present.
    /// Nil when that cannot be told (the shared file could not be read, or a
    /// link chain did not end): callers then change nothing.
    func hostShares(_ host: AgentLibraryTarget) -> Bool? {
        guard let relative = host.instructionRelativePath,
              let canonical = try? files.snapshot(AgentLibraryFiles.canonical) else { return nil }
        guard canonical.data != nil else { return false }
        guard let end = files.linkInfo(AgentLibraryFiles.canonical).resolved,
              let leaf = files.linkInfo(relative).resolved else { return nil }
        return leaf == end
    }

    func aliasSummaries(host: AgentLibraryTarget, canonicalEnd: String?) -> [AgentInstructionAlias] {
        let paths = Self.aliasPaths(host: host)
        guard !paths.isEmpty else { return [] }
        let receipts = (try? aliasReceipts()) ?? [:]
        let canonicalDigest = (try? files.snapshot(AgentLibraryFiles.canonical))?.data.map(AgentLibraryFiles.digest)
        return paths.map { reader, relative in
            let link = files.linkInfo(relative)
            let shares = canonicalEnd != nil && link.resolved == canonicalEnd
            let owned = receipts[relative].map { $0.installed && $0.destination == link.destination } ?? false
            do {
                let snapshot = try files.snapshot(relative)
                let sameText = !snapshot.isSymlink && snapshot.data.map(AgentLibraryFiles.digest) == canonicalDigest
                return .init(target: reader, path: snapshot.logical.path, status: snapshot.data == nil ? .missing : .ready,
                             sharesCanonical: shares, projectionOwned: owned,
                             conflict: !shares && (snapshot.isSymlink || (snapshot.data != nil && !sameText)))
            } catch {
                return .init(target: reader, path: files.home.appendingPathComponent(relative).path,
                             status: Self.status(error), sharesCanonical: shares, projectionOwned: false,
                             conflict: !shares)
            }
        }
    }

    /// Links every alias of `host` that is missing (or a regular file holding
    /// exactly the shared text) to the shared file. Called only while the
    /// host reads the shared file. A missing parent folder means the agent is
    /// not installed: that location is skipped, not created.
    func deliverInstructionAliases(host: AgentLibraryTarget) -> AgentLibraryMutationResult {
        var result = AgentLibraryMutationResult()
        let paths = Self.aliasPaths(host: host)
        guard !paths.isEmpty else { return result }
        do {
            let canonical = try files.snapshot(AgentLibraryFiles.canonical)
            guard let text = canonical.data, let end = files.linkInfo(AgentLibraryFiles.canonical).resolved else {
                throw AgentLibraryError.missingCanonical
            }
            let destination = try files.url(AgentLibraryFiles.canonical).path
            for (reader, relative) in paths {
                do {
                    var receipts = try aliasReceipts()
                    let link = files.linkInfo(relative)
                    if link.resolved == end {
                        // A link that already leads there, ours or the user's.
                        // A receipt left uninstalled by an interrupted write is
                        // completed only when the leaf is exactly that link.
                        if let receipt = receipts[relative], !receipt.installed, link.destination == receipt.destination {
                            receipts[relative] = .init(relativePath: relative, destination: receipt.destination,
                                                       backupID: receipt.backupID, installed: true)
                            try saveAliasReceipts(receipts)
                        }
                        continue
                    }
                    let parent = files.home.appendingPathComponent(relative).deletingLastPathComponent()
                    guard try directoryExists(parent) else { continue }
                    let before = try files.snapshot(relative)
                    if before.isSymlink { throw AgentLibraryError.sameNameConflict }
                    if let old = before.data, old != text { throw AgentLibraryError.sameNameConflict }
                    let backup = try files.backupFile(relative)
                    _ = try files.guarded(relative, revision: before.revision)
                    _ = try files.guarded(AgentLibraryFiles.canonical, revision: canonical.revision)
                    // Ownership is recorded before the link exists, so an
                    // interrupted write never leaves a link nobody owns.
                    receipts[relative] = .init(relativePath: relative, destination: destination,
                                               backupID: backup.id, installed: false)
                    try saveAliasReceipts(receipts)
                    try files.atomicSymlink(destination, to: files.url(relative))
                    receipts[relative] = .init(relativePath: relative, destination: destination,
                                               backupID: backup.id, installed: true)
                    try saveAliasReceipts(receipts)
                    if !result.changed.contains(reader) { result.changed.append(reader) }
                    result.backups.append(backup)
                } catch { result.problems.append(.init(target: reader, code: Self.code(error))) }
            }
        } catch {
            result.problems.append(.init(target: paths[0].reader, code: Self.code(error)))
        }
        return result
    }

    /// Removes the alias links Vibe Bar made beside `host`, each only while
    /// it is still exactly the link the receipt names; what was there before
    /// (usually nothing) comes back from the backup.
    func withdrawInstructionAliases(host: AgentLibraryTarget) -> AgentLibraryMutationResult {
        var result = AgentLibraryMutationResult()
        for (reader, relative) in Self.aliasPaths(host: host) {
            do {
                var receipts = try aliasReceipts()
                guard let receipt = receipts[relative] else { continue }
                let leaf = try? FileManager.default.destinationOfSymbolicLink(atPath: files.url(relative).path)
                // A receipt left uninstalled by an interrupted write whose
                // leaf is exactly its link is Vibe Bar's link all the same.
                if !receipt.installed && leaf != receipt.destination {
                    // Never linked: nothing of ours is on disk.
                    receipts.removeValue(forKey: relative)
                    try saveAliasReceipts(receipts)
                    continue
                }
                guard leaf == receipt.destination else { throw AgentLibraryError.projectionModified }
                let snapshot = try files.snapshot(relative)
                let record = try files.backup(receipt.backupID)
                guard record.relativePath == relative else { throw AgentLibraryError.invalidReceipt }
                let safetyCopy = try files.restore(record, expectedRevision: snapshot.revision)
                receipts.removeValue(forKey: relative)
                try saveAliasReceipts(receipts)
                if !result.changed.contains(reader) { result.changed.append(reader) }
                result.backups.append(safetyCopy)
            } catch { result.problems.append(.init(target: reader, code: Self.code(error))) }
        }
        return result
    }

    /// Brings every host's aliases in line with the host: linked while it
    /// reads the shared file, Vibe Bar's own links removed once it does not.
    /// An installation that shared instructions before the aliases existed
    /// gets them here without sharing again.
    func reconcileInstructionAliases() -> AgentLibraryMutationResult {
        var result = AgentLibraryMutationResult()
        for host in AgentLibraryTarget.allCases where !Self.aliasPaths(host: host).isEmpty {
            switch hostShares(host) {
            case true?: result.merge(deliverInstructionAliases(host: host))
            case false?: result.merge(withdrawInstructionAliases(host: host))
            case nil: continue
            }
        }
        return result
    }

    /// Restoring an alias file from a backup hands it back to the user.
    func revokeAliasReceipt(relative: String) throws {
        var receipts = try aliasReceipts()
        if receipts.removeValue(forKey: relative) != nil { try saveAliasReceipts(receipts) }
    }

    func directoryExists(_ directory: URL) throws -> Bool {
        try files.ancestors(directory, create: false)
        var info = stat()
        guard lstat(directory.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw AgentLibraryError.ioFailure
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw AgentLibraryError.unsafePath }
        return true
    }

    func aliasReceipts() throws -> [String: AgentInstructionAliasReceipt] {
        let stored = try files.readStorage(Self.aliasReceiptPath)
        aliasReceiptRevision = stored.map(AgentLibraryFiles.digest) ?? "missing"
        guard let stored else { return [:] }
        guard let receipts = try? JSONDecoder().decode([String: AgentInstructionAliasReceipt].self, from: stored) else {
            throw AgentLibraryError.invalidReceipt
        }
        let aliases = Set(AgentLibraryTarget.allCases.flatMap(\.instructionAliasRelativePaths))
        let destination = files.home.appendingPathComponent(AgentLibraryFiles.canonical).path
        for (key, receipt) in receipts {
            guard key == receipt.relativePath, aliases.contains(key), receipt.destination == destination,
                  UUID(uuidString: receipt.backupID) != nil else { throw AgentLibraryError.invalidReceipt }
        }
        return receipts
    }

    func saveAliasReceipts(_ receipts: [String: AgentInstructionAliasReceipt]) throws {
        let current = try files.readStorage(Self.aliasReceiptPath).map(AgentLibraryFiles.digest) ?? "missing"
        guard current == aliasReceiptRevision else { throw AgentLibraryError.staleRevision }
        let data = try JSONEncoder().encode(receipts)
        try files.atomic(data, to: files.storageURL(Self.aliasReceiptPath))
        aliasReceiptRevision = AgentLibraryFiles.digest(data)
    }
}

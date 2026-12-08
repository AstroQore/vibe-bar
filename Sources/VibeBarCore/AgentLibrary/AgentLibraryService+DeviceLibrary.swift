import Foundation

extension AgentLibraryService {
    struct LibraryInstructions: Sendable {
        let text: String?
        let revision: String
    }

    func libraryInstructions() throws -> LibraryInstructions {
        let snapshot = try files.snapshot(AgentLibraryFiles.canonical, followInstructionLinks: false)
        guard let data = snapshot.data else { return LibraryInstructions(text: nil, revision: snapshot.revision) }
        guard let text = String(data: data, encoding: .utf8) else { throw AgentLibraryError.invalidDocument }
        return LibraryInstructions(text: text, revision: snapshot.revision)
    }

    func prepareLibraryInstructionsBackup(expectedRevision: String) throws -> URL {
        guard try libraryInstructions().revision == expectedRevision else { throw AgentLibraryError.staleRevision }
        let backup = try files.backupFile(AgentLibraryFiles.canonical)
        return files.storageURL("backups/" + backup.id + ".json")
    }

    func writeLibraryInstructions(_ text: String, expectedRevision: String, backup location: URL? = nil) throws -> URL? {
        let before = try libraryInstructions()
        guard before.revision == expectedRevision else { throw AgentLibraryError.staleRevision }
        let data = Data(text.utf8)
        if before.text.map({ Data($0.utf8) }) == data { return nil }
        let record = try location.map { try libraryInstructionBackup($0) }
        let prepared = record.map { AgentLibraryBackup(id: $0.id, relativePath: $0.relativePath, createdAt: $0.createdAt) }
        let backup = try files.write(AgentLibraryFiles.canonical, data: data, expectedRevision: expectedRevision,
                                     preparedBackup: prepared)
        return files.storageURL("backups/" + backup.id + ".json")
    }

    func restoreLibraryInstructions(_ backup: URL, expectedRevision: String) throws {
        let before = try libraryInstructions()
        guard before.revision == expectedRevision else { throw AgentLibraryError.staleRevision }
        let record = try libraryInstructionBackup(backup)
        _ = try files.restore(record, expectedRevision: expectedRevision)
    }

    private func libraryInstructionBackup(_ backup: URL) throws -> AgentLibraryBackupRecord {
        let id = backup.deletingPathExtension().lastPathComponent
        guard UUID(uuidString: id) != nil, backup == files.storageURL("backups/" + id + ".json") else {
            throw AgentLibraryError.invalidReceipt
        }
        let record = try files.backup(id)
        guard record.relativePath == AgentLibraryFiles.canonical, record.kind != "symlink" else {
            throw AgentLibraryError.invalidReceipt
        }
        return record
    }
}

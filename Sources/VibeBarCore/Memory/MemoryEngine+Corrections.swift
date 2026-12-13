import Foundation

extension MemoryEngine {
    /// Use the same domain attribution as context's query log. A retired
    /// private hub still fences local content unless a live hub answers.
    func contextDomain(cwd: String?, liveHub: MemoryNoteRecord?) -> String? {
        if let liveHub { return liveHub.domain }
        return cwd.flatMap { projectHub(forWorkingDirectory: $0, includeRetired: true)?.domain }
    }

    func pruneCorrections() {
        try? correctionStore(create: false)?.prune(at: configuration.now())
    }

    private func correctionStore(create: Bool) -> MemoryCorrectionStore? {
        if let corrections { return corrections }
        let url = configuration.sidecarDirectory.appendingPathComponent(MemoryCorrectionStore.fileName)
        guard create || FileManager.default.fileExists(atPath: url.path) else { return nil }
        corrections = MemoryCorrectionStore(url: url)
        return corrections
    }

    func recordCorrection(
        _ session: MemoryCorrectionSession, cwd: String?, text: String?, replaces: UUID?, withdraw: UUID?
    ) throws -> MemoryCorrectionReceipt {
        if let text, let kind = MemorySecretScanner.finding(in: [text]) {
            throw MemoryVaultWriteError("The correction looks like it contains a credential (\(kind)). Nothing was stored.")
        }
        guard let store = correctionStore(create: text != nil && replaces == nil) else {
            if withdraw != nil || replaces != nil {
                let url = configuration.sidecarDirectory.appendingPathComponent(MemoryCorrectionStore.fileName)
                if !FileManager.default.fileExists(atPath: url.path) {
                    throw MemoryCorrectionStore.Failure.unknownCorrection
                }
            }
            throw MemoryCorrectionStore.Failure.storage
        }
        let domain = correctionDomain(cwd: cwd)
        let id = withdraw ?? UUID()
        return try store.access(session, at: configuration.now()) { entries in
            if let target = replaces ?? withdraw {
                guard let index = entries.firstIndex(where: { $0.domain == domain && $0.correction.id == target })
                else { throw MemoryCorrectionStore.Failure.unknownCorrection }
                entries.remove(at: index)
            }
            if let text {
                entries.insert(.init(correction: MemorySessionCorrection(id: id, text: text), domain: domain), at: 0)
                if entries.count > MemoryCorrectionStore.limit { entries.removeLast() }
            }
            let count = entries.count(where: { $0.domain == domain })
            let action = withdraw == nil ? "Recorded" : "Withdrew"
            return (MemoryCorrectionReceipt(id: id, action: action, activeCount: count, replaces: replaces), true)
        }
    }

    func sessionCorrections(
        _ session: MemoryCorrectionSession, domain: String?, pendingOnly: Bool = false
    ) -> [MemorySessionCorrection] {
        guard let store = correctionStore(create: false) else { return [] }
        return (try? store.access(session, at: configuration.now()) { entries in
            let scoped = entries.filter { $0.domain == domain }
            let selected = scoped.filter { !pendingOnly || !$0.promoted }.map(\.correction)
            return (selected, !scoped.isEmpty)
        }) ?? []
    }

    func pendingSessionCorrections(_ session: MemoryCorrectionSession, cwd: String?) -> [MemorySessionCorrection] {
        sessionCorrections(session, domain: correctionDomain(cwd: cwd), pendingOnly: true)
    }

    private func correctionDomain(cwd: String?) -> String? {
        contextDomain(cwd: cwd, liveHub: cwd.flatMap { projectHub(forWorkingDirectory: $0) })
    }

    /// A successful same-domain save can promote exact text or an explicitly
    /// linked correction. Promoted corrections still describe this session.
    func markSavedCorrection(
        _ session: MemoryCorrectionSession, cwd: String?, text: String, id: UUID?, result: MemoryWriteResult
    ) -> Bool {
        switch result.action {
        case .created, .merged, .alreadyKnown, .superseded, .updated: break
        default: return false
        }
        let domain = correctionDomain(cwd: cwd)
        guard let path = result.path, let note = index.record(path: path), note.domain == domain,
              note.statusValue == .active, let store = correctionStore(create: false)
        else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (try? store.access(session, at: configuration.now()) { entries in
            let matches = entries.indices.filter {
                let entry = entries[$0]
                return entry.domain == domain && (id.map { entry.correction.id == $0 } ?? (entry.correction.text == trimmed))
            }
            for index in matches { entries[index].promoted = true }
            return (!matches.isEmpty, !matches.isEmpty)
        }) ?? false
    }
}

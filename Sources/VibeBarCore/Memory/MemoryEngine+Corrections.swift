import Foundation

extension MemoryEngine {
    func pruneCorrections() {
        try? corrections?.maintain(at: configuration.now())
    }

    private func correctionStore(create: Bool) throws -> MemoryCorrectionStore {
        if let corrections { return corrections }
        guard !correctionStoreUnavailable else { throw MemoryCorrectionStore.Failure.storage }
        guard create else { throw MemoryCorrectionStore.Failure.unknownCorrection }
        let url = configuration.sidecarDirectory.appendingPathComponent(MemoryCorrectionStore.fileName)
        guard let store = MemoryCorrectionStore(url: url) else {
            correctionStoreUnavailable = true
            throw MemoryCorrectionStore.Failure.storage
        }
        corrections = store
        return store
    }

    func recordCorrection(
        _ session: MemoryCorrectionSession, cwd: String?, text: String?, replaces: UUID?, withdraw: UUID?
    ) throws -> MemoryCorrectionReceipt {
        if let text, let kind = MemorySecretScanner.finding(in: [text]) {
            throw MemoryVaultWriteError("The correction looks like it contains a credential (\(kind)). Nothing was stored.")
        }
        let store = try correctionStore(create: text != nil && replaces == nil)
        let domain = try localDomainAttribution(scope: nil, cwd: cwd, cwdHub: liveHub(cwd: cwd)).get().domain
        let id = withdraw ?? UUID()
        return try store.update(session, at: configuration.now()) { entries in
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
        let now = configuration.now()
        guard let corrections, let entries = try? corrections.read(session, at: now) else { return [] }
        let scoped = entries.filter { $0.domain == domain }
        if !scoped.isEmpty { corrections.noteActivity(session, at: now) }
        return scoped.filter { !pendingOnly || !$0.promoted }.map(\.correction)
    }

    /// A successful same-domain save can promote exact text or an explicitly
    /// linked correction. Promoted corrections still describe this session.
    func markSavedCorrection(
        _ session: MemoryCorrectionSession, cwd: String?, scope: String?, text: String, id: UUID?, result: MemoryWriteResult
    ) -> Bool {
        switch result.action {
        case .created, .merged, .alreadyKnown, .superseded, .updated: break
        default: return false
        }
        guard let corrections,
              let attribution = try? localDomainAttribution(scope: scope, cwd: cwd, cwdHub: liveHub(cwd: cwd)).get(),
              let path = result.path, let note = index.record(path: path), note.domain == attribution.domain,
              note.statusValue == .active
        else { return false }

        let now = configuration.now()
        let displayText = MemoryFormatting.singleLine(text)
        func matches(_ entry: MemoryCorrectionStore.Entry) -> Bool {
            guard entry.domain == attribution.domain else { return false }
            if let id { return entry.correction.id == id }
            return MemoryFormatting.singleLine(entry.correction.text) == displayText
        }
        guard let entries = try? corrections.read(session, at: now) else { return false }
        let matching = entries.filter(matches)
        guard !matching.isEmpty else { return false }
        if matching.allSatisfy(\.promoted) { return true }

        return (try? corrections.update(session, at: now) { entries in
            let indices = entries.indices.filter { matches(entries[$0]) }
            let unpromoted = indices.filter { !entries[$0].promoted }
            for index in unpromoted { entries[index].promoted = true }
            return (!indices.isEmpty, !unpromoted.isEmpty)
        }) ?? false
    }
}

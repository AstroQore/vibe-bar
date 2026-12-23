extension UsageProjectionContext {
    func applyHandoffs(_ decisions: SyncUsageSummary.ResolvedInput) {
        writers = decisions.writers
        movedWriters = decisions.movedWriters
        suspendedVias = decisions.suspendedVias
        vias = decisions.vias
        diagnostics.append(contentsOf: decisions.handoffDiagnostics)
        var sharedByVia: [String: LegacySubject] = [:]
        for id in legacy.keys.sorted(by: Self.less) {
            guard let subject = legacy[id], let via = subject.via, subject.sharing else { continue }
            if sharedByVia[via] == nil { sharedByVia[via] = subject }
        }
        // Held writers and conflicts leave their legacy subject's days unknown.
        for id in writers.keys.sorted(by: Self.less) {
            guard let plan = writers[id], plan.held, let via = plan.via, let from = plan.heldFrom,
                  let subject = sharedByVia[via] else { continue }
            legacy[subject.id]?.unknown.append((from, nil))
        }
        for via in vias.keys.sorted(by: Self.less) {
            guard let state = vias[via], state.conflict, let from = state.conflictFrom,
                  let subject = sharedByVia[via] else { continue }
            legacy[subject.id]?.unknown.append((from, nil))
        }
        if isGroup {
            for id in writers.keys.sorted(by: Self.less) {
                guard let plan = writers[id], !plan.held, plan.subject == id, plan.link != "bound",
                      writerRevisions[id] == nil else { continue }
                drafts.append(UsageProjectionWriterDraft(subject: id, name: devices[id]?.name ?? id, timeZone: plan.zone))
            }
        }
    }
}

import Foundation

extension UsageProjectionContext {
    /// § 4.7 validation, in decision order so every record a resolution
    /// names has been judged first.
    func validHandoffs() -> [String: Input.HandoffRecord] {
        var valid: [String: Input.HandoffRecord] = [:]
        let ordered = input.handoffs.sorted { ($0.decision, $0.digest) < ($1.decision, $1.digest) }
        for record in ordered {
            guard input.validClaims[record.owner]?.contains(record.authorityClaim) == true else { continue }
            if record.decision == 1 {
                valid[record.digest] = record
                continue
            }
            let named = record.resolves.compactMap { valid[$0] }
            guard named.count == record.resolves.count, Set(record.resolves).count == record.resolves.count,
                  record.sequence == 1, named.allSatisfy({ $0.via == record.via && $0.sequence == 1 }),
                  Set(named.map { "\($0.binding)|\($0.writer)|\($0.hour)" }).count >= 2,
                  named.contains(where: {
                      $0.writer == record.writer && $0.binding == record.binding && $0.hour == record.hour
                          && $0.start == record.start && $0.markerHead == record.markerHead
                          && $0.markerHash == record.markerHash
                  }),
                  record.decision == (named.map(\.decision).max() ?? 0) + 1,
                  !named.contains(where: { other in
                      other.decision >= 2 && other.resolves.contains(where: record.resolves.contains)
                  }) else { continue }
            valid[record.digest] = record
        }
        return valid
    }

    /// § 9.2 effective decisions and § 9.3's applied set, per `via`.
    private func decideVias(_ valid: [String: Input.HandoffRecord]) {
        let applied = Set(input.reference.states.flatMap(\.handoffs))
        let byVia = Dictionary(grouping: valid.values.filter { $0.sequence == 1 }, by: \.via)
        for via in byVia.keys.sorted(by: Self.less) {
            let records = byVia[via] ?? []
            let superseded = Set(records.filter { $0.decision >= 2 }.flatMap(\.resolves))
            let tips = records.filter { !superseded.contains($0.digest) }.sorted { Self.less($0.digest, $1.digest) }
            let byWriter = Dictionary(grouping: tips, by: \.writer)
            let disagree = byWriter.values.contains { Set($0.map { "\($0.binding)|\($0.hour)" }).count > 1 }
            let binders = byWriter.filter { $0.value.contains { $0.binding == "bind" } }.count
            var state = ViaState()
            state.involved = Set(tips.map(\.writer))
            // § 9.2: every writer whose records a resolution names, all now
            // superseded, has an effective reject — in conflict or not.
            for record in records where superseded.contains(record.digest) && byWriter[record.writer] == nil {
                state.rejected.insert(record.writer)
                state.rejectHours[record.writer] = min(state.rejectHours[record.writer] ?? record.hour, record.hour)
            }
            if !disagree && binders <= 1 {
                for writer in byWriter.keys.sorted(by: Self.less) {
                    guard let first = byWriter[writer]?.first else { continue }
                    if first.binding == "bind" {
                        state.contractWriter = writer
                        state.contractStart = first.start
                        state.bound = first.hour
                    } else {
                        state.rejected.insert(writer)
                        state.rejectHours[writer] = first.hour
                    }
                }
                state.applied = tips.map(\.digest)
            } else {
                state.conflict = true
                state.conflictFrom = tips.map(\.hour).min()
                // Every applied record still among the tips stays applied,
                // as long as those records still agree with one another;
                // otherwise no decision is applied.
                let kept = tips.filter { applied.contains($0.digest) }
                let keptByWriter = Dictionary(grouping: kept, by: \.writer)
                let keptDisagree = keptByWriter.values.contains { Set($0.map { "\($0.binding)|\($0.hour)" }).count > 1 }
                let keptBinders = keptByWriter.filter { $0.value.contains { $0.binding == "bind" } }.count
                if !kept.isEmpty && !keptDisagree && keptBinders <= 1 {
                    state.applied = kept.map(\.digest)
                    for writer in keptByWriter.keys.sorted(by: Self.less) {
                        guard let first = keptByWriter[writer]?.first else { continue }
                        if first.binding == "bind" {
                            state.contractWriter = writer
                            state.contractStart = first.start
                            state.bound = first.hour
                        } else {
                            state.rejected.insert(writer)
                            state.rejectHours[writer] = first.hour
                        }
                    }
                } else {
                    state.bound = tips.filter { $0.binding == "bind" }.map(\.hour).min()
                }
                diagnostics.append("handoff_conflict via=\(via)")
            }
            vias[via] = state
        }
    }

    static func validZone(_ zone: String?) -> String? {
        guard let zone, !zone.isEmpty, zone.utf8.count <= 64, TimeZone(identifier: zone) != nil else { return nil }
        return zone
    }

    /// § 6 step 3 with § 9.2 and § 9.3.
    func classifyWriters() {
        let valid = validHandoffs()
        decideVias(valid)
        var sharedByVia: [String: LegacySubject] = [:]
        var anyByVia: [String: LegacySubject] = [:]
        for id in legacy.keys.sorted(by: Self.less) {
            guard let subject = legacy[id], let via = subject.via else { continue }
            if anyByVia[via] == nil { anyByVia[via] = subject }
            if subject.sharing, sharedByVia[via] == nil { sharedByVia[via] = subject }
        }
        var contracts: [String: String] = [:]
        for via in vias.keys.sorted(by: Self.less) {
            if let writer = vias[via]?.contractWriter, contracts[writer] == nil { contracts[writer] = via }
        }
        // § 9.2 lost decisions: a writer the reference result named for a
        // subject whose applied record is no longer readable, or that it
        // already held as `confirm_again`, stays held until the user
        // confirms again. Keyed by writer, the `via` of that subject.
        var lost: [String: String] = [:]
        for state in input.reference.states.sorted(by: { Self.less($0.subject, $1.subject) }) {
            guard let subject = legacy[state.subject], subject.sharing, let via = subject.via,
                  state.link == "confirm_again" || state.handoffs.contains(where: { valid[$0] == nil }) else { continue }
            for writer in state.writers where lost[writer].map({ Self.less(via, $0) }) ?? true { lost[writer] = via }
        }
        // § 9.3: a writer that takes part in a conflicted `via` is classified
        // by the conflict whatever its marker says now.
        var participant: [String: String] = [:]
        for via in vias.keys.sorted(by: Self.less).reversed() {
            guard let state = vias[via], state.conflict, sharedByVia[via] != nil else { continue }
            for writer in state.involved { participant[writer] = via }
        }
        func firstEvent(_ id: String) -> Int64? {
            (input.writerEvents[id] ?? []).filter { $0.via == nil && $0.tool.supportsTokenCost }.map(\.t).min()
        }
        for device in input.devices.sorted(by: { Self.less($0.id, $1.id) })
        where device.kind == .writer && !device.unavailable {
            let id = device.id
            let ownZone = writerRevisions[id]?.timeZone ?? Self.validZone(device.timeZone) ?? "UTC"
            var plan = WriterPlan(id: id, link: "none", held: false, lower: nil, subject: id, zone: ownZone)
            defer { writers[id] = plan }
            guard device.deviceHeadVerified else {
                plan.held = true
                diagnostics.append("writer_device_head_missing writer=\(id)")
                // A contract already names this writer: v1 stays bounded at
                // H, so the legacy subject's days from the contract start are
                // unknown until the writer's events can be read.
                if let via = contracts[id], let state = vias[via] {
                    plan.via = via
                    plan.heldFrom = state.contractStart
                }
                continue
            }
            if let via = contracts[id], let state = vias[via] {
                plan.link = "bound"
                plan.lower = state.contractStart
                plan.via = via
                plan.handoffs = state.applied
                if let subject = sharedByVia[via], let zone = subject.zone {
                    plan.subject = subject.id
                    plan.zone = zone
                } else if let zone = anyByVia[via]?.zone {
                    plan.zone = zone
                }
                if let marker = device.marker, marker.via != via || marker.hour != state.bound {
                    diagnostics.append("bound_marker_differs writer=\(id)")
                }
                continue
            }
            // L3: a rejected writer counts as its own device from the reject
            // record's hour, marker or not, conflict or not.
            func reject(_ state: ViaState) {
                plan.link = "rejected"
                plan.lower = state.rejectHours[id]
                plan.handoffs = state.applied
            }
            if let via = participant[id], let state = vias[via] {
                plan.via = via
                if state.rejected.contains(id) {
                    reject(state)
                } else {
                    plan.link = "conflict"
                    plan.held = true
                    plan.heldFrom = state.conflictFrom ?? device.marker?.hour
                }
                continue
            }
            let markerVia = device.marker.flatMap { Input.isUUID($0.via) ? $0.via : nil }
            // L1: a lost decision holds the writer only while its marker
            // still names that `via` or it has none; a marker naming another
            // `via` decides below like any other.
            if markerVia == nil, let via = lost[id], sharedByVia[via] != nil {
                // The lost decision's writer no longer carries a marker (a
                // bound writer may drop it): still held, from its first
                // event, the earliest hour it could have counted — unless a
                // readable reject for it on that `via` decides (L2).
                let state = vias[via] ?? ViaState()
                plan.via = via
                if state.rejected.contains(id) {
                    reject(state)
                } else {
                    plan.link = "confirm_again"
                    plan.held = true
                    plan.heldFrom = firstEvent(id)
                }
                continue
            }
            guard let marker = device.marker, let via = markerVia else {
                // L3: no marker, but an effective reject on some `via`,
                // shared or not — a reject does not lapse with the legacy
                // subject's sharing (the smallest, when there are several).
                if let via = vias.keys.sorted(by: Self.less).first(where: { vias[$0]?.rejected.contains(id) == true }),
                   let state = vias[via] {
                    plan.via = via
                    reject(state)
                }
                continue
            }
            plan.via = via
            guard sharedByVia[via] != nil else {
                plan.link = "own"
                plan.lower = marker.hour
                continue
            }
            let state = vias[via] ?? ViaState()
            if state.rejected.contains(id) {
                reject(state)
            } else if lost[id] == via {
                // L1: the lost decision still holds a writer whose marker
                // names its `via`, ahead of the table's general rows.
                plan.link = "confirm_again"
                plan.held = true
                plan.heldFrom = marker.hour
            } else if state.conflict {
                plan.link = "conflict"
                plan.held = true
                plan.heldFrom = state.conflictFrom ?? marker.hour
            } else if let other = state.contractWriter {
                plan.link = devices[other]?.revoked == true ? "needs_recovery" : "conflict"
                plan.held = true
                plan.heldFrom = marker.hour
            } else {
                plan.link = "waiting"
                plan.held = true
                plan.heldFrom = marker.hour
            }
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

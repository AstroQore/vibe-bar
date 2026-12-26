import Foundation

#if DEBUG
extension DeviceSyncEngine {
    /// One D2 transition. Only fixtures can call this while the publishing
    /// loop and reader adoption are being wired in D3.
    @discardableResult
    package func debugStepUsagePublication(_ key: UsageProjectorRunKey, triggered: Bool = true,
                                           execute: Bool = true) async throws -> UsagePublicationAction {
        try await exclusive(reportFailures: false) {
            let member = try await self.member()
            try requirePublicationLoopback(member, key: key)
            if !usagePublicationSuspended,
               member.pin?.latest?.devices[member.device]?.active == true {
                try await catchUp()
            }
            let current = try await self.member()
            let mark = try await store.usageSummaryReadMark()
            let probe = UsagePublicationKey(run: key)
            let progress: UsagePublicationProgress?
            let pending: SyncStore.Pending?
            let transport: UsagePublicationTransport
            let eligibility: UsagePublicationEligibility
            do {
                progress = try await store.usagePublicationProgress(for: key)
                pending = try await store.pending(SyncCollection.usageSummary).first
                let scope = SyncScope(workspace: key.workspace, collection: SyncCollection.usageSummary, owner: key.device)
                let stop = try await store.usagePublicationStorageStop(for: probe)
                if let pending {
                    let work = try SyncJSON.parse(pending.plaintext)
                    if let link = try SyncStore.PublicationEnvelope(work, scope: scope) {
                        let owner = try await store.publicationOwner(link.key, current: progress?.run.plan)
                        transport = .derive(pending: (owner, link.operation), stop: stop)
                    } else {
                        let kind = work["operation_kind"]?.text.flatMap(SyncStore.UsageOperationKind.init(rawValue:))
                        let control = kind != nil && kind != .projectionBatch && kind != .projectionManifest
                        transport = .derive(pending: (control ? .control : .unknown, .records), stop: stop)
                    }
                } else {
                    transport = .derive(pending: nil, stop: stop)
                }
                eligibility = try await publicationEligibility(key, progress: progress, current: current, mark: mark)
            } catch is UsagePublicationRecovery {
                // Passive settlement remains possible even when recovery
                // forbids signing or advancing the plan.
                if execute, let pending = try await store.pending(SyncCollection.usageSummary).first {
                    do { try await settleUsageAuthorityEnvelope(pending, allowReplay: false) }
                    catch is UsagePublicationRecovery {}
                    catch let error as SyncProtocolError where error.code == "usage_authority_outcome_pending" {}
                }
                return .recover
            }

            let action = UsagePublicationAction.select(phase: progress?.run.phase, transport: transport,
                eligibility: eligibility, triggered: triggered, nextBatchConfirmed: progress?.hasUnappliedReceipt ?? false)
            guard execute else { return action }
            if let progress {
                let (run, header, received) = (progress.run, progress.header, progress.receivedRecords)
                var next = run
                switch action {
                case .prepareRecords:
                    next.phase = header.batches.isEmpty ? .manifestPending : .writingRecords
                case .advanceConfirmed:
                    if run.phase == .manifestPending {
                        next.phase = .verifying
                    } else {
                        next.confirmedRecords = received
                        if next.confirmedRecords == header.batches.count { next.phase = .manifestPending }
                    }
                case .retire, .retireRetainingStorageStop, .retireAndSettle:
                    next.phase = .retired
                    next.invalidationReason = run.invalidationReason ?? eligibility.rawValue
                case .writeRecords:
                    let batch = try await store.usagePublicationBatch(header, index: received)
                    try await sendUsagePublication(header, index: received, batch: batch, mark: mark)
                case .verifyTargetAndWriteManifest:
                    guard let mirror = try await store.verifiedUsagePublicationMirror(for: header.key, mark: mark),
                          try await store.usagePublicationTargetMatches(header, mirror: mirror) else {
                        guard try await store.usageSummaryReadMark() == mark else { return .waitForEvidence }
                        next.phase = .retired
                        next.invalidationReason = "usage_publication_target_unverified"
                        try await store.saveUsagePublicationRun(next, replacing: run)
                        return .retire
                    }
                    let manifest = try SyncJSON.parse(header.manifest)
                    try await sendUsagePublication(header, index: header.batches.count,
                        batch: [.init(identifier: "manifest", payload: manifest)], mark: mark)
                default: break
                }
                if next != run { try await store.saveUsagePublicationRun(next, replacing: run) }
            }
            if let pending {
                switch action {
                case .settleAndMayRetry, .deferToOwnerMayRetry:
                    try await settleUsageAuthorityEnvelope(pending)
                case .settlePassively, .retireAndSettle, .recover, .inconsistentPending:
                    do { try await settleUsageAuthorityEnvelope(pending, allowReplay: false) }
                    catch let error as SyncProtocolError where error.code == "usage_authority_outcome_pending" {}
                default: break
                }
            }
            return action
        }
    }

    private func requirePublicationLoopback(_ current: Context, key: UsageProjectorRunKey) throws {
        try syncRequire(allowLoopback && current.configuration.origin.url.host == "127.0.0.1" &&
            current.workspace == key.workspace && current.device == key.device, "usage_publication_requires_loopback")
    }

    /// A new term starts with the actual owner stream. The caller can build
    /// the plan with the returned mirror after this verified transition.
    package func debugRebuildUsagePublicationOwnerMirror(_ key: UsageProjectorRunKey) async throws -> UsagePublicationOwnerMirror {
        try await exclusive(reportFailures: false) {
            let current = try await self.member(writing: true)
            try requirePublicationLoopback(current, key: key)
            try syncRequire(!usagePublicationSuspended, "usage_publication_suspended")
            try await catchUp()
            let mark = try await store.usageSummaryReadMark()
            guard let latest = context,
                  try await publicationEligibility(key, progress: nil, current: latest, mark: mark) == .eligible else {
                throw SyncProtocolError("usage_publication_mirror_unverified")
            }
            let probe = UsagePublicationKey(run: key)
            guard let mirror = try await store.verifiedUsagePublicationMirror(for: probe, mark: mark) else {
                throw SyncProtocolError("usage_publication_mirror_unverified")
            }
            try await store.restoreUsagePublicationWriter(for: probe, mark: mark)
            try await store.replaceUsagePublicationOwnerMirror(mirror, for: probe)
            return mirror
        }
    }

    private func sendUsagePublication(_ header: UsagePublicationPlan.Header, index: Int,
                                      batch: [SyncMutation], mark: SyncStore.UsageSummaryReadMark) async throws {
        let key = header.key
        let scope = SyncScope(workspace: key.workspace, collection: SyncCollection.usageSummary, owner: key.device)
        let writer = try await store.head(scope, phase: .writer)
        let verified = try mark.summary[key.device].map { try SyncHead(SyncJSON.parse($0)) }
        try syncRequire(writer?.checkpoint == verified?.checkpoint, "usage_publication_writer_unverified")
        let run = UsageProjectorRunKey(workspace: key.workspace, device: key.device, claimDigest: key.claimDigest)
        let pending = try await makeCommit(SyncCollection.usageSummary,
            work: Self.plaintext(batch, reset: false, complete: true), authorizeUsageAuthority: .projector(run),
            projectionEnvelope: header.envelope(index: index), publicationMark: mark)
        try await store.saveUsagePublicationEnvelope(pending, key: key, mark: mark)
        try await send(pending, publicationMark: mark)
    }

    private func publicationEligibility(_ key: UsageProjectorRunKey,
        progress: UsagePublicationProgress?, current: Context,
        mark: SyncStore.UsageSummaryReadMark) async throws -> UsagePublicationEligibility {
        guard !usagePublicationSuspended else { return .suspended }
        guard let pin = current.pin, pin.forked == false,
              let device = pin.latest?.devices[key.device], device.active, device.kind == .full else { return .authorityLost }
        let previous = try await store.acceptedUsageSummary(workspace: key.workspace)
        if try await store.usageAdoptionRecoveryRequired(workspace: key.workspace, result: previous) {
            return .recoveryRequired
        }
        let alreadyAdopted = progress.map {
            ($0.run.phase == .manifestPending || $0.run.phase == .verifying) &&
                previous?.manifest.digest == $0.header.manifestDigest && previous?.manifest.claim == key.claimDigest
        } ?? false
        if progress?.run.invalidationReason != nil && !alreadyAdopted { return .invalidated }
        guard let controls = try await SyncViewer(engine: self).usageSummaryControls(pin: pin, mark: mark, previous: previous),
              try await store.withUsageEvidence({ store in
                  try store.usageSummaryReadMark() == mark &&
                      store.acceptedUsageSummary(workspace: key.workspace)?.manifest.digest == previous?.manifest.digest
              }),
              context?.pin?.latest?.hash == pin.latest?.hash else { return .waitingEvidence }
        if controls.authority.restartConflict { return .recoveryRequired }
        guard controls.authority.current?.digest == key.claimDigest else {
            return controls.authority.current == nil ? .waitingEvidence : .authorityLost
        }
        if alreadyAdopted { return .eligible }
        guard mark.summary[key.device] == mark.visibleSummary[key.device],
              !["incomplete", "conflict"].contains(mark.summaryStates[key.device] ?? "") else { return .waitingEvidence }
        guard let progress else { return .eligible }
        let (run, header) = (progress.run, progress.header)
        guard run.phase != .retired, run.phase != .adopted else { return .eligible }
        if header.evidence.pricingGeneration != nil,
           try controls.publicationConfigurationDigest() != header.evidence.configurationDigest { return .invalidated }
        if run.phase == .planned {
            guard let saved = try await store.usagePublicationOwnerMirror(for: header.key),
                  let mirror = try await store.verifiedUsagePublicationMirror(for: header.key, mark: mark) else {
                return .waitingEvidence
            }
            guard try saved.evidenceDigest() == header.mirrorDigest, mirror.records == saved.records else {
                return .invalidated
            }
        }
        let index = run.phase == .manifestPending || run.phase == .verifying ? header.batches.count : progress.receivedRecords
        switch try checkPublicationPrice(header) {
        case .invalid: return .invalidated
        case .waitingEvidence: return .waitingEvidence
        case .valid: break
        }
        let checker = try await publicationChecker(key: header.key, pin: pin, controls: controls, mark: mark, previous: previous)
        switch try checker.verdict(for: header.envelope(index: index), against: header) {
        case .valid: return .eligible
        case .invalid: return .invalidated
        case .waitingEvidence: return .waitingEvidence
        }
    }

    func usagePublicationReplayVerdict(_ link: SyncStore.PublicationEnvelope, current: Context,
                                       mark: SyncStore.UsageSummaryReadMark) async throws -> UsagePublicationReplayVerdict {
        let key = link.key
        let runKey = UsageProjectorRunKey(workspace: key.workspace, device: key.device, claimDigest: key.claimDigest)
        guard let progress = try await store.usagePublicationProgress(for: runKey),
              progress.run.plan == key, progress.run.invalidationReason == nil else { return .invalid }
        let (run, header) = (progress.run, progress.header)
        let index = link.operation == .manifest ? header.batches.count : progress.receivedRecords
        guard run.phase == (link.operation == .manifest ? .manifestPending : .writingRecords),
              link.projection.batchIndex == index else { return .invalid }
        guard let pin = current.pin else { return .waitingEvidence }
        let previous = try await store.acceptedUsageSummary(workspace: key.workspace)
        if link.operation == .manifest, previous?.manifest.digest == header.manifestDigest,
           previous?.manifest.claim == key.claimDigest {
            return .waitingEvidence
        }
        if try await store.usageAdoptionRecoveryRequired(workspace: key.workspace, result: previous) {
            return .waitingEvidence
        }
        guard let controls = try await SyncViewer(engine: self).usageSummaryControls(pin: pin, mark: mark, previous: previous),
              try await store.usageSummaryReadMark() == mark,
              context?.pin?.latest?.hash == pin.latest?.hash else { return .waitingEvidence }
        if header.evidence.pricingGeneration != nil,
           try controls.publicationConfigurationDigest() != header.evidence.configurationDigest { return .invalid }
        let price = try checkPublicationPrice(header)
        guard price == .valid else { return price }
        let checker = try await publicationChecker(key: key, pin: pin, controls: controls, mark: mark, previous: previous)
        return try checker.verdict(for: link.projection, against: header)
    }

    // D2 fixture targets have no pricing generation. After relaunch the host
    // must bind a live resolver before any automatic flush may replay D3.
    private func checkPublicationPrice(_ header: UsagePublicationPlan.Header) throws -> UsagePublicationReplayVerdict {
        guard header.evidence.pricingGeneration != nil else { return .valid }
        guard let current = try publicationPrice?() else { return .waitingEvidence }
        let manifest = try SyncUsageSummary.Manifest(SyncJSON.parse(header.manifest))
        return current.revision == manifest.pricingRevision && current.digest == manifest.pricingDigest ? .valid : .invalid
    }

    private func publicationChecker(key: UsagePublicationKey, pin: SyncRosterPin, controls: SyncViewer.UsageSummaryControls,
                                    mark: SyncStore.UsageSummaryReadMark,
                                    previous: SyncUsageSummary.PublishedResult?) async throws -> UsagePublicationReplayEvidence {
        let (stable, closed) = try await store.withUsageEvidence { store in
            try (store.usageSummaryReadMark() == mark &&
                 store.acceptedUsageSummary(workspace: key.workspace)?.manifest.digest == previous?.manifest.digest,
                 store.closedUsageGrants(workspace: key.workspace))
        }
        let roster = pin.latest
        let heads = try mark.visibleUsage.mapValues { try SyncHead(SyncJSON.parse($0)) }
        let missing = Set((roster?.devices.values.filter { device in
            guard !device.active, let last = device.last?[SyncCollection.usage] else { return false }
            return heads[device.id]?.checkpoint != last && !controls.unavailableUsageOwners.contains(device.id)
        } ?? []).map(\.id))
        let unsettled = Set(mark.usage.keys).union(mark.usageStates.keys).filter {
            mark.usage[$0] != mark.visibleUsage[$0] || ["incomplete", "conflict"].contains(mark.usageStates[$0] ?? "")
        }
        let handoffSourcesStable = controls.authority.validClaims.keys.allSatisfy { owner in
            controls.unavailableSummaryOwners.contains(owner) ||
                (mark.summary[owner] == mark.visibleSummary[owner] &&
                    !["incomplete", "conflict"].contains(mark.summaryStates[owner] ?? ""))
        }
        let handoffDigest = try controls.usagePublicationHandoffDigest(previous: previous)
        return UsagePublicationReplayEvidence(authority: controls.authority, previous: previous?.manifest,
            omittable: controls.omittable, heads: heads,
            missing: missing.union(mark.pendingUsageOwners).union(unsettled).subtracting(controls.unavailableUsageOwners),
            closed: closed, stable: stable && handoffSourcesStable, handoffDigest: handoffDigest, inputOwners: controls.inputOwners)
    }
}
#endif

extension UsagePublicationPlan.Header {
    func envelope(index: Int) -> SyncStore.UsageProjectionEnvelope {
        .init(planID: key.planID.uuidString.lowercased(), claimDigest: key.claimDigest,
              targetManifestDigest: manifestDigest, batchIndex: Int64(index),
              consentGenerations: evidence.consentGenerations, inputEvidence: .object(
                Dictionary(uniqueKeysWithValues: evidence.inputBases.map { (SyncJSONKey($0.key), .int($0.value)) })))
    }
}

/// D2's protocol evidence. D3 supplies live pricing and configuration evidence.
struct UsagePublicationReplayEvidence: UsagePublicationReplayChecking {
    let authority: SyncUsageSummary.Authority
    let previous: SyncUsageSummary.Manifest?
    let omittable: Set<String>
    let heads: [String: SyncHead]
    let missing: Set<String>
    let closed: Set<String>
    let stable: Bool
    let handoffDigest: String
    let inputOwners: [String: SyncUsageSummary.InputOwner]

    func verdict(for envelope: SyncStore.UsageProjectionEnvelope,
                 against plan: UsagePublicationPlan.Header) throws -> UsagePublicationReplayVerdict {
        guard envelope.planID == plan.key.planID.uuidString.lowercased(), envelope.claimDigest == plan.key.claimDigest,
              envelope.targetManifestDigest == plan.manifestDigest, envelope.consentGenerations == plan.evidence.consentGenerations,
              envelope.inputEvidence == plan.envelope(index: 0).inputEvidence,
              closed.isDisjoint(with: plan.evidence.consentGenerations.values) else { return .invalid }
        guard stable, !authority.restartConflict, let claim = authority.current else { return .waitingEvidence }
        guard claim.digest == plan.key.claimDigest, previous?.digest == plan.evidence.referenceManifestDigest,
              handoffDigest == plan.evidence.handoffDigest else { return .invalid }
        let manifest = try SyncUsageSummary.Manifest(SyncJSON.parse(plan.manifest))
        let relevant = Set(manifest.inputs.map(\.owner) + Array(plan.evidence.inputBases.keys) +
            (previous?.inputs ?? []).map(\.owner) + authority.checkpoints.values.flatMap {
                ($0.requiredInputs + $0.predecessorInputs).map(\.owner)
            })
        guard relevant.isDisjoint(with: missing) else { return .waitingEvidence }
        for input in manifest.inputs {
            guard let head = heads[input.owner] else {
                if omittable.contains(input.owner) { continue }
                return .waitingEvidence
            }
            guard head.number >= input.number, let base = plan.evidence.inputBases[input.owner] else { return .waitingEvidence }
            if head.number == input.number && head.checkpoint.hash != input.hash { return .invalid }
            if head.base != base {
                guard head.complete else { return .waitingEvidence }
                if head.count != 0 { return .invalid }
                // An empty reset (like a roster-only change) must use the
                // latest visible input-owner evidence and the reader's A8.
            }
        }
        switch SyncUsageSummary.manifestInputAcceptance(manifest, owner: plan.key.device, authority: authority,
            previousInputs: previous?.inputs ?? [], omittable: omittable, revokedInputsPending: false,
            usageOwners: inputOwners) {
        case .accepted: return .valid
        case .awaitingFloor: return .waitingEvidence
        default: return .invalid
        }
    }
}

#if DEBUG
extension SyncViewer.UsageSummaryControls {
    package func publicationConfigurationDigest() throws -> String {
        try Self.handoffDigest(revisions.map(\.digest).sorted())
    }
}
#endif

import Foundation

extension UsageProjectorRunKey {
    var seedKey: String { "usage_seed/\(workspace)/\(device)/\(claimDigest)" }
}

extension DeviceSyncEngine {
    /// Bounded publication pump. A call may finish one publication, never
    /// implicitly start the next. A bounded caller can simulate process loss.
    func publishUsage(_ key: UsageProjectorRunKey, now: Int64, steps: Int = 256,
                           refresh: Bool = false,
                           resume: UsagePublicationStorageStop? = nil) async throws
        -> UsagePublicationAction {
        guard legacyUsageEnabled, context?.workspace == key.workspace, context?.device == key.device else { return .suspend }
        publicationPrice = { try UsageAuthorityPricing.current() }
        var start = refresh
        var requestedResume = resume
        var last = UsagePublicationAction.idle
        for _ in 0..<max(0, steps) {
            try Task.checkCancellation()
            let action: UsagePublicationAction
            do { action = try await stepUsagePublication(key) }
            catch SyncRelayError.storagePressure {
                guard try await store.usagePublicationStorageStop(for: .init(run: key)) != nil else {
                    throw SyncRelayError.storagePressure
                }
                return .waitForStorageResume
            }
            last = action
            switch action {
            case .createPlan, .reclaimAdopted, .reconcileRetired:
                guard action == .createPlan || start else { return action }
                try await store.reclaimFinishedUsagePublications(for: .init(run: key))
                let mirror = try await rebuildUsagePublicationOwnerMirror(key)
                if let writer = try await prepareProjection(key, now: now, mirror: mirror) {
                    let plan = try await prepareUsageDecision(.writerRoot(writer: writer), now: now)
                    _ = try await commitUsageDecision(plan)
                } else {
                    start = false
                }
            case .verifyAdoption:
                guard let read = try await SyncViewer(engine: self).usageSummary(),
                      let progress = try await store.usagePublicationProgress(for: key) else { return .waitForEvidence }
                guard read.status == .current, read.accepted?.manifest.digest == progress.header.manifestDigest else {
                    return read.status == .recoveryRequired || read.status == .authorityConflict ? .recover : .waitForEvidence
                }
                var next = progress.run
                next.phase = .adopted
                try await store.saveUsagePublicationRun(next, replacing: progress.run)
                try await store.setMetadata(key.seedKey, nil)
                return .reclaimAdopted
            case .waitForStorageResume:
                guard let stop = requestedResume, let progress = try await store.usagePublicationProgress(for: key),
                      progress.run.storageStop == stop else { return action }
                requestedResume = nil
                var next = progress.run
                next.storageStop = nil
                try await store.saveUsagePublicationRun(next, replacing: progress.run, explicitlyResumingStorage: true)
            case .prepareRecords, .advanceConfirmed, .writeRecords, .verifyTargetAndWriteManifest,
                 .settleAndMayRetry, .deferToOwnerMayRetry: continue
            default: return action
            }
        }
        return last
    }

    private func prepareProjection(_ key: UsageProjectorRunKey, now: Int64,
                                   mirror: UsagePublicationOwnerMirror) async throws -> String? {
        _ = try await indexVisibleUsage(identityBatch: nil, floors: [:], now: Date(timeIntervalSince1970: Double(now)),
                                        prepareAuthority: true)
        let price = try UsageAuthorityPricing.snapshot()
        let snapshot = try await usageAuthoritySnapshot(now: now, pricing: price.pricing)
        do {
            let result = try await project(snapshot, key: key, now: now, mirror: mirror, price: price)
            await snapshot.close()
            return result
        } catch {
            await snapshot.close()
            throw error
        }
    }

    private func project(_ snapshot: UsageAuthoritySnapshot, key: UsageProjectorRunKey, now: Int64,
                         mirror: UsagePublicationOwnerMirror,
                         price: (pricing: UsageSummaryInput.Pricing, generation: UInt64, table: PricingDataSet)) async throws -> String? {
        var input = try await snapshot.streamingInput()
        guard let claim = snapshot.controls.authority.current, claim.digest == key.claimDigest,
              claim.publisher == key.device else { throw SyncProtocolError("usage_publication_changed") }
        let previous = snapshot.lastAccepted
        let inherited = previous?.manifest.claim != claim.digest
        // Routine refresh uses the current table. The first publication
        // of a new term still requires its evidence-bound claim seed.
        var source = previous
        if inherited {
            guard let seed = try await store.metadata(key.seedKey),
                  seed["revision"]?.text == price.pricing.revision, seed["price"]?.text == price.pricing.digest else {
                throw SyncProtocolError("usage_publication_confirmation_required")
            }
            source = try seed["predecessor"].flatMap { $0 == .null ? nil : try SyncUsageSummary.PublishedResult($0) }
            try syncRequire(source?.manifest.digest == claim.predecessorManifest, "usage_publication_inheritance")
        }
        if let source {
            input.reference.days = try source.days.map(SyncUsageSummary.day)
            input.reference.states = try source.states.map(SyncUsageSummary.state)
            input.reference.unrecoverableThrough = source.manifest.payload["unrecoverable_through"]?.text
            input.reference.inherited = inherited
            if !inherited, let progress = try await store.usagePublicationProgress(for: key),
               let saved = try await store.referenceFingerprints(for: progress.run.plan, manifest: source.manifest.digest) {
                input.reference.fingerprints = saved.fingerprints
                input.reference.scopeSnapshots = saved.scopeSnapshots
            }
        }
        input.term = .init(startedAt: claim.createdAt, inheritanceVerified: source != nil || claim.reason == "initial")
        try Task.checkCancellation()
        let output = try PricingResolver.$authorityProjectionTable.withValue(price.table) {
            try UsageProjection.calculate(input, stream: snapshot.facts.selectionStream())
        }
        try Task.checkCancellation()
        if source?.manifest.pricingDigest != price.pricing.digest {
            let base = await store.databaseURL.deletingLastPathComponent().deletingLastPathComponent()
            try UsageAuthorityPriceHistory.remember(price.table, identity: price.pricing,
                                                    at: VibeBarLocalStore.usageAuthorityPriceHistory(in: base))
        }
        if let draft = output.writerRevisionDrafts.first { return draft.subject }
        let plan = try snapshot.projectionPlan(key, output: output, mirror: mirror, now: now,
                                               pricing: price.pricing, generation: price.generation)
        try syncRequire(legacyUsageEnabled && context?.workspace == key.workspace && context?.device == key.device,
                        "usage_publication_changed")
        let mark = try await store.usageSummaryReadMark(includeDevice: true)
        guard mark.matchesUsageControls(snapshot.mark), let roster = context?.pin?.latest,
              try await store.usageAuthorityLocalEvidence(roster: roster, mark: mark) == snapshot.localEvidence,
              try UsageAuthorityPricing.snapshot().generation == price.generation else {
            throw SyncProtocolError("usage_publication_changed")
        }
        try await store.installUsagePublicationPlan(plan, fingerprints: .init(targetManifestDigest: plan.manifestDigest,
            fingerprints: output.fingerprints, scopeSnapshots: output.scopeSnapshots))
        return nil
    }
}

extension UsageAuthoritySnapshot {
    func projectionPlan(_ key: UsageProjectorRunKey, output: UsageProjectionResult,
                        mirror: UsagePublicationOwnerMirror, now: Int64, pricing: UsageSummaryInput.Pricing,
                        generation: UInt64) throws -> UsagePublicationPlan {
        func heads(_ entries: [SyncUsageSummary.InputHead]) -> SyncJSON {
            .array(entries.map { .object(["owner": .string($0.owner), "head": .int($0.number),
                "head_hash": .string($0.hash), "observed_through": $0.observedThrough.map(SyncJSON.int) ?? .null]) })
        }
        let manifest: SyncJSON = .object([
            "schema": .int(1), "id": .string("manifest"), "kind": .string("usage_summary_manifest"),
            "authority_claim": .string(key.claimDigest), "projection_version": .int(UsageProjection.projectionVersion),
            "pricing_revision": .string(pricing.revision), "pricing_digest": .string(pricing.digest),
            "inputs": heads(inputs), "generated_at": .int(now),
            "unrecoverable_through": output.unrecoverableThrough.map(SyncJSON.string) ?? .null,
            "day_count": .int(Int64(output.dayCount)), "state_count": .int(Int64(output.stateCount)),
            "summary_digest": .string(output.summaryDigest)
        ])
        var bases: [String: Int64] = [:]
        for head in inputs {
            guard let data = mark.visibleUsage[head.owner] else { throw UsageAuthoritySnapshotError.changing }
            bases[head.owner] = try SyncHead(SyncJSON.parse(data)).base
        }
        var grants: [String: String] = [:]
        for state in output.states where state.history != "withdrawn" { grants[state.subject] = state.grant }
        let floor = controls.authority.chain.flatMap { controls.authority.checkpoints[$0.digest]?.requiredInputs ?? [] }
        try syncRequire(SyncUsageSummary.dominates(inputs, floor: floor, omittable: controls.omittable),
                        "usage_publication_below_floor")
        let evidence = try UsagePublicationEvidence(createdAt: now, snapshotNow: now, inputBases: bases,
            requiredFloorDigest: SyncCrypto.b64(SyncCrypto.sha(heads(floor).encoded())),
            referenceManifestDigest: lastAccepted?.manifest.digest,
            configurationDigest: controls.publicationConfigurationDigest(),
            consentGenerations: grants, handoffDigest: controls.usagePublicationHandoffDigest(previous: lastAccepted),
            pricingGeneration: generation, priceConfirmationReference: key.claimDigest)
        return try .init(key: .init(run: key), evidence: evidence, manifest: manifest, days: output.days.map(\.payload),
                         states: output.states.map(\.payload), mirror: mirror)
    }
}

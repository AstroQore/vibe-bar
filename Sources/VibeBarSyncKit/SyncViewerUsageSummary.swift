import Foundation

extension SyncUsageSummary {
    public struct PublishedResult: Sendable {
        public let owner: String
        public let manifest: Manifest
        public let days: [SyncJSON]
        public let states: [SyncJSON]

        init(owner: String, manifest: Manifest, days: [SyncJSON], states: [SyncJSON]) {
            self.owner = owner
            self.manifest = manifest
            self.days = days
            self.states = states
        }

        package init(_ payload: SyncJSON) throws {
            let f = Fields(payload)
            owner = try f.text("owner", uuid)
            manifest = try Manifest(f.required("manifest"))
            days = try f.checked("days", { $0.items })
            states = try f.checked("states", { $0.items })
            try syncRequire(manifest.dayCount == days.count && manifest.stateCount == states.count &&
                            summaryDigest(days: days, states: states) == manifest.summaryDigest, "usage_summary_cache")
        }

        package var payload: SyncJSON {
            .object(["owner": .string(owner), "manifest": manifest.payload, "days": .array(days), "states": .array(states)])
        }
    }

    public struct ReadResult: Sendable {
        public enum Status: Equatable, Sendable {
            case current, waiting, updating, stale, behind, unsupportedVersion, stopped, authorityConflict
            case waitingForEvidence, recoveryRequired
        }

        public let status: Status
        public let accepted: PublishedResult?
        public let authority: Claim?
        public let subjects: SubjectSelection?
        public let droppedOwners: Set<String>
        public let handoffs: [String: UsageSummaryInput.HandoffRecord]
        public struct MissingEvidence: Equatable, Sendable {
            public let owner: String
            public let collection: String
        }
        public package(set) var missingEvidence: [MissingEvidence] = []
        // The exact inputs used to resolve subjects, including local
        // withdrawals which can change without a new signed head.
        package struct Authorization: Sendable {
            package let mark: SyncStore.UsageSummaryReadMark
            package let closed: Set<String>

            package init(mark: SyncStore.UsageSummaryReadMark, closed: Set<String>) {
                self.mark = mark
                self.closed = closed
            }

            package func matches(_ current: SyncStore.UsageSummaryReadMark, grants: Set<String>) -> Bool {
                closed == grants && mark.matchesUsageAuthority(current) &&
                    mark.device == current.device && mark.visibleDevice == current.visibleDevice
            }
        }
        package var authorization: Authorization? = nil
        package var verifiedInputGap = false
    }
}

extension SyncViewer {
    private struct SummaryScan {
        let mark: SyncStore.UsageSummaryReadMark
        let authority: SyncUsageSummary.Authority
        let subjects: SyncUsageSummary.SubjectSelection
        let candidate: SyncUsageSummary.PublishedResult?
        let omittable: Set<String>
        let inputOwners: [String: SyncUsageSummary.InputOwner]
        let handoffs: [String: UsageSummaryInput.HandoffRecord]
        let writerMarkers: [String: String]
        let closed: Set<String>
    }

    /// Restores the adopted result from local storage before starting the
    /// sync engine. The host decides when the statistics feature is enabled.
    public func lastAcceptedUsageSummary() async throws -> SyncUsageSummary.PublishedResult? {
        guard !(await engine.isDisabled()) else { return nil }
        return try await engine.store.lastAcceptedUsageSummary()
    }

    /// An explicit, local read. The host can call this after it enables
    /// unified statistics. Reading neither registers collections nor sends
    /// anything to the Relay.
    public func usageSummary() async throws -> SyncUsageSummary.ReadResult? {
        guard await engine.readsSharedUsage else { return nil }
        return try await readUsageSummary(afterScan: {})
    }

    #if DEBUG
    package func debugUsageSummary(afterScan: @Sendable () async throws -> Void = {}) async throws -> SyncUsageSummary.ReadResult? {
        try await readUsageSummary(afterScan: afterScan)
    }
    #endif

    private func readUsageSummary(afterScan: () async throws -> Void) async throws -> SyncUsageSummary.ReadResult? {
        guard !(await engine.isDisabled()),
              let context = await engine.context, let pin = context.pin,
              pin.latest?.devices[context.device]?.reads(SyncCollection.usageSummary) == true else { return nil }
        let store = engine.store
        let workspace = context.workspace
        let previous = try await store.acceptedUsageSummary(workspace: workspace)
        if try await store.usageAdoptionRecoveryRequired(workspace: workspace, result: previous) {
            return .init(status: .recoveryRequired, accepted: nil, authority: nil, subjects: nil, droppedOwners: [], handoffs: [:])
        }
        let pinned = try await store.usageAdoptionPins(workspace: workspace)
        let closed = try await store.closedUsageGrants(workspace: workspace)
        let scan = try await Self.consistent(mark: {
            guard !(await self.engine.isDisabled()) else { return nil as SyncStore.UsageSummaryReadMark? }
            return try await store.usageSummaryReadMark(includeDevice: true)
        }, scan: {
            let scan = try await self.scanUsageSummary(pin: pin, previous: previous)
            try await afterScan()
            return scan
        })
        guard !(await engine.isDisabled()), let latest = await engine.context,
              latest.workspace == workspace else { return nil }
        // A result from the last permitted rescan is displayable only as
        // pending. Advancing the watermark requires a stable scan.
        guard let scan, latest.pin?.latest?.hash == pin.latest?.hash,
              try await store.usageSummaryReadMark(includeDevice: true) == scan.mark else {
            let accepted = try await store.acceptedUsageSummary(workspace: workspace)
            return .init(status: accepted == nil ? .waiting : .updating, accepted: accepted,
                         authority: nil, subjects: nil, droppedOwners: [], handoffs: [:])
        }
        let owner = scan.authority.current
        var status: SyncUsageSummary.ReadResult.Status = previous == nil ? .waiting : .updating
        var accepted = previous
        var dropped = Set<String>()
        let authorization = SyncUsageSummary.ReadResult.Authorization(mark: scan.mark, closed: scan.closed)
        if scan.authority.restartConflict {
            return .init(status: .authorityConflict, accepted: previous, authority: nil, subjects: scan.subjects,
                         droppedOwners: [], handoffs: scan.handoffs, authorization: authorization)
        }
        if let roster = pin.latest {
            let related = Set((scan.candidate?.manifest.inputs ?? []).map(\.owner) +
                (previous?.manifest.inputs ?? []).map(\.owner) + scan.authority.chain.flatMap {
                    guard let checkpoint = scan.authority.checkpoints[$0.digest] else { return [String]() }
                    return (checkpoint.requiredInputs + checkpoint.predecessorInputs).map(\.owner)
                })
            var missing: [SyncUsageSummary.ReadResult.MissingEvidence] = []
            for device in roster.devices.values.sorted(by: { $0.id < $1.id }) where !device.active {
                let collections = (related.contains(device.id) ? [SyncCollection.usage] : []) +
                    (device.kind == .full ? [SyncCollection.usageSummary] : [])
                for collection in collections {
                    guard let last = device.last?[collection] else { continue }
                    let heads = collection == SyncCollection.usage ? scan.mark.usage : scan.mark.summary
                    let verified = try heads[device.id].map { try SyncHead(SyncJSON.parse($0)) }
                    if verified?.checkpoint != last {
                        missing.append(.init(owner: device.id, collection: collection))
                    }
                }
            }
            for claim in scan.authority.chain where claim.reason == "takeover" || claim.predecessorManifest != nil {
                if scan.authority.checkpoints[claim.digest] == nil {
                    let evidence = SyncUsageSummary.ReadResult.MissingEvidence(owner: claim.publisher, collection: SyncCollection.usageSummary)
                    if !missing.contains(evidence) { missing.append(evidence) }
                }
            }
            if !missing.isEmpty {
                guard let exhausted = try await store.usageSummaryDrainExhausted(roster: roster, mark: scan.mark, includeDevice: true) else { return nil }
                return .init(status: exhausted ? .recoveryRequired : .waitingForEvidence,
                             accepted: previous, authority: nil, subjects: scan.subjects,
                             droppedOwners: [], handoffs: scan.handoffs, missingEvidence: missing, authorization: authorization)
            }
        }
        var verifiedInputGap = false
        if let candidate = scan.candidate {
            switch SyncUsageSummary.acceptance(candidate.manifest, owner: candidate.owner, authority: scan.authority,
                                              days: candidate.days, states: candidate.states, previousInputs: previous?.manifest.inputs ?? [],
                                              omittable: scan.omittable, usageOwners: scan.inputOwners) {
            case .accepted:
                if let continuity = try Self.continuityPins(candidate: candidate, previous: previous, pinned: pinned,
                                                           selection: scan.subjects, handoffs: scan.handoffs, closed: closed, writerMarkers: scan.writerMarkers) {
                    if candidate.manifest.digest == previous?.manifest.digest && candidate.owner == previous?.owner &&
                        continuity.map(\.wire) == pinned.map(\.wire) {
                        if try await store.matchesUsageAdoption(mark: scan.mark, workspace: workspace,
                            previous: previous?.manifest.digest, priorPins: pinned.map(\.wire), closedGrants: closed) {
                            status = .current
                        }
                    } else if try await store.acceptUsageSummary(candidate, mark: scan.mark, workspace: workspace,
                            previous: previous?.manifest.digest, continuity: continuity, priorPins: pinned.map(\.wire),
                            closedGrants: closed) {
                        accepted = candidate
                        status = .current
                    } else {
                        accepted = try await store.acceptedUsageSummary(workspace: workspace)
                    }
                }
                if case .current = status {
                    dropped = Set(previous?.manifest.inputs.map(\.owner) ?? []).subtracting(candidate.manifest.inputs.map(\.owner))
                }
            case .missingInputOwner:
                status = .behind
                // The old accepted manifest can predate a peer's first
                // visible usage. No grace for an unknown or revoked input.
                let included = Set(candidate.manifest.inputs.map(\.owner))
                let missing = scan.inputOwners.filter { $0.value.isInput && !included.contains($0.key) }
                verifiedInputGap = previous?.manifest.digest == candidate.manifest.digest &&
                    !missing.isEmpty && missing.allSatisfy { owner, input in
                        !input.revoked && input.verified && input.complete &&
                            scan.mark.visibleUsage[owner] != nil &&
                            scan.mark.visibleUsage[owner] == scan.mark.usage[owner] &&
                            scan.mark.usageStates[owner] == "current"
                    }
            case .watermark, .checkpointFloor, .awaitingFloor, .inputHashConflict: status = .behind
            case .unsupportedVersion: status = .unsupportedVersion
            case .wrongAuthority, .resultMismatch: break
            }
        }
        let connected = await engine.connectedTime
        switch status {
        case .waiting, .updating:
            if let owner, let head = scan.mark.summary[owner.publisher] {
                if let mismatch = usageSummaryMismatch, mismatch.workspace == workspace, mismatch.head == head {
                    if connected - mismatch.since >= .seconds(1200) { status = .stale }
                } else {
                    usageSummaryMismatch = (workspace, head, connected)
                }
            } else {
                usageSummaryMismatch = nil
            }
        default: usageSummaryMismatch = nil
        }
        if let owner, pin.latest?.devices[owner.publisher]?.active == false, accepted != nil { status = .stopped }
        return .init(status: status, accepted: accepted, authority: owner, subjects: scan.subjects, droppedOwners: dropped, handoffs: scan.handoffs, authorization: authorization, verifiedInputGap: verifiedInputGap)
    }

    private static func continuityPins(candidate: SyncUsageSummary.PublishedResult, previous: SyncUsageSummary.PublishedResult?,
        pinned: [SyncUsageSummary.AdoptionPin], selection: SyncUsageSummary.SubjectSelection,
        handoffs: [String: UsageSummaryInput.HandoffRecord], closed: Set<String>, writerMarkers: [String: String]) throws -> [SyncUsageSummary.AdoptionPin]? {
        var roots: [String: String] = [:]
        var ancestors: [String: Set<String>] = [:]
        for (digest, initial) in selection.valid {
            var revision = initial
            var path = Set<String>()
            while let parent = revision.previous, let next = selection.valid[parent] {
                path.insert(parent)
                revision = next
            }
            if revision.revision == 1 { roots[digest] = revision.digest }
            ancestors[digest] = path
        }
        let prior: [SyncUsageSummary.AdoptionPin]
        if pinned.isEmpty {
            prior = try (previous?.states ?? []).map { try SyncUsageSummary.state($0) }.compactMap {
                guard let revision = $0.revision else { return nil }
                return .init(state: $0, root: roots[revision.digest], name: selection.valid[revision.digest]?.name)
            }
        } else {
            prior = pinned
        }
        let states = try candidate.states.map { try SyncUsageSummary.state($0) }
        var moved: [String: Set<String>] = [:]
        for pin in prior {
            let state = pin.state
            guard let via = state.legacyVia, let next = states.first(where: { $0.subject == state.subject }) else { continue }
            // A marker can explain moving an unbound writer out of the
            // paused state. It does not invalidate a retained writer.
            for writer in state.writers where !next.writers.contains(writer) &&
                !state.bindings.contains(where: { $0.writer == writer && $0.binding == "bind" }) {
                if let marker = writerMarkers[writer], marker != via {
                    moved[state.subject, default: []].insert(writer)
                }
            }
        }
        return SyncUsageSummary.continuePins(prior, states: states, roots: roots, ancestors: ancestors,
            grants: selection.grants, closed: closed, validResolutions: handoffs, movedWriters: moved,
            names: selection.valid.mapValues(\.name), payloads: candidate.states)
    }

    private func scanUsageSummary(pin: SyncRosterPin, previous: SyncUsageSummary.PublishedResult?) async throws -> SummaryScan? {
        guard let roster = pin.latest else { return nil }
        let mark = try await engine.store.usageSummaryReadMark(includeDevice: true)
        guard mark.roster == (try roster.wire.encoded()) else { return nil }
        guard let controls = try await usageSummaryControls(pin: pin, mark: mark, previous: previous) else { return nil }
        let authority = controls.authority
        let revisions = controls.revisions
        let handoffs = controls.handoffs
        let devices = roster.devices.values.compactMap { entry -> UsageSummaryInput.Device? in
            guard entry.kind == .full || entry.isWriter else { return nil }
            return .init(id: entry.id, kind: entry.kind == .full ? .full : .writer, revoked: !entry.active)
        }
        var input = UsageSummaryInput(now: 0, pricing: .init(revision: "", digest: ""), devices: devices,
            subjects: revisions, handoffs: handoffs, validClaims: authority.validClaims,
            reference: .init(states: previous?.states.compactMap { try? SyncUsageSummary.state($0) } ?? []),
            unavailableSummaryOwners: controls.unavailableSummaryOwners)
        input.consents = controls.consents
        input.bindingReceipts = controls.bindingReceipts
        guard let evidenced = try await engine.store.resolveUsageConsent(input, workspace: roster.workspace, mark: mark, includeDevice: true) else { return nil }
        let subjects = SyncUsageSummary.selectSubjects(evidenced)
        let candidate: SyncUsageSummary.PublishedResult?
        do { candidate = try await usageSummaryCandidate(authority: authority) }
        catch let error as SyncProtocolError where error.code == "usage_summary_scan_changed" { return nil }
        var writerMarkers: [String: String] = [:]
        for entry in roster.devices.values where entry.active && entry.isWriter {
            guard let visible = mark.visibleDevice[entry.id], visible == mark.device[entry.id],
                  let payload = try await engine.store.visible(owner: entry.id, collection: SyncCollection.device, limit: 1).first,
                  let via = payload["replaces"]?["via"]?.text, UsageSummaryInput.isUUID(via),
                  let hour = payload["replaces"]?["hour"]?.text, UsageSummaryInput.hourValue(hour) != nil else { continue }
            writerMarkers[entry.id] = via
        }
        return SummaryScan(mark: mark, authority: authority, subjects: subjects, candidate: candidate, omittable: controls.omittable,
                           inputOwners: controls.inputOwners,
                           handoffs: SyncUsageSummary.validHandoffs(input), writerMarkers: writerMarkers, closed: evidenced.closedGrants)
    }

    /// The current authority's visible result, before applying a reader's A7
    /// watermark. Claim preparation supplies the same read transaction as its controls.
    package func usageSummaryCandidate(authority: SyncUsageSummary.Authority,
                                       connection: SyncUsageReadConnection? = nil) async throws -> SyncUsageSummary.PublishedResult? {
        guard let owner = authority.current?.publisher else { return nil }
        var manifests: [SyncUsageSummary.Manifest] = []
        var days: [SyncJSON] = []
        var states: [SyncJSON] = []
        let kinds: [SyncUsageSummary.Kind] = [.manifest, .day, .state]
        func consume(_ owner: String, _ payload: SyncJSON) {
            switch payload["kind"]?.text {
            case SyncUsageSummary.Kind.manifest.rawValue:
                if let manifest = try? SyncUsageSummary.Manifest(payload) { manifests.append(manifest) }
            case SyncUsageSummary.Kind.day.rawValue: days.append(payload)
            case SyncUsageSummary.Kind.state.rawValue: states.append(payload)
            default: break
            }
        }
        if let connection {
            let names = kinds.map(\.rawValue)
            _ = try await Self.readPages(owners: [owner], kinds: names, pageSize: 32, fetch: { owner, cursor, limit in
                try connection.read {
                    try SyncStore.visiblePage($0, owner: owner, collection: SyncCollection.usageSummary, kinds: names,
                        maximumPayloadBytes: SyncCollection.usageDayPayloadLimit, after: cursor, limit: limit)
                }
            }, consume: consume)
        } else {
            guard try await summaryPages([owner], kinds: kinds, consume: consume) else {
                throw SyncProtocolError("usage_summary_scan_changed")
            }
        }
        guard manifests.count == 1, let manifest = manifests.first else { return nil }
        return .init(owner: owner, manifest: manifest,
            days: days.sorted { SyncUsageSummary.less($0["id"]?.text ?? "", $1["id"]?.text ?? "") },
            states: states.sorted { SyncUsageSummary.less($0["id"]?.text ?? "", $1["id"]?.text ?? "") })
    }

    package struct UsageSummaryControls: Sendable {
        package let authority: SyncUsageSummary.Authority
        package let bindingReceipts: [SyncUsageSummary.BindingReceipt]
        package let consents: [SyncUsageSummary.Consent]
        package let claims: [SyncUsageSummary.Claim]
        package let checkpoints: [String: [SyncUsageSummary.Checkpoint]]
        package let revisions: [UsageSummaryInput.SubjectRevision]
        package let handoffs: [UsageSummaryInput.HandoffRecord]
        package let unavailableSummaryOwners: Set<String>
        package let unavailableUsageOwners: Set<String>
        package let omittable: Set<String>
        package let inputOwners: [String: SyncUsageSummary.InputOwner]
        package let usageOwners: [String]

        /// The planner and replay checker use the same validated decision set.
        package func usagePublicationHandoffDigest(previous: SyncUsageSummary.PublishedResult?) throws -> String {
            var input = UsageSummaryInput(now: 0, pricing: .init(revision: "", digest: ""), handoffs: handoffs,
                validClaims: authority.validClaims,
                reference: .init(states: try previous?.states.map(SyncUsageSummary.state) ?? []),
                unavailableSummaryOwners: unavailableSummaryOwners)
            input.bindingReceipts = bindingReceipts
            return try Self.handoffDigest(SyncUsageSummary.validHandoffs(input).keys.sorted())
        }

        static func handoffDigest(_ decisions: [String]) throws -> String {
            try SyncCrypto.b64(SyncCrypto.sha(SyncJSON.array(decisions.map(SyncJSON.string)).encoded()))
        }

    }

    package func usageSummaryControls(pin: SyncRosterPin, mark: SyncStore.UsageSummaryReadMark,
                                      previous: SyncUsageSummary.PublishedResult?,
                                      connection: SyncUsageReadConnection? = nil) async throws -> UsageSummaryControls? {
        guard let roster = pin.latest, try roster.wire.encoded() == mark.roster else { return nil }
        func page(_ owner: String, _ collection: String, _ kinds: [String], _ maximum: Int,
                  _ cursor: SyncStore.VisibleCursor?, _ limit: Int) async throws -> SyncStore.VisiblePage? {
            if let connection {
                return try connection.read {
                    try SyncStore.visiblePage($0, owner: owner, collection: collection, kinds: kinds,
                                              maximumPayloadBytes: maximum, after: cursor, limit: limit)
                }
            }
            return try await engine.visibleRecordPage(owner: owner, collection: collection, kinds: kinds,
                                                       maximumPayloadBytes: maximum, after: cursor, limit: limit)
        }
        func controlsPages(_ owners: [String], kinds: [SyncUsageSummary.Kind],
                           consume: (String, SyncJSON, Int64) -> Void) async throws -> Bool {
            let names = kinds.map(\.rawValue)
            return try await Self.readPages(owners: owners, kinds: names, pageSize: 32, fetch: { owner, cursor, limit in
                try await page(owner, SyncCollection.usageSummary, names,
                               SyncCollection.usageDayPayloadLimit, cursor, limit)
            }, consume: consume)
        }
        let summaryOwners = try eligibleOwners(roster, collection: SyncCollection.usageSummary, heads: mark.summary, visible: mark.visibleSummary)
        let usageOwners = try eligibleOwners(roster, collection: SyncCollection.usage, heads: mark.usage, visible: mark.visibleUsage)
        var omittable = usageOwners.unavailable
        let contributionKinds = ["usage_hour", SyncCostAuthority.kind, SyncCostAuthority.coverageKind,
                                 SyncTokenAuthority.kind, SyncTokenAuthority.coverageKind] + SyncUsageSummary.legacyKinds.sorted()
        for owner in usageOwners.readable where roster.devices[owner]?.active == false {
            let head = try mark.visibleUsage[owner].map { try SyncHead(SyncJSON.parse($0)) }
            // A revoked empty stream is exempt only once its last state was
            // verified (or the roster recorded no head at all).
            if head == nil {
                omittable.insert(owner)
                continue
            }
            var cursor: SyncStore.VisibleCursor?
            var contributes = false
            repeat {
                try Task.checkCancellation()
                guard let page = try await page(owner, SyncCollection.usage, contributionKinds, SyncRecord.inflatedLimit, cursor, 1)
                else { return nil }
                contributes = !page.payloads.isEmpty
                cursor = page.next
            } while !contributes && cursor != nil
            if !contributes { omittable.insert(owner) }
        }
        let readableUsage = Set(usageOwners.readable)
        let inputOwners = roster.devices.mapValues { owner in
            let unavailable = usageOwners.unavailable.contains(owner.id)
            let visible = readableUsage.contains(owner.id) && mark.visibleUsage[owner.id] != nil
            let emptyRevoked = !owner.active && owner.last?[SyncCollection.usage] == nil
            return SyncUsageSummary.InputOwner(revoked: !owner.active,
                verified: unavailable || visible || emptyRevoked, complete: !unavailable,
                contributes: !omittable.contains(owner.id))
        }
        var claims: [SyncUsageSummary.Claim] = []
        var claimHeads: [String: [String: Int64]] = [:]
        var checkpoints: [String: [SyncUsageSummary.Checkpoint]] = [:]
        var revisions: [UsageSummaryInput.SubjectRevision] = []
        var consents: [SyncUsageSummary.Consent] = []
        var receipts: [SyncUsageSummary.BindingReceipt] = []
        guard try await controlsPages(summaryOwners.readable, kinds: [.authority, .checkpoint, .subject, .consent, .binding], consume: { owner, payload, head in
            switch payload["kind"]?.text {
            case SyncUsageSummary.Kind.authority.rawValue:
                if let claim = try? SyncUsageSummary.Claim(payload, owner: owner) {
                    claims.append(claim)
                    claimHeads[owner, default: [:]][claim.digest] = head
                }
            case SyncUsageSummary.Kind.checkpoint.rawValue:
                if let checkpoint = try? SyncUsageSummary.Checkpoint(payload) { checkpoints[owner, default: []].append(checkpoint) }
            case SyncUsageSummary.Kind.binding.rawValue:
                if let receipt = try? SyncUsageSummary.BindingReceipt(payload, owner: owner) { receipts.append(receipt) }
            case SyncUsageSummary.Kind.consent.rawValue:
                if var consent = try? SyncUsageSummary.Consent(payload, owner: owner) {
                    if consent.action == "withdraw" { consent.streamHead = head }
                    consents.append(consent)
                }
            case SyncUsageSummary.Kind.subject.rawValue:
                if var revision = UsageSummaryInput.subjectRevision(payload, owner: owner) {
                    revision.streamHead = head
                    revisions.append(revision)
                }
            default: break
            }
        }) else { return nil }
        let predecessorDigests = Set(claims.compactMap(\.predecessorManifest))
        var predecessors = previous.map { [$0.manifest] } ?? []
        let parentDigests = Set(claims.compactMap(\.previous))
        let parentOwners = Set(claims.filter { parentDigests.contains($0.digest) }.map(\.publisher))
        // A restart can refer to any previously accepted authority.
        let predecessorOwners = claims.contains { $0.reason == "restart" && $0.predecessorManifest != nil }
            ? summaryOwners.readable : Array(parentOwners)
        if !predecessorDigests.isEmpty {
            guard try await controlsPages(predecessorOwners, kinds: [.manifest], consume: { _, payload, _ in
                if let manifest = try? SyncUsageSummary.Manifest(payload), predecessorDigests.contains(manifest.digest) {
                    predecessors.append(manifest)
                }
            }) else { return nil }
        }
        let unreadCheckpoints = Set(claims.filter {
            let state = mark.summaryStates[$0.publisher]
            return state == "incomplete" || state == "conflict" ||
                mark.summary[$0.publisher] != mark.visibleSummary[$0.publisher]
        }.map(\.digest))
        var verifiedRestartHistory = Set<String>()
        if claims.contains(where: { $0.reason == "restart" }) {
            for root in claims where root.epoch == 1 && root.reason != "restart" {
                let rootAuthority = SyncUsageSummary.Authority(chain: [root], validClaims: [:], checkpoints: [:], orphaned: [])
                let candidate: SyncUsageSummary.PublishedResult?
                if previous?.manifest.claim == root.digest && previous?.owner == root.publisher {
                    candidate = previous
                } else {
                    do { candidate = try await usageSummaryCandidate(authority: rootAuthority, connection: connection) }
                    catch let error as SyncProtocolError where error.code == "usage_summary_scan_changed" { return nil }
                }
                if let candidate, SyncUsageSummary.acceptance(candidate.manifest, owner: candidate.owner,
                    authority: rootAuthority, days: candidate.days, states: candidate.states, omittable: omittable) == .accepted {
                    verifiedRestartHistory.insert(root.digest)
                }
            }
        }
        let authority = SyncUsageSummary.authority(claims: claims, checkpoints: checkpoints,
            manifests: predecessors, roster: pin,
            unavailableOwners: summaryOwners.unavailable, omittableInputs: omittable, unreadCheckpoints: unreadCheckpoints, verifiedRestartHistory: verifiedRestartHistory,
            usageOwners: inputOwners)
        revisions.removeAll { root in
            guard root.origin == "writer", root.revision == 1 else { return false }
            return !SyncUsageSummary.writerRootAuthorized(root, head: root.streamHead ?? 0,
                claimHeads: claimHeads[root.owner] ?? [:], validClaims: authority.validClaims)
        }
        var handoffs: [UsageSummaryInput.HandoffRecord] = []
        guard try await controlsPages(Array(authority.validClaims.keys), kinds: [.handoff], consume: { owner, payload, _ in
            if let handoff = UsageSummaryInput.handoff(payload, owner: owner) { handoffs.append(handoff) }
        }) else { return nil }
        return .init(authority: authority, bindingReceipts: receipts, consents: consents, claims: claims, checkpoints: checkpoints, revisions: revisions,
                     handoffs: handoffs, unavailableSummaryOwners: summaryOwners.unavailable,
                     unavailableUsageOwners: usageOwners.unavailable, omittable: omittable, inputOwners: inputOwners, usageOwners: usageOwners.readable)
    }

    private func eligibleOwners(_ roster: SyncRoster, collection: String, heads: [String: Data], visible: [String: Data]) throws
        -> (readable: [String], unavailable: Set<String>) {
        var readable: [String] = []
        var unavailable = Set<String>()
        for owner in roster.devices.values {
            if owner.active {
                readable.append(owner.id)
            } else if let last = owner.last?[collection] {
                let head = try heads[owner.id].map { try SyncHead(SyncJSON.parse($0)) }
                if SyncUsageSummary.unavailable(owner, collection: collection, verified: head) {
                    unavailable.insert(owner.id)
                } else if head?.checkpoint == last, heads[owner.id] == visible[owner.id] {
                    readable.append(owner.id)
                }
            } else if collection == SyncCollection.usage {
                readable.append(owner.id)
            }
        }
        return (readable, unavailable)
    }

    private func summaryPages(_ owners: [String], kinds: [SyncUsageSummary.Kind],
                              consume: (String, SyncJSON) -> Void) async throws -> Bool {
        let names = kinds.map(\.rawValue)
        return try await Self.readPages(owners: owners, kinds: names, pageSize: 32, fetch: { owner, cursor, limit in
            try await engine.visibleRecordPage(owner: owner, collection: SyncCollection.usageSummary, kinds: names,
                maximumPayloadBytes: SyncCollection.usageDayPayloadLimit, after: cursor, limit: limit)
        }, consume: consume)
    }
}

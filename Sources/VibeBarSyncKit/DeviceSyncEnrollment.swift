import CryptoKit
import Foundation

public struct SyncPairingRequest: Sendable, Equatable {
    public let name: String
    public let role: SyncJoinRole
    public let check: String

    public var kind: SyncDeviceKind { role.deviceKind }

    public init(name: String, role: SyncJoinRole, check: String) {
        self.name = name
        self.role = role
        self.check = check
    }

    public init(name: String, kind: SyncDeviceKind, check: String) {
        self.init(name: name, role: kind == .full ? .full : .source, check: check)
    }
}

/// How `DeviceSyncEngine.bootstrapAndStart` left the new group.
public enum SyncBootstrapOutcome: Sendable, Equatable {
    case created
    /// The relay's operator paused the group; it finishes and syncs by
    /// itself once resumed.
    case suspended
}

/// A first device whose credential and signed genesis roster are stored but
/// whose roster the relay has not accepted yet. It needs no new keys and no
/// new credential: the running loop publishes the stored roster.
public struct SyncUnfinishedBootstrap: Sendable, Equatable {
    public let workspace: String
    public let origin: SyncRelayOrigin
}

public struct SyncRecoverySession: Sendable {
    public let activeDevices: [String: SyncDeviceKind]
    package let recovery: SyncRecoveryKey
    package let pin: SyncRosterPin
    package let heads: [String: [String: SyncCheckpoint]]
    package let keys: [SyncCollectionKey: Data]
    package let device: String
}

extension DeviceSyncEngine {
    /// Starting over: an expired code or a mistyped address leaves a join or
    /// a recovery behind that can never finish, and it must not refuse the
    /// next attempt. Nothing that may already be a member is touched.
    private func discardUnfinishedEnrollment(unless resumes: (Context) -> Bool = { _ in false }) async throws {
        guard let current = try await restore(), !resumes(current) else { return }
        switch current.configuration.phase {
        case .bootstrap, .member: return
        case .recovering: guard try await store.metadata("control") == nil else { return }
        case .joining: guard try await store.metadata("accept") == nil else { return }
        }
        _ = try await forgetMembership()
    }

    /// The group this Mac signed and stored but the relay has not accepted
    /// yet, if any. `start()` finishes it with the stored keys and roster;
    /// `prepareBootstrap()` refuses while it exists, and leaving abandons it.
    /// Reads nothing over the network and creates no store.
    public func unfinishedBootstrap() async throws -> SyncUnfinishedBootstrap? {
        guard await hasStoredState() else { return nil }
        return try await exclusive(reportFailures: false) {
            guard let current = try await restore(), current.configuration.phase == .bootstrap else { return nil }
            return SyncUnfinishedBootstrap(workspace: current.workspace, origin: current.configuration.origin)
        }
    }

    /// The group whose roster this Mac has published and so is a member of
    /// (or was, until removed), if any. Set after `finishBootstrap` even
    /// when the catch-up that follows it failed. Reads nothing over the
    /// network and creates no store.
    public func publishedGroup() async throws -> String? {
        guard await hasStoredState() else { return nil }
        return try await exclusive(reportFailures: false) {
            guard let current = try await restore(), current.configuration.phase == .member else { return nil }
            return current.workspace
        }
    }

    public func prepareBootstrap() async throws -> SyncBootstrapDraft {
        try await exclusive {
            try await discardUnfinishedEnrollment()
            if try await restore() != nil { throw SyncProtocolError("already_configured") }
            let identity = SyncIdentity()
            let recovery = try SyncRecoveryKey(seed: SyncCrypto.random(32))
            let points = try identity.points
            return SyncBootstrapDraft(signingPublicKey: points["signing"]!.text!,
                                      agreementPublicKey: points["agreement"]!.text!, recoveryCode: recovery.text,
                                      identity: identity, recovery: recovery)
        }
    }

    /// Creates the group with roster version 1, or resumes that for the
    /// same credential. Pressing it again is safe: a roster still to be
    /// published waits out the relay's back-off (a suspension included)
    /// instead of asking at once, and one already published means the group
    /// exists, which is success rather than `already_configured`. While the
    /// roster is still unpublished, a credential the control plane re-issued
    /// for the same workspace, device and relay replaces the stored bearer
    /// before publishing: the re-issue invalidated the old one.
    public func bootstrap(_ draft: SyncBootstrapDraft, credential: SyncFirstDeviceCredential, origin: SyncRelayOrigin,
                          recoverySaved: Bool, collections: Set<String> = ["device", "usage"]) async throws {
        try await exclusive {
            try syncRequire(recoverySaved, "recovery_not_confirmed")
            if let current = try await restore() {
                try syncRequire(current.workspace == credential.workspace && current.device == credential.device &&
                    current.configuration.origin == origin, "already_configured")
                switch current.configuration.phase {
                case .member: return
                case .bootstrap:
                    if let restriction = relayRestriction() { throw restriction }
                    var current = current
                    if current.identity.token != credential.token {
                        // Re-issued before genesis (a retry asked the control
                        // plane again): same device, new bearer, and the old
                        // one no longer works. Adopt it before publishing —
                        // only for the keys this identity holds, which the
                        // stored roster is signed with.
                        try syncRequire(draft.identity.signingRaw == current.identity.signingRaw &&
                                        draft.identity.agreementRaw == current.identity.agreementRaw, "already_configured")
                        current.identity.token = credential.token
                        try await saveIdentity(current)
                    }
                    try await finishBootstrap(current)
                    try await catchUp()
                    return
                case .joining, .recovering: throw SyncProtocolError("already_configured")
                }
            }
            try syncRequire(collections.contains("device") && collections.count <= 64, "invalid_genesis")
            for name in collections { _ = try SyncJSON.string(name).collection() }
            var identity = draft.identity
            identity.token = credential.token
            let config = Configuration(account: Self.newID(), workspace: credential.workspace,
                                       device: credential.device, origin: origin, kind: .full, phase: .bootstrap, genesis: nil)
            let device = try Self.deviceWire(id: credential.device, kind: .full,
                grants: Dictionary(uniqueKeysWithValues: collections.map { ($0, .readWrite) }), points: identity.points)
            let rings = try Self.rotatedRings(names: collections, old: nil, identity: &identity)
            let unsigned = SyncJSON.object(["v": .int(2), "workspace": .string(credential.workspace), "version": .int(1),
                "previous": .null, "recovery": try draft.recovery.points, "devices": .array([device]),
                "collections": .array(rings), "signer": .string(credential.device)])
            let roster = try SyncRoster.signed(unsigned, by: identity.signing, recovery: draft.recovery.signing)
            let request = try Self.publication(roster, previous: nil, keys: identity.keys)
            let current = try await configure(config, identity: identity, metadata: [("control", request)])
            try await finishBootstrap(current)
            try await catchUp()
        }
    }

    /// `bootstrap`, then syncing starts. A relay whose operator suspended
    /// the group meanwhile is not a failure: the credential and the roster
    /// still to be published stay stored, the running loop keeps asking with
    /// the suspension back-off, and the group finishes by itself once it is
    /// resumed. Any other failure is thrown as `bootstrap` throws it.
    public func bootstrapAndStart(_ draft: SyncBootstrapDraft, credential: SyncFirstDeviceCredential,
                                  origin: SyncRelayOrigin, recoverySaved: Bool,
                                  collections: Set<String> = ["device", "usage"]) async throws -> SyncBootstrapOutcome {
        var suspended = false
        do {
            try await bootstrap(draft, credential: credential, origin: origin, recoverySaved: recoverySaved,
                                collections: collections)
        } catch SyncRelayError.workspaceSuspended {
            suspended = true
        }
        let state = try await start()
        return suspended || state == .suspended ? .suspended : .created
    }

    package func finishBootstrap(_ current: Context) async throws {
        guard let request = try await store.metadata("control"), let wire = request["roster"] else {
            throw SyncProtocolError("missing_publication")
        }
        let genesis = try SyncRoster(wire)
        try genesis.verify()
        try await publishRoster(request, expected: genesis, current: current)
        var ready = current
        let pin = try SyncPairing.history([wire], genesis: genesis.hash, workspace: current.workspace)
        ready.pin = pin
        ready.configuration.phase = .member
        ready.configuration.genesis = genesis.hash
        try await store.install(pin, metadata: [("configuration", ready.configuration.wire), ("control", nil)])
        context = ready
    }

    public func announcePairing() async throws -> String {
        try await exclusive {
            var current = try await pruneInvitations(member(writing: true))
            try Self.requireFull(current)
            let invite = SyncInvitation(workspace: current.workspace, pairingID: SyncCrypto.random(16), secret: SyncCrypto.random(16),
                                        genesis: current.pin!.genesis, origin: current.configuration.origin)
            let code = try invite.text()
            let id = SyncCrypto.b64(invite.pairingID)
            current.identity.invitations[id] = code
            current.identity.invitationDeadlines[id] = timing.wallSeconds() + 600
            try await saveIdentity(current)
            try await store.setMetadata("pairing_to_announce", .string(id))
            return try await finishAnnouncement(current)
        }
    }

    /// Resume an announcement whose response was lost, using the saved ID.
    public func resumePairingAnnouncement() async throws -> String {
        try await exclusive { try await finishAnnouncement(member(writing: true)) }
    }

    private func finishAnnouncement(_ loaded: Context) async throws -> String {
        let current = try await pruneInvitations(loaded)
        try Self.requireFull(current)
        guard let id = try await store.metadata("pairing_to_announce")?.text,
              let code = current.identity.invitations[id] else { throw SyncProtocolError("missing_pairing") }
        let invite = try SyncInvitation(text: code, allowLoopback: allowLoopback)
        do {
            let receipt = try await current.relay.pairings(current.workspace, token: current.identity.token, id: invite.pairingID)
            try receipt.shape(["expires"])
            // The Relay decides redemption validity. Local cleanup is a
            // ten-minute age limit on a saved capability, independent of
            // any clock difference between the two machines.
            _ = try receipt["expires"]!.integer(1)
            return code
        } catch SyncRelayError.pairingUnavailable {
            try await expireInvitation(id, in: current)
            throw SyncRelayError.pairingUnavailable
        }
    }

    public func join(code: String, name: String, kind: SyncDeviceKind = .full) async throws -> String {
        try await join(code: code, name: name, role: kind == .full ? .full : .source)
    }

    /// A viewer joins as a roster `source`; only the sealed request says it
    /// wants read grants, so an approver that predates viewers refuses it.
    public func join(code: String, name: String, role: SyncJoinRole) async throws -> String {
        let kind = role.deviceKind
        return try await exclusive {
            let invite = try SyncInvitation(text: code, allowLoopback: allowLoopback)
            try await discardUnfinishedEnrollment { $0.identity.invitations["joining"] == code }
            let current: Context
            let join: SyncJSON
            let sealed: SyncJSON
            if let configured = try await restore() {
                try syncRequire(configured.configuration.phase == .joining &&
                    configured.identity.invitations["joining"] == code, "already_configured")
                guard let pending = try await store.metadata("join"), let plaintext = pending["join"],
                      let slot = pending["sealed"] else { throw SyncProtocolError("missing_pairing") }
                current = configured
                join = plaintext
                sealed = slot
            } else {
                var identity = SyncIdentity()
                identity.invitations["joining"] = code
                join = try identity.points.merging(.object(["name": .string(name), "kind": .string(role.rawValue),
                    "token": .string(SyncCrypto.tokenHash(identity.token))]))
                sealed = try SyncPairing.seal(join, slot: .join, invitation: invite)
                let config = Configuration(account: Self.newID(), workspace: invite.workspace, device: nil,
                                           origin: invite.origin, kind: kind, phase: .joining, genesis: invite.genesis)
                current = try await configure(config, identity: identity,
                    metadata: [("join", .object(["join": join, "sealed": sealed]))])
            }
            // A join resumed inside the relay's back-off waits on it.
            if let restriction = relayRestriction() { throw restriction }
            do { try await current.relay.join(invite.pairingID, sealed: sealed) }
            catch SyncRelayError.slotTaken {
                let existing = try? await current.relay.slot(invite.pairingID, .join)
                guard existing == sealed else { throw SyncRelayError.slotTaken }
            }
            return try SyncPairing.check(join)
        }
    }

    public func pendingJoinVerification() async throws -> String? {
        try await exclusive {
            guard let current = try await restore(), current.configuration.phase == .joining,
                  let pending = try await store.metadata("join")?["join"] else { return nil }
            return try SyncPairing.check(pending)
        }
    }

    package static let joinDrainCollections = "join_drain_collections"

    public func completeJoin() async throws {
        try await exclusive {
            guard let current = try await restore() else { throw SyncProtocolError("not_configured") }
            if current.configuration.phase != .joining {
                let pendingDrain = try await store.metadata(Self.joinDrainCollections)
                try syncRequire(current.configuration.phase == .member && pendingDrain != nil, "not_configured")
            }
            // Keep Waiting honors the relay's back-off before asking again.
            if let restriction = relayRestriction() { throw restriction }
            if current.configuration.phase == .joining { _ = try await finishJoin(current) }
            try await catchUp()
        }
    }

    package func finishJoin(_ current: Context) async throws -> String {
        guard let code = current.identity.invitations["joining"],
              let join = try await store.metadata("join")?["join"] else { throw SyncProtocolError("missing_pairing") }
        let invitation = try SyncInvitation(text: code, allowLoopback: allowLoopback)
        let accept: SyncJSON
        let pin: SyncRosterPin
        let collections: Set<String>
        do {
            (accept, pin, collections) = try await SyncJoinRequest.$distinguishInterruption.withValue(true) {
                let accept: SyncJSON
                if let saved = try await store.metadata("accept") { accept = saved }
                else {
                    let sealed = try await current.relay.slot(invitation.pairingID, .accept)
                    accept = try SyncPairing.open(sealed, slot: .accept, invitation: invitation)
                    // Fetching authenticated changes consumes the accept slot.
                    try await store.setMetadata("accept", accept)
                }
                try SyncPairing.validate(accept, slot: .accept)
                let (pin, collections) = try await stageJoinFeed(current, genesis: invitation.genesis, device: accept["device"]!.text!)
                try SyncPairing.verifyAcceptance(accept, join: join, pin: pin)
                return (accept, pin, collections)
            }
        } catch let interruption as SyncJoinRequest.Interrupted {
            throw interruption.underlying
        } catch {
            if error is SyncRelayError || error is SyncProtocolError {
                try? await store.resetStagedJoinProgress()
            }
            throw error
        }
        let floors = try SyncPairing.floors(accept["heads"]!)
        var ready = current
        ready.pin = pin
        ready.floors = floors
        ready.configuration.device = accept["device"]!.text!
        ready.configuration.phase = .member
        // Keep the notifications recoverable if the process exits after install,
        // while the records are still staged or before observers are notified.
        try await store.install(pin, metadata: [("configuration", ready.configuration.wire), ("floors", accept["heads"]),
            ("join", nil), ("accept", nil), ("join_checkpoint_resets", nil),
            (Self.joinDrainCollections, .array(collections.sorted().map(SyncJSON.string)))])
        context = ready
        _ = try await pruneInvitations(ready)
        return ready.device
    }

    private func stageJoinFeed(_ current: Context, genesis: String, device: String) async throws -> (SyncRosterPin, Set<String>) {
        // The cursor and roster prefix were committed together. The in-memory
        // context may still hold the pin from before an interrupted attempt.
        var pin = try await store.pin(genesis: genesis)
        var cursor = try await store.cursor()
        let resuming = cursor != "0" || pin.latest != nil
        var collections: Set<String> = []
        for _ in 0..<10_000 {
            let page = try await current.relay.changes(current.workspace, token: current.identity.token, after: cursor, wait: 0)
            try Task.checkCancellation()
            try syncRequire(page.drained || page.next != cursor, "feed_not_drained")
            // Defer judging the staged history until admission and its floors
            // have been verified and the member can import the keys.
            do {
                pin = try await store.apply(SyncFeedPage(holding: page), workspace: current.workspace,
                    device: device, pin: pin, floors: [:], decode: { _ in nil })
            } catch let error as SyncProtocolError where error.code != "roster_fork" {
                if page.firstInvalidJoinChangeIsData(workspace: current.workspace, device: device, pin: pin) {
                    throw SyncProtocolError("feed_not_drained")
                }
                throw error
            }
            collections.formUnion(page.changedCollections)

            let next = try await store.cursor()
            let rewound = next == "0" && page.next != "0"
            if page.drained && !rewound {
                let readable = pin.latest?.devices[device]
                if resuming, let readable {
                    // Heads on earlier pages may be absent from this attempt.
                    // Invalidate all readable collections, even ones with no visible head.
                    collections.formUnion(readable.grants.keys)
                }
                return (pin, collections.filter { readable?.reads($0) == true && SyncRecord.known($0) })
            }
            cursor = next
        }
        throw SyncProtocolError("feed_not_drained")
    }

    public func pairingRequest(code: String) async throws -> SyncPairingRequest {
        try await exclusive {
            let current = try await member(writing: true)
            let (join, _) = try await pendingJoin(code, current: current)
            return try SyncPairingRequest(name: join["name"]!.nonempty(),
                role: SyncJoinRole(rawValue: join["kind"]!.text!)!, check: SyncPairing.check(join))
        }
    }

    public func approvePairing(code: String, matchingCheck: String,
                               sourceGrants: [String: SyncGrant]? = nil) async throws -> String {
        try await exclusive {
            let initial = try await pruneInvitations(member(writing: true))
            try Self.requireFull(initial)
            let invitation = try SyncInvitation(text: code, allowLoopback: allowLoopback)
            let id = SyncCrypto.b64(invitation.pairingID)
            if let saved = try await store.metadata("approval:" + id) {
                let storedCheck = try await store.metadata("approval_check:" + id)
                try syncRequire(storedCheck == .string(matchingCheck), "pairing_check")
                do { return try await sendApproval(saved, current: initial) }
                catch SyncRelayError.rosterConflict { try await store.setMetadata("approval:" + id, nil) }
            }
            let (join, _) = try await pendingJoin(code, current: initial)
            try syncRequire(try SyncPairing.check(join) == matchingCheck, "pairing_check")
            for _ in 0..<3 {
                try await catchUp()
                let current = try await member(writing: true)
                let old = current.pin!.latest!
                let role = SyncJoinRole(rawValue: join["kind"]!.text!)!
                let kind = role.deviceKind
                let grants: [String: SyncGrant]
                if role == .viewer {
                    grants = SyncJoinRole.viewerGrants.filter { old.collections[$0.key] != nil }
                } else if kind == .full {
                    grants = Dictionary(uniqueKeysWithValues: old.collections.keys.map { ($0, .readWrite) })
                } else if let sourceGrants {
                    try syncRequire(sourceGrants.keys.allSatisfy { old.collections[$0] != nil }, "unknown_collection")
                    grants = sourceGrants
                } else {
                    grants = ["device": .write, "usage": .write].filter { old.collections[$0.key] != nil }
                }
                let device = Self.newID()
                let newDevice = Self.deviceWire(id: device, kind: kind, grants: grants, points: join)
                let unsigned = Self.successor(old, signer: current.device)
                    .setting("devices", .array(old.wire["devices"]!.items! + [newDevice]))
                let roster = try SyncRoster.signed(unsigned, by: current.identity.signing)
                let heads = try await checkpointsIncludingOwn(current)
                let floors = SyncJSON.object(Dictionary(uniqueKeysWithValues: heads.map {
                    (SyncJSONKey($0.key), SyncCheckpoint.encode($0.value))
                }))
                let accept = SyncJSON.object(["device": .string(device), "roster": .int(roster.version),
                    "roster_hash": .string(roster.hash), "heads": floors])
                let sealed = try SyncPairing.seal(accept, slot: .accept, invitation: invitation)
                let decision = try Self.publication(roster, previous: old, keys: current.identity.keys).merging(.object([
                    "pairing": .string(id), "device": .string(device), "token": join["token"]!, "accept": sealed
                ]))
                try await store.setMetadata([("approval:" + id, decision), ("approval_check:" + id, .string(matchingCheck))])
                do { return try await sendApproval(decision, current: current) }
                catch SyncRelayError.rosterConflict { try await store.setMetadata("approval:" + id, nil) }
            }
            throw SyncRelayError.rosterConflict
        }
    }

    private func pendingJoin(_ code: String, current: Context) async throws -> (SyncJSON, SyncInvitation) {
        let current = try await pruneInvitations(current)
        try Self.requireFull(current)
        let invite = try SyncInvitation(text: code, allowLoopback: allowLoopback)
        try syncRequire(current.identity.invitations[SyncCrypto.b64(invite.pairingID)] == code, "wrong_pairing")
        do {
            let slot = try await current.relay.slot(invite.pairingID, .join)
            return (try SyncPairing.open(slot, slot: .join, invitation: invite), invite)
        } catch SyncRelayError.pairingExpired {
            try await expireInvitation(SyncCrypto.b64(invite.pairingID), in: current)
            throw SyncRelayError.pairingExpired
        }
    }

    package func pruneInvitations(_ current: Context) async throws -> Context {
        guard !current.identity.invitations.isEmpty else { return current }
        var next = current
        let now = timing.wallSeconds()
        // A joiner's accept slot may remain redeemable beyond the original
        // invitation lifetime. Keep its code until admission is durable.
        var expired: Set<String> = []
        for id in current.identity.invitations.keys {
            if id == "joining" {
                if current.configuration.phase == .member { expired.insert(id) }
            } else if let deadline = current.identity.invitationDeadlines[id] {
                if deadline <= now { expired.insert(id) }
            } else {
                // Pre-deadline stores may still have a usable invitation.
                next.identity.invitationDeadlines[id] = now + 600
            }
        }
        return try await removeInvitations(expired, old: current, next: next)
    }

    private func expireInvitation(_ id: String, in current: Context) async throws {
        _ = try await removeInvitations([id], old: current, next: current)
    }

    private func removeInvitations(_ expired: Set<String>, old: Context, next: Context) async throws -> Context {
        var next = next
        if !expired.isEmpty {
            var obsolete: [(String, SyncJSON?)] = expired.flatMap { [("approval:" + $0, nil), ("approval_check:" + $0, nil)] }
            if let announcing = try await store.metadata("pairing_to_announce")?.text, expired.contains(announcing) {
                obsolete.append(("pairing_to_announce", nil))
            }
            try await store.setMetadata(obsolete)
            for id in expired {
                next.identity.invitations[id] = nil
                next.identity.invitationDeadlines[id] = nil
            }
        }
        if next.identity.invitations != old.identity.invitations ||
            next.identity.invitationDeadlines != old.identity.invitationDeadlines {
            try await saveIdentity(next)
        }
        return next
    }

    private func sendApproval(_ request: SyncJSON, current: Context) async throws -> String {
        let roster = try SyncRoster(request["roster"]!)
        let receipt = try await current.relay.approvals(current.workspace, token: current.identity.token, bytes: request.encoded())
        try Self.receipt(receipt, roster: roster, device: request["device"]!.text!)
        try await confirmRoster(roster, current: current)
        return request["device"]!.text!
    }

    public func revoke(device: String) async throws {
        try await exclusive {
            _ = try SyncJSON.string(device).uuid()
            for _ in 0..<3 {
                try await catchUp()
                let current = try await member(writing: true)
                try Self.requireFull(current)
                try syncRequire(device != current.device, "self_revocation")
                let old = current.pin!.latest!
                guard let target = old.devices[device] else { throw SyncProtocolError("wrong_device") }
                if !target.active { return }
                let heads = try await checkpointsIncludingOwn(current)
                var next = current
                let names = Set(old.collections.keys.filter { target.reads($0) })
                let rings = try Self.rotatedRings(names: names, old: old, identity: &next.identity)
                let devices = old.wire["devices"]!.items!.map {
                    $0["id"] == .string(device) ? Self.revoked($0, heads: heads[device] ?? [:]) : $0
                }
                let unsigned = Self.successor(old, signer: current.device)
                    .setting("devices", .array(devices)).setting("collections", .array(rings))
                let roster = try SyncRoster.signed(unsigned, by: current.identity.signing)
                let publication = try Self.publication(roster, previous: old, keys: next.identity.keys, heads: heads)
                do {
                    try await publishRoster(publication, expected: roster, current: current)
                    try await confirmRoster(roster, current: current)
                    try await saveIdentityWithNewKeys(next.identity.keys)
                    return
                } catch SyncRelayError.rosterConflict { continue }
                catch SyncRelayError.staleLast { continue }
            }
            throw SyncRelayError.staleLast
        }
    }

    public func prepareRecovery(code: String, workspace: String, origin: SyncRelayOrigin) async throws -> SyncRecoverySession {
        try await exclusive {
            _ = try SyncJSON.string(workspace).uuid()
            let recovery = try SyncRecoveryKey(text: code)
            try await discardUnfinishedEnrollment {
                $0.configuration.phase == .recovering && $0.workspace == workspace && $0.configuration.origin == origin
            }
            let current: Context
            if let configured = try await restore() {
                try syncRequire(configured.configuration.phase == .recovering && configured.workspace == workspace &&
                    configured.configuration.origin == origin, "already_configured")
                current = configured
            } else {
                let config = Configuration(account: Self.newID(), workspace: workspace, device: Self.newID(), origin: origin,
                                           kind: .full, phase: .recovering, genesis: nil)
                current = try await configure(config, identity: SyncIdentity())
            }
            // A retry inside the relay's back-off (a suspension included)
            // waits on it rather than asking at once.
            if let restriction = relayRestriction() { throw restriction }
            let feed: EnrollmentFeed
            do { feed = try await enrollmentFeed(current) }
            catch SyncRelayError.unauthorized {
                let challenge = try await current.relay.challenge(workspace)
                let proof = try current.identity.points.merging(.object(["workspace": .string(workspace),
                    "device": .string(current.device), "challenge": .string(SyncCrypto.b64(challenge)),
                    "token": .string(SyncCrypto.tokenHash(current.identity.token))]))
                let signature = try SyncCrypto.sign(recovery.signing, label: SyncRecoveryKey.authLabel, object: proof)
                do {
                    let receipt = try await current.relay.recover(proof.setting("signature", signature))
                    try receipt.shape(["device"])
                    try syncRequire(receipt["device"] == .string(current.device), "invalid_receipt")
                } catch SyncRelayError.challengeUnavailable {
                    // A lost success consumes the challenge.
                }
                feed = try await enrollmentFeed(current)
            }
            let pin = try recovery.history(feed.chain, workspace: workspace, minimum: current.pin?.latest?.version ?? 1)
            if let anchored = current.pin {
                let matches = anchored.genesis == pin.genesis && anchored.history.allSatisfy {
                    pin.history[$0.key]?.hash == $0.value.hash
                }
                if !matches {
                    try await store.setMetadata("roster_fork", .bool(true))
                    throw SyncProtocolError("roster_fork")
                }
            }
            let roster = pin.latest!
            var keys: [SyncCollectionKey: Data] = [:]
            var heads: [String: [String: SyncCheckpoint]] = [:]
            for object in feed.packets {
                let packet = try SyncKeyPacket(object)
                try syncRequire(packet.index.recipient == "recovery", "wrong_recipient")
                let scalar = try packet.open(recovery.agreement, roster: roster)
                keys[.generation(packet.index.collection, packet.index.generation)] = scalar
            }
            for object in feed.heads {
                let head = try SyncHead(object)
                try head.verifyCheckpoint(pin: pin, scope: head.scope, verified: nil, floor: nil)
                heads[head.scope.owner, default: [:]][head.scope.collection] = head.checkpoint
            }
            let active = roster.devices.filter { $0.value.active }.mapValues(\.kind)
            return SyncRecoverySession(activeDevices: active, recovery: recovery, pin: pin, heads: heads,
                                       keys: keys, device: current.device)
        }
    }

    public func completeRecovery(_ prepared: SyncRecoverySession, keeping: Set<String>) async throws {
        try await exclusive {
            guard var current = try await restore(), current.configuration.phase == .recovering,
                  current.device == prepared.device, current.workspace == prepared.pin.latest?.workspace else {
                throw SyncProtocolError("wrong_recovery")
            }
            // Confirming again inside the relay's back-off (a suspension
            // included) waits on it rather than publishing at once, on
            // either path: a stored takeover roster or a new one.
            if let restriction = relayRestriction() { throw restriction }
            if try await store.metadata("control") != nil {
                try await resumeRecovery(current)
                try await catchUp()
                return
            }
            let old = prepared.pin.latest!
            current.identity.keys = prepared.keys
            let names = Set(old.collections.keys)
            let rings = try Self.rotatedRings(names: names, old: old, identity: &current.identity)
            let newDevice = try Self.deviceWire(id: current.device, kind: .full,
                grants: Dictionary(uniqueKeysWithValues: names.map { ($0, .readWrite) }), points: current.identity.points)
            let devices = old.wire["devices"]!.items!.map { wire in
                let id = wire["id"]!.text!
                return old.devices[id]!.active && !keeping.contains(id)
                    ? Self.revoked(wire, heads: prepared.heads[id] ?? [:]) : wire
            } + [newDevice]
            let unsigned = Self.successor(old, signer: "recovery")
                .setting("devices", .array(devices)).setting("collections", .array(rings))
            let roster = try SyncRoster.signed(unsigned, by: prepared.recovery.signing)
            try SyncRecoveryKey.verifyTakeover(roster, previous: old, kept: keeping, heads: prepared.heads)
            let request = try Self.publication(roster, previous: old, keys: current.identity.keys, heads: prepared.heads)
            current.configuration.genesis = prepared.pin.genesis
            current.pin = prepared.pin
            try await saveIdentity(current)
            try await store.install(prepared.pin, metadata: [("configuration", current.configuration.wire), ("control", request)])
            do { try await resumeRecovery(current) }
            catch SyncRelayError.rosterConflict {
                try await store.setMetadata("control", nil)
                throw SyncRelayError.rosterConflict
            } catch SyncRelayError.staleLast {
                try await store.setMetadata("control", nil)
                throw SyncRelayError.staleLast
            }
            try await catchUp()
        }
    }

    package func resumeRecovery(_ current: Context) async throws {
        guard let request = try await store.metadata("control"), let wire = request["roster"], var pin = current.pin else {
            throw SyncProtocolError("missing_publication")
        }
        let roster = try SyncRoster(wire)
        try await publishRoster(request, expected: roster, current: current)
        _ = try pin.observe(wire)
        var ready = current
        ready.pin = pin
        ready.configuration.phase = .member
        try await store.install(pin, metadata: [("configuration", ready.configuration.wire), ("control", nil), ("cursor", .string("0"))])
        context = ready
    }

    private struct EnrollmentFeed {
        package var chain: [SyncJSON] = []
        package var heads: [SyncJSON] = []
        package var packets: [SyncJSON] = []
    }

    private func enrollmentFeed(_ current: Context) async throws -> EnrollmentFeed {
        var cursor = "0"
        var result = EnrollmentFeed()
        for _ in 0..<10_000 {
            let page = try await current.relay.changes(current.workspace, token: current.identity.token, after: cursor, wait: 0)
            for item in page.changes {
                switch item.kind {
                case .roster: result.chain.append(item.object)
                case .head where current.configuration.phase == .recovering: result.heads.append(item.object)
                case .keyPacket where current.configuration.phase == .recovering: result.packets.append(item.object)
                default: break
                }
            }
            if page.drained { return result }
            try syncRequire(cursor != page.next, "feed_not_drained")
            cursor = page.next
        }
        throw SyncProtocolError("feed_not_drained")
    }

    package func publishRoster(_ request: SyncJSON, expected: SyncRoster, current: Context) async throws {
        do {
            let receipt = try await current.relay.roster(current.workspace, token: current.identity.token, bytes: request.encoded())
            try Self.receipt(receipt, roster: expected)
        } catch SyncRelayError.rosterConflict {
            let feed = try await enrollmentFeed(current)
            guard feed.chain.contains(where: { $0 == expected.wire }) else { throw SyncRelayError.rosterConflict }
        }
    }

    package func confirmRoster(_ roster: SyncRoster, current: Context) async throws {
        guard var pin = current.pin else { throw SyncProtocolError("broken_chain") }
        _ = try pin.observe(roster.wire)
        let removed = try await store.persist(roster)
        var next = current
        next.pin = pin
        context = next
        notifyCollectionChanges(removed)
    }

    package func saveIdentityWithNewKeys(_ keys: [SyncCollectionKey: Data]) async throws {
        guard var current = context else { throw SyncProtocolError("not_configured") }
        current.identity.keys = keys
        try await saveIdentity(current)
    }

    private func checkpointsIncludingOwn(_ current: Context) async throws -> [String: [String: SyncCheckpoint]] {
        var heads = try await store.checkpoints()
        for collection in try await store.writerHeads().keys {
            let scope = SyncScope(workspace: current.workspace, collection: collection, owner: current.device)
            if let local = try await store.head(scope, phase: .writer) {
                heads[current.device, default: [:]][collection] = local.checkpoint
            }
        }
        return heads
    }

    package static func publication(_ roster: SyncRoster, previous: SyncRoster?, keys: [SyncCollectionKey: Data],
                                    heads: [String: [String: SyncCheckpoint]]? = nil) throws -> SyncJSON {
        let required = SyncKeyPacket.required(previous: previous, candidate: roster).sorted {
            ($0.collection, $0.generation, $0.recipient) < ($1.collection, $1.generation, $1.recipient)
        }
        let packets = try required.map { index in
            guard let scalar = keys[.generation(index.collection, index.generation)] else {
                throw SyncProtocolError("keys_unavailable")
            }
            let recipient = index.recipient == "recovery" ? roster.wire["recovery"]?["agreement"] :
                roster.devices[index.recipient]?.wire["agreement"]
            return try SyncKeyPacket.make(workspace: roster.workspace, index: index, recipient: recipient, scalar: scalar).wire
        }
        try SyncKeyPacket.verifyPublication(previous: previous, candidate: roster, packets: packets, heads: heads)
        return .object(["roster": roster.wire, "key_packets": .array(packets)])
    }

    package static func rotatedRings(names: Set<String>, old: SyncRoster?, identity: inout SyncIdentity) throws -> [SyncJSON] {
        var rings: [SyncJSON] = []
        let allNames = names.union(old?.collections.keys.map { $0 } ?? [])
        for name in allNames.sorted() {
            var points = old?.collections[name] ?? []
            if names.contains(name) {
                let key = P256.KeyAgreement.PrivateKey()
                points.append(.string(SyncCrypto.b64(key.publicKey.x963Representation)))
                identity.keys[.generation(name, Int64(points.count))] = key.rawRepresentation
            }
            rings.append(.object(["name": .string(name), "keys": .array(points.enumerated().map {
                .object(["generation": .int(Int64($0.offset + 1)), "public": $0.element])
            })]))
        }
        return rings
    }

    package static func successor(_ old: SyncRoster, signer: String) -> SyncJSON {
        old.wire.without(["signature", "recovery_signature"]).merging(.object(["version": .int(old.version + 1),
            "previous": .string(old.hash), "signer": .string(signer)]))
    }

    private static func deviceWire(id: String, kind: SyncDeviceKind, grants: [String: SyncGrant], points: SyncJSON) -> SyncJSON {
        .object(["id": .string(id), "kind": .string(kind.rawValue), "status": .string("active"),
            "signing": points["signing"]!, "agreement": points["agreement"]!,
            "grants": .object(Dictionary(uniqueKeysWithValues: grants.map { (SyncJSONKey($0.key), .string($0.value.rawValue)) }))])
    }

    private static func revoked(_ device: SyncJSON, heads: [String: SyncCheckpoint]) -> SyncJSON {
        device.setting("status", .string("revoked")).setting("last", SyncCheckpoint.encode(heads))
    }

    package static func requireFull(_ current: Context) throws {
        try syncRequire(current.configuration.kind == .full, "unauthorized_signer")
    }

    private static func receipt(_ receipt: SyncJSON, roster: SyncRoster, device: String? = nil) throws {
        let keys: [SyncJSONKey] = device == nil ? ["version", "hash"] : ["version", "hash", "device"]
        try receipt.shape(keys)
        try syncRequire(receipt["version"] == .int(roster.version) && receipt["hash"] == .string(roster.hash),
                        "invalid_receipt")
        if let device { try syncRequire(receipt["device"] == .string(device), "invalid_receipt") }
    }

    private static func newID() -> String { UUID().uuidString.lowercased() }
}

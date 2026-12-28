import Foundation

extension SyncUsageSummary {
    public struct InputHead: Sendable, Equatable {
        public let owner: String
        public let number: Int64
        public let hash: String
        public let observedThrough: Int64?

        package init(owner: String, checkpoint: SyncCheckpoint, observedThrough: Int64? = nil) {
            self.owner = owner
            number = checkpoint.number
            hash = checkpoint.hash
            self.observedThrough = observedThrough
        }

        package init(_ value: SyncJSON, manifest: Bool) throws {
            let f = Fields(value)
            owner = try f.text("owner", uuid)
            number = try f.number("head", 1...SyncJSON.limit)
            hash = try f.text("head_hash", digestText)
            observedThrough = manifest ? try f.optional("observed_through") { try? $0.integer(-SyncJSON.limit) } : nil
        }

        fileprivate static func list(_ f: Fields, _ key: String, manifest: Bool = false) throws -> [Self] {
            let inputs = try f.list(key, max: 96).map { try Self($0, manifest: manifest) }
            try syncRequire(zip(inputs, inputs.dropFirst()).allSatisfy { less($0.owner, $1.owner) }, key)
            return inputs
        }
    }

    public struct Claim: Sendable {
        package let createdAt: Int64
        public let publisher: String
        public let epoch: Int64
        public let previous: String?
        public let predecessorManifest: String?
        public let rosterVersion: Int64
        public let reason: String
        public let digest: String

        public init(_ value: SyncJSON, owner: String? = nil) throws {
            let f = Fields(value)
            epoch = try f.number("epoch", 1...SyncJSON.limit)
            publisher = try f.text("publisher", uuid)
            previous = try f.nullable("previous_claim", digestText)
            predecessorManifest = try f.nullable("predecessor_manifest", digestText)
            rosterVersion = try f.number("roster_version", 1...SyncJSON.limit)
            reason = try f.text("reason") { ["initial", "restart", "takeover"].contains($0) }
            createdAt = try f.number("created_at")
            try syncRequire(value["schema"] == .int(1) && value["kind"] == .string(Kind.authority.rawValue) &&
                            value["id"] == .string("authority/\(epoch)/\(publisher)") &&
                            (owner == nil || owner == publisher) && (previous == nil) == (epoch == 1) &&
                            (reason == "takeover") == (epoch > 1) &&
                            (reason != "initial" || predecessorManifest == nil), "usage_summary_claim")
            digest = try SyncUsageSummary.digest(Kind.authority.label, value)
        }
    }

    public struct Manifest: Sendable {
        public let claim: String
        public let inputs: [InputHead]
        public let projectionVersion: Int64
        public let generatedAt: Int64
        public let pricingRevision: String
        public let pricingDigest: String
        public let summaryDigest: String
        public let dayCount: Int64
        public let stateCount: Int64
        public let digest: String
        public let payload: SyncJSON

        public init(_ value: SyncJSON) throws {
            let f = Fields(value)
            try syncRequire(value["schema"] == .int(1) && value["kind"] == .string(Kind.manifest.rawValue) &&
                            value["id"] == .string("manifest"), "invalid_identifier")
            try syncRequire(try value.encoded().count <= SyncCollection.usageDayPayloadLimit, "payload_size")
            claim = try f.text("authority_claim", digestText)
            inputs = try InputHead.list(f, "inputs", manifest: true)
            projectionVersion = try f.number("projection_version", 1...SyncJSON.limit)
            pricingRevision = try f.text("pricing_revision", validPricingRevision)
            pricingDigest = try f.text("pricing_digest", digestText)
            summaryDigest = try f.text("summary_digest", digestText)
            dayCount = try f.number("day_count", 0...SyncJSON.limit)
            stateCount = try f.number("state_count", 0...SyncJSON.limit)
            generatedAt = try f.number("generated_at")
            _ = try f.nullable("unrecoverable_through", dayText)
            digest = try SyncUsageSummary.digest(Kind.manifest.label, value)
            payload = value
        }
    }

    public struct Checkpoint: Sendable {
        public let epoch: Int64
        public let claim: String
        public let predecessorClaim: String?
        public let predecessorManifest: String?
        public let requiredInputs: [InputHead]
        public let predecessorInputs: [InputHead]
        public let projectionVersion: Int64?
        public let pricingRevision: String?
        public let pricingDigest: String?
        public let summaryDigest: String?
        public let dayCount: Int64?
        public let stateCount: Int64?

        public init(_ value: SyncJSON) throws {
            let f = Fields(value)
            guard value["schema"] == .int(1), value["kind"] == .string(Kind.checkpoint.rawValue),
                  let id = value["id"]?.text, let epoch = Int64(id.dropFirst("checkpoint/".count)),
                  (1...SyncJSON.limit).contains(epoch), id == "checkpoint/\(epoch)" else {
                throw SyncProtocolError("invalid_identifier")
            }
            self.epoch = epoch
            try syncRequire(try value.encoded().count <= SyncCollection.usageDayPayloadLimit, "payload_size")
            claim = try f.text("authority_claim", digestText)
            predecessorClaim = try f.nullable("predecessor_claim", digestText)
            predecessorManifest = try f.nullable("predecessor_manifest", digestText)
            requiredInputs = try InputHead.list(f, "required_inputs")
            predecessorInputs = try InputHead.list(f, "predecessor_inputs")
            projectionVersion = try f.optional("projection_version") { try? $0.integer(1) }
            pricingRevision = try f.nullable("pricing_revision", validPricingRevision)
            pricingDigest = try f.nullable("pricing_digest", digestText)
            summaryDigest = try f.nullable("summary_digest", digestText)
            dayCount = try f.optional("day_count") { try? $0.integer() }
            stateCount = try f.optional("state_count") { try? $0.integer() }
            _ = try f.number("created_at")
            let copies = [projectionVersion != nil, pricingRevision != nil, pricingDigest != nil,
                          summaryDigest != nil, dayCount != nil, stateCount != nil]
            try syncRequire(copies.allSatisfy { $0 == (predecessorManifest != nil) } &&
                            (predecessorManifest != nil ? predecessorClaim != nil : predecessorInputs.isEmpty), "checkpoint_predecessor")
        }

        public func verifies(claim: Claim, predecessor: Manifest?, omittable: Set<String> = []) -> Bool {
            epoch == claim.epoch && self.claim == claim.digest && predecessorManifest == claim.predecessorManifest &&
                (claim.reason != "takeover" || predecessorClaim == claim.previous) &&
                (predecessorManifest == nil || predecessorClaim != nil) &&
                (claim.reason != "restart" || predecessorManifest != nil) &&
                dominates(requiredInputs, floor: predecessorInputs, omittable: omittable) &&
                (predecessor.map { $0.digest == predecessorManifest && matches($0) } ?? true)
        }

        private func matches(_ manifest: Manifest) -> Bool {
            predecessorClaim == manifest.claim && projectionVersion == manifest.projectionVersion &&
            pricingRevision == manifest.pricingRevision && pricingDigest == manifest.pricingDigest &&
            summaryDigest == manifest.summaryDigest && dayCount == manifest.dayCount &&
            stateCount == manifest.stateCount && predecessorInputs.count == manifest.inputs.count &&
            zip(predecessorInputs, manifest.inputs).allSatisfy {
                $0.owner == $1.owner && $0.number == $1.number && $0.hash == $1.hash
            }
        }
    }

    private static func validPricingRevision(_ text: String) -> Bool {
        (1...128).contains(text.utf8.count) && text.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    /// A6 requires the verified signed head at the roster's exact last
    /// checkpoint. An earlier visible head alone cannot answer this check.
    public static func unavailable(_ owner: SyncRoster.Device, collection: String, verified: SyncHead?) -> Bool {
        guard !owner.active, let last = owner.last?[collection], verified?.checkpoint == last else { return false }
        return verified?.complete == false
    }

    /// A7 and checkpoint floors share the same monotonicity rule.
    public static func dominates(_ candidate: [InputHead], floor: [InputHead], omittable: Set<String> = []) -> Bool {
        var byOwner: [String: InputHead] = [:]
        for head in candidate {
            guard byOwner.updateValue(head, forKey: head.owner) == nil else { return false }
        }
        return floor.allSatisfy { old in
            guard let new = byOwner[old.owner] else { return omittable.contains(old.owner) }
            return new.number > old.number || (new.number == old.number && new.hash == old.hash)
        }
    }

    public struct Authority: Sendable {
        public let chain: [Claim]
        public let validClaims: [String: Set<String>]
        public let checkpoints: [String: Checkpoint]
        public let orphaned: Set<String>
        package let restartConflict: Bool
        public var current: Claim? { chain.last }

        package init(chain: [Claim], validClaims: [String: Set<String>], checkpoints: [String: Checkpoint],
                     orphaned: Set<String>, restartConflict: Bool = false) {
            self.chain = chain
            self.validClaims = validClaims
            self.checkpoints = checkpoints
            self.orphaned = orphaned
            self.restartConflict = restartConflict
        }
    }

    /// A1 and A2. Valid losing branches are retained for handoff proof.
    public static func authority(claims: [Claim], checkpoints: [String: [Checkpoint]],
                                 manifests: [Manifest] = [], roster: SyncRosterPin,
                                 unavailableOwners: Set<String> = [], omittableInputs: Set<String> = [],
                                 unreadCheckpoints: Set<String> = [], verifiedRestartHistory: Set<String> = [],
                                 usageOwners: [String: InputOwner] = [:]) -> Authority {
        var revoked: [String: Int64] = [:]
        for (version, snapshot) in roster.history {
            for entry in snapshot.devices.values where !entry.active {
                revoked[entry.id] = min(revoked[entry.id] ?? version, version)
            }
        }
        return authority(claims: claims, checkpoints: checkpoints, manifests: manifests,
                         unavailableOwners: unavailableOwners, omittableInputs: omittableInputs, revokedAt: revoked,
                         unreadCheckpoints: unreadCheckpoints, verifiedRestartHistory: verifiedRestartHistory, usageOwners: usageOwners) {
            roster.latest?.devices[$0.publisher]?.kind == .full &&
                roster.history[$0.rosterVersion]?.devices[$0.publisher].map { $0.kind == .full && $0.active } == true
        }
    }

    package static func authority(claims: [Claim], checkpoints: [String: [Checkpoint]], manifests: [Manifest] = [],
                                  unavailableOwners: Set<String>, omittableInputs: Set<String> = [],
                                  revokedAt: [String: Int64], unreadCheckpoints: Set<String> = [], verifiedRestartHistory: Set<String> = [],
                                  usageOwners: [String: InputOwner] = [:], activeFullAtClaim: (Claim) -> Bool) -> Authority {
        // An unread revoked input can defer the floor without invalidating A1.
        let deferredInputs = omittableInputs.union(usageOwners.compactMap {
            $0.value.canOmit || ($0.value.revoked && !$0.value.verified) ? $0.key : nil
        })
        var valid: [String: Claim] = [:]
        var floors: [String: Checkpoint] = [:]
        var orphans = Set<String>()
        var manifestsByDigest: [String: Manifest] = [:]
        for manifest in manifests { manifestsByDigest[manifest.digest] = manifest }
        for claim in claims.sorted(by: { $0.epoch < $1.epoch }) {
            guard !unavailableOwners.contains(claim.publisher),
                  activeFullAtClaim(claim) else { continue }
            if let previous = claim.previous {
                guard let parent = valid[previous] else { orphans.insert(claim.digest); continue }
                guard parent.epoch + 1 == claim.epoch else { continue }
            }
            if claim.reason == "takeover" || claim.predecessorManifest != nil {
                let matching = checkpoints[claim.publisher, default: []].filter {
                    $0.verifies(claim: claim, predecessor: $0.predecessorManifest.flatMap { manifestsByDigest[$0] },
                                omittable: deferredInputs)
                }
                if matching.count == 1, let checkpoint = matching.first {
                    floors[claim.digest] = checkpoint
                } else if !unreadCheckpoints.contains(claim.digest) {
                    continue
                }
            }
            valid[claim.digest] = claim
        }
        let siblingsByParent = Dictionary(grouping: valid.values, by: \.previous)
        var chain: [Claim] = []
        while let siblings = siblingsByParent[chain.last?.digest],
              let next = siblings.filter({ claim in
                  guard let version = revokedAt[claim.publisher] else { return true }
                  return !siblings.contains { $0.digest != claim.digest && $0.rosterVersion >= version }
              }).min(by: {
                  $0.publisher == $1.publisher ? less($0.digest, $1.digest) : less($0.publisher, $1.publisher)
              }) {
            chain.append(next)
        }
        let byOwner = Dictionary(grouping: valid.values, by: \.publisher).mapValues { Set($0.map(\.digest)) }
        let roots = siblingsByParent[nil] ?? []
        let restartConflict = roots.contains { $0.reason == "restart" } && roots.contains { root in
            root.reason != "restart" && (verifiedRestartHistory.contains(root.digest) ||
                siblingsByParent[root.digest]?.contains { floors[$0.digest]?.predecessorManifest != nil } == true)
        }
        return Authority(chain: chain, validClaims: byOwner, checkpoints: floors, orphaned: orphans,
                         restartConflict: restartConflict)
    }

    package enum CreationAction: String {
        case initial, restart, wait
    }

    package static func creationAction(drained: Bool, requested: Bool, restartConfirmed: Bool,
                                       hasVisibleClaim: Bool, orphanOnly: Bool, previousStatistics: Bool) -> CreationAction {
        guard drained, requested, !hasVisibleClaim else { return .wait }
        if orphanOnly || previousStatistics { return restartConfirmed ? .restart : .wait }
        return .initial
    }

    public enum Acceptance: Sendable, Equatable {
        case accepted, wrongAuthority, resultMismatch, watermark, checkpointFloor, awaitingFloor, inputHashConflict, unsupportedVersion, missingInputOwner
    }

    /// A8 and the reader's A7 watermark. Pass an empty watermark to verify an
    /// otherwise valid predecessor before taking over.
    public static func acceptance(_ manifest: Manifest, owner: String, authority: Authority,
                                  days: [SyncJSON], states: [SyncJSON], previousInputs: [InputHead] = [],
                                  omittable: Set<String> = [], supportedVersion: Int64 = 1,
                                  revokedInputsPending: Bool = false, usageOwners: [String: InputOwner] = [:]) -> Acceptance {
        let inputs = manifestInputAcceptance(manifest, owner: owner, authority: authority, previousInputs: previousInputs,
            omittable: omittable, supportedVersion: supportedVersion, revokedInputsPending: revokedInputsPending,
            usageOwners: usageOwners)
        if inputs == .wrongAuthority || inputs == .unsupportedVersion { return inputs }
        guard manifest.dayCount == days.count, manifest.stateCount == states.count,
              days.allSatisfy({ (try? day($0)) != nil }), states.allSatisfy({ (try? state($0)) != nil }),
              (try? summaryDigest(days: days, states: states)) == manifest.summaryDigest else { return .resultMismatch }
        return inputs
    }

    /// The input half of A8 shared by the reader and the publication transport.
    /// The reader verifies result bytes, and the transport verifies its saved
    /// target against the owner's verified stream separately.
    static func manifestInputAcceptance(_ manifest: Manifest, owner: String, authority: Authority,
                                        previousInputs: [InputHead], omittable: Set<String>,
                                        supportedVersion: Int64 = 1, revokedInputsPending: Bool,
                                        usageOwners: [String: InputOwner]) -> Acceptance {
        guard let claim = authority.current, owner == claim.publisher, manifest.claim == claim.digest else { return .wrongAuthority }
        guard manifest.projectionVersion <= supportedVersion else { return .unsupportedVersion }
        let omittable = omittable.union(usageOwners.compactMap { $0.value.canOmit ? $0.key : nil })
        if revokedInputsPending { return .awaitingFloor }
        let present = Set(manifest.inputs.map(\.owner))
        let unread = Set(usageOwners.compactMap { $0.value.revoked && !$0.value.verified ? $0.key : nil })
        var seen: [String: [Int64: String]] = [:]
        var floors: [[InputHead]] = []
        for term in authority.chain {
            let checkpoint = authority.checkpoints[term.digest]
            if checkpoint == nil && (term.reason == "takeover" || term.predecessorManifest != nil) {
                return .awaitingFloor
            }
            let required = checkpoint?.requiredInputs ?? []
            if (required + (checkpoint?.predecessorInputs ?? [])).contains(where: { unread.contains($0.owner) }) {
                return .awaitingFloor
            }
            floors.append(required)
            for input in required {
                if let hash = seen[input.owner]?[input.number], hash != input.hash { return .inputHashConflict }
                seen[input.owner, default: [:]][input.number] = input.hash
            }
        }
        guard floors.allSatisfy({ dominates(manifest.inputs, floor: $0, omittable: omittable) }) else { return .checkpointFloor }
        if previousInputs.contains(where: { !present.contains($0.owner) && unread.contains($0.owner) }) {
            return .awaitingFloor
        }
        guard dominates(manifest.inputs, floor: previousInputs, omittable: omittable) else { return .watermark }
        guard usageOwners.allSatisfy({ !$0.value.isInput || present.contains($0.key) }) else { return .missingInputOwner }
        return .accepted
    }
}

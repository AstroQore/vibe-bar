import Foundation

extension SyncUsageSummary {
    public struct BindingEvidence: Sendable, Equatable {
        public let via: String
        public let subject: String
        public let writer: String
        public let hour: Int64
        public let start: Int64
        public let binding: String
        public let decisionDigest: String
        public let authorityClaim: String
        public let decisionDepth: Int64?
        public let superseded: [String]?

        public init(_ wire: SyncJSON) throws {
            let f = Fields(wire)
            via = try f.text("via", uuid)
            subject = try f.text("subject") { $0.hasPrefix("s-") && UsageSummaryInput.isSubjectID($0) }
            writer = try f.text("writer", uuid)
            hour = try f.checked("hour") { $0.text.flatMap(UsageSummaryInput.hourValue) }
            start = try f.checked("start") { $0.text.flatMap(UsageSummaryInput.hourValue) }
            binding = try f.text("binding") { $0 == "bind" || $0 == "reject" }
            decisionDigest = try f.text("decision_digest", digestText)
            authorityClaim = try f.text("authority_claim", digestText)
            decisionDepth = wire["decision"]?.number
            superseded = wire["resolves"]?.items?.compactMap(\.text)
            try syncRequire(start == hour, "usage_binding_start")
        }

        public init(_ decision: UsageSummaryInput.HandoffRecord) {
            via = decision.via
            subject = decision.subject
            writer = decision.writer
            hour = decision.hour
            start = decision.start
            binding = decision.binding
            decisionDigest = decision.digest
            authorityClaim = decision.authorityClaim
            decisionDepth = decision.decision
            superseded = decision.resolves
        }

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.payload == rhs.payload }

        public var payload: SyncJSON {
            .object(["via": .string(via), "subject": .string(subject), "writer": .string(writer),
                "hour": .string(UsageSummaryState.hourText(hour)), "start": .string(UsageSummaryState.hourText(start)),
                "binding": .string(binding), "decision_digest": .string(decisionDigest), "authority_claim": .string(authorityClaim)])
        }
    }

    public struct BindingReceipt: Sendable {
        public let owner: String
        public let attestedClaim: String
        public let evidence: BindingEvidence
        public let digest: String
        public let decision: Int64
        public let resolves: [String]

        public init(_ wire: SyncJSON, owner: String) throws {
            evidence = try BindingEvidence(wire)
            attestedClaim = try Fields(wire).text("attested_claim", digestText)
            self.owner = owner
            decision = try Fields(wire).number("decision", 1...SyncJSON.limit)
            resolves = try Fields(wire).texts("resolves", max: 16, sorted: false, digestText)
            try syncRequire((decision == 1 ? resolves.isEmpty : resolves.count >= 2) &&
                Set(resolves).count == resolves.count && !resolves.contains(evidence.decisionDigest), "usage_binding_references")
            digest = try SyncUsageSummary.digest(Kind.binding.label, wire)
            try syncRequire(wire["schema"] == .int(1) && wire["kind"] == .string(Kind.binding.rawValue) &&
                wire["id"] == .string("binding/\(evidence.subject)/\(evidence.decisionDigest)"), "invalid_identifier")
        }

        var proxy: UsageSummaryInput.HandoffRecord {
            .init(owner: owner, authorityClaim: evidence.authorityClaim, via: evidence.via,
                  subject: evidence.subject, writer: evidence.writer, binding: evidence.binding,
                  hour: evidence.hour, start: evidence.start, sequence: 1, previousWriter: nil,
                  decision: decision, resolves: resolves, markerHead: 0, markerHash: "", digest: evidence.decisionDigest)
        }
    }

    package static func writerRootAuthorized(_ root: UsageSummaryInput.SubjectRevision, head: Int64,
                                             claimHeads: [String: Int64], validClaims: [String: Set<String>]) -> Bool {
        guard root.origin == "writer", root.revision == 1, let claim = root.authorityClaim,
              validClaims[root.owner]?.contains(claim) == true, let published = claimHeads[claim] else { return false }
        return published >= 1 && published <= head
    }

    package static func bindEligible(subject: String, via: String, identities: [SyncJSON]) -> Bool {
        let subjects = Set(identities.compactMap { identity -> String? in
            guard identity["producer"]?.text == via, let workspace = identity["workspace"]?.text else { return nil }
            return subjectID(workspace: workspace, producer: via)
        })
        return subjects == [subject]
    }

    public static func handoffConflict(_ records: [UsageSummaryInput.HandoffRecord]) -> Bool {
        let perWriter = Dictionary(grouping: records, by: \.writer)
        return perWriter.values.contains { Set($0.map { "\($0.binding)|\($0.hour)" }).count > 1 }
            || Set(records.filter { $0.binding == "bind" }.map(\.writer)).count > 1
    }
}

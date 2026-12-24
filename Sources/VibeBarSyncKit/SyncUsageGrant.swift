import Foundation

extension SyncUsageSummary {
    public struct Consent: Sendable {
        public let owner: String
        public let subject: String
        public let root: String
        public let grant: String
        public let action: String
        public let withdrawal: String?
        public let digest: String
        public var streamHead: Int64? = nil

        public init(_ wire: SyncJSON, owner: String) throws {
            let fields = Fields(wire)
            subject = try fields.text("subject", Self.isLegacySubject)
            root = try fields.text("root", SyncUsageSummary.digestText)
            grant = try fields.text("grant", SyncUsageSummary.digestText)
            action = try fields.text("action") { $0 == "withdraw" || $0 == "restore" }
            if action == "restore" {
                withdrawal = try fields.text("withdrawal", SyncUsageSummary.digestText)
            } else {
                try syncRequire(wire["withdrawal"] == nil, "usage_consent_withdrawal")
                withdrawal = nil
            }
            try syncRequire(wire["schema"] == .int(1) && wire["kind"] == .string(Kind.consent.rawValue) &&
                            wire["id"] == .string("\(action)/\(subject)/\(grant)"), "invalid_identifier")
            self.owner = owner
            digest = try SyncUsageSummary.digest(Kind.consent.label, wire)
        }

        private static func isLegacySubject(_ text: String) -> Bool {
            text.hasPrefix("s-") && UsageSummaryInput.isSubjectID(text)
        }
    }

    public struct Grant: Sendable, Equatable {
        public enum Status: String, Sendable { case open, closed, conflict; case waiting = "pending" }
        public let root: String
        public let generation: String
        public let status: Status
        public let verifiedWithdrawals: Set<String>
        public var previousGenerations: Set<String> = []
    }

    package static func legacyRevisionOrdered(_ revision: UsageSummaryInput.SubjectRevision,
                                               root: UsageSummaryInput.SubjectRevision, records: [Consent]) -> Bool {
        guard revision.owner == root.importer, revision.subject == root.subject else { return false }
        guard let head = revision.streamHead else { return true }
        return !records.contains { record in
            guard let previous = record.streamHead else { return false }
            return record.action == "withdraw" && record.owner == revision.owner && record.root == root.digest &&
                record.subject == root.subject && record.grant == revision.grant && previous >= 1 && previous < head
        }
    }

    public static func resolveGrant(root: UsageSummaryInput.SubjectRevision, records: [Consent],
                                    fullOwners: Set<String>, closed: Set<String>) -> Grant {
        let scoped = records.filter { $0.root == root.digest && $0.subject == root.subject && fullOwners.contains($0.owner) }
        let byGrant = Dictionary(grouping: scoped, by: \.grant)
        var generation = root.digest
        var visited = Set<String>()
        while visited.insert(generation).inserted {
            let group = byGrant[generation] ?? []
            let withdrawn = Set(group.filter { $0.action == "withdraw" }.map(\.digest))
            let restores = group.filter { $0.action == "restore" && $0.owner == root.importer }
            let byDigest = Dictionary(restores.map { ($0.digest, $0) }, uniquingKeysWith: { first, _ in first })
            if byDigest.count > 1 {
                return Grant(root: root.digest, generation: generation, status: .conflict, verifiedWithdrawals: withdrawn, previousGenerations: visited.subtracting([generation]))
            }
            if let next = byDigest.values.first, next.withdrawal.map(withdrawn.contains) == true {
                generation = next.digest
                continue
            }
            let status: Grant.Status
            if !restores.isEmpty { status = .waiting }
            else if !withdrawn.isEmpty { status = .closed }
            else if closed.contains(generation) { status = .waiting }
            else { status = .open }
            return Grant(root: root.digest, generation: generation, status: status, verifiedWithdrawals: withdrawn, previousGenerations: visited.subtracting([generation]))
        }
        return Grant(root: root.digest, generation: generation, status: .waiting, verifiedWithdrawals: [])
    }
}

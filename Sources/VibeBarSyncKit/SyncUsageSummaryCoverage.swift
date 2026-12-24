extension SyncUsageSummary {
    /// A legacy feed is trusted only as a whole, at one verified visible head.
    public static func coverageMatches(_ coverage: UsageSummaryInput.Coverage, facts: [UsageSummaryInput.LegacyFact]) -> Bool {
        !coverage.hasRejectedPart && facts.count == coverage.factCount && Set(facts.map(\.lid)).count == facts.count &&
            factsDigest(facts) == coverage.factsDigest
    }

    public struct InputOwner: Sendable {
        public let revoked: Bool
        public let verified: Bool
        public let complete: Bool
        public let contributes: Bool

        public init(revoked: Bool, verified: Bool, complete: Bool, contributes: Bool) {
            self.revoked = revoked
            self.verified = verified
            self.complete = complete
            self.contributes = contributes
        }

        public var canOmit: Bool { revoked && verified && (!complete || !contributes) }
        public var isInput: Bool { verified && !canOmit }
    }

    public static func checkpointFloor(_ first: [InputHead], _ second: [InputHead],
                                       omittable: Set<String> = []) throws -> [InputHead] {
        var floor: [String: InputHead] = [:]
        for head in first + second where !omittable.contains(head.owner) {
            if let old = floor[head.owner] {
                if old.number > head.number { continue }
                try syncRequire(old.number != head.number || old.hash == head.hash, "input_hash_conflict")
            }
            floor[head.owner] = head
        }
        return floor.values.sorted { less($0.owner, $1.owner) }
    }
}

import Foundation

extension SyncStore {
    package func usageObservedWithdrawals(workspace: String) throws -> [String: String] {
        let saved = try metadata("usage_summary_withdrawals")
        var result: [String: String] = [:]
        let legacy = try metadata("usage_legacy_forwarding")
        if legacy?["workspace"] == .string(workspace) {
            for (subject, value) in legacy?["withdrawals"]?.dictionary ?? [:] { result[subject.text] = value.text }
        }
        if saved?["workspace"] == .string(workspace) {
            for (subject, value) in saved?["subjects"]?.dictionary ?? [:] { result[subject.text] = value.text }
        }
        return result
    }

    package func requireLegacyConsent(workspace: String, subject: String, observed: String?, generation: String? = nil) throws {
        try syncRequire(usageObservedWithdrawals(workspace: workspace)[subject] == observed, "legacy_sharing_changed")
        try requireLegacyGrant(workspace: workspace, generation: generation)
    }

    package func requireLegacyGrant(workspace: String, generation: String?) throws {
        let closed = try closedUsageGrants(workspace: workspace)
        try syncRequire(generation.map { !closed.contains($0) } ?? closed.isEmpty, "legacy_sharing_changed")
    }

    #if DEBUG
    package func hasUsageDecisionRecord(owner: String, key: Data) throws -> Bool {
        let rows = try db().all("""
            SELECT 1 FROM records WHERE collection=? AND owner=? AND key=? LIMIT 1
            """, [.text(SyncCollection.usageSummary), .text(owner), .bytes(key)])
        return !rows.isEmpty
    }
    #endif

    /// Observe effective withdrawals and resolve against the same durable
    /// latch used by the importer's forwarding gate.
    package func resolveUsageConsent(_ input: UsageSummaryInput, workspace: String, mark: UsageSummaryReadMark,
                                    includeDevice: Bool = false) throws -> UsageSummaryInput? {
        guard try usageSummaryReadMark(includeDevice: includeDevice) == mark,
              try metadata("configuration")?["workspace"] == .string(workspace) else { return nil }
        var evidenced = input
        evidenced.observedWithdrawals = try usageObservedWithdrawals(workspace: workspace)
        evidenced.closedGrants = try closedUsageGrants(workspace: workspace)
        return evidenced
    }
}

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

    package func requireLegacyConsent(workspace: String, subject: String, observed: String?) throws {
        try syncRequire(usageObservedWithdrawals(workspace: workspace)[subject] == observed, "legacy_sharing_changed")
    }

    package func recordUsageWithdrawal(workspace: String, subject: String, digest: String) throws {
        var withdrawals = try usageObservedWithdrawals(workspace: workspace)
        guard withdrawals[subject] != digest else { return }
        withdrawals[subject] = digest
        try setMetadata("usage_summary_withdrawals", .object([
            "workspace": .string(workspace),
            "subjects": .object(Dictionary(uniqueKeysWithValues: withdrawals.map { (SyncJSONKey($0.key), .string($0.value)) }))
        ]))
    }

    package func localUsageWithdrawalIntents(workspace: String) throws -> [String: SyncJSON] {
        let value = try metadata("usage_summary_withdrawal_intents")
        guard value?["workspace"] == .string(workspace) else { return [:] }
        return Dictionary(uniqueKeysWithValues: (value?["subjects"]?.dictionary ?? [:]).map { ($0.key.text, $0.value) })
    }

    package func recordLocalUsageWithdrawal(workspace: String, subject: String, digest: String, payload: SyncJSON) throws {
        let db = try db()
        try db.transaction {
            try recordUsageWithdrawal(workspace: workspace, subject: subject, digest: digest)
            var intents = try localUsageWithdrawalIntents(workspace: workspace)
            intents[subject] = payload
            try setMetadata("usage_summary_withdrawal_intents", .object([
                "workspace": .string(workspace),
                "subjects": .object(Dictionary(uniqueKeysWithValues: intents.map { (SyncJSONKey($0.key), $0.value) }))
            ]))
        }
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
        let selected = SyncUsageSummary.selectSubjects(evidenced)
        for (subject, chain) in selected.chains {
            guard let last = chain.last(where: { !$0.sharing }) else { continue }
            if let known = evidenced.observedWithdrawals[subject] {
                guard known == last.digest || chain.contains(where: { $0.sharing && $0.previous == known }) else { continue }
            }
            try recordUsageWithdrawal(workspace: workspace, subject: subject, digest: last.digest)
        }
        evidenced.observedWithdrawals = try usageObservedWithdrawals(workspace: workspace)
        return evidenced
    }
}

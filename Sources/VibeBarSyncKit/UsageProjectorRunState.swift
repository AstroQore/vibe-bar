import Foundation

/// A fresh claim always has a fresh key, including when its publisher held
/// an earlier term in the same workspace.
package struct UsageProjectorRunKey: Equatable, Sendable {
    package let workspace: String
    package let device: String
    package let claimDigest: String

    package init(workspace: String, device: String, claimDigest: String) {
        self.workspace = workspace
        self.device = device
        self.claimDigest = claimDigest
    }
}

/// Local projector bookkeeping. This type is never a sync payload.
package struct UsageProjectorRunState: Codable, Equatable, Sendable {
    package enum Inheritance: String, Codable, Sendable {
        case pending, inherited, unrecoverable
    }

    package struct Publication: Codable, Equatable, Sendable {
        package let inputs: [SyncUsageSummary.InputHead]
        package let summaryDigest: String
        package let configurationDigest: String
        package let acknowledgedBatches: [Int]

        package init(inputs: [SyncUsageSummary.InputHead], summaryDigest: String, configurationDigest: String,
                     acknowledgedBatches: [Int] = []) {
            self.inputs = inputs
            self.summaryDigest = summaryDigest
            self.configurationDigest = configurationDigest
            self.acknowledgedBatches = acknowledgedBatches
        }
    }

    package var fingerprints: [String: UsageSummaryFingerprint]
    package var scopeSnapshots: [String: [String]]
    package var inheritance: Inheritance
    package var unrecoverableThrough: String?
    package var publication: Publication?

    package init(fingerprints: [String: UsageSummaryFingerprint] = [:], scopeSnapshots: [String: [String]] = [:],
                 inheritance: Inheritance = .pending, unrecoverableThrough: String? = nil,
                 publication: Publication? = nil) {
        self.fingerprints = fingerprints
        self.scopeSnapshots = scopeSnapshots
        self.inheritance = inheritance
        self.unrecoverableThrough = unrecoverableThrough
        self.publication = publication
    }
}

extension SyncStore {
    package func usageProjectorRunState(for key: UsageProjectorRunKey) throws -> UsageProjectorRunState? {
        guard exists(), try matchesUsageProjectorIdentity(key) else { return nil }
        guard let bytes = try db().all("""
            SELECT body FROM usage_projector_runs WHERE workspace=? AND device=? AND claim=?
            """, Self.projectorBindings(key)).first?.first?.bytes else { return nil }
        return try JSONDecoder().decode(UsageProjectorRunState.self, from: bytes)
    }

    package func saveUsageProjectorRunState(_ state: UsageProjectorRunState, for key: UsageProjectorRunKey) throws {
        try syncRequire(matchesUsageProjectorIdentity(key), "usage_projector_identity")
        try syncRequire(UsageSummaryInput.isDigest(key.claimDigest), "usage_projector_claim")
        try db().run("INSERT OR REPLACE INTO usage_projector_runs VALUES (?,?,?,?)",
                     Self.projectorBindings(key) + [.bytes(JSONEncoder().encode(state))])
    }

    private func matchesUsageProjectorIdentity(_ key: UsageProjectorRunKey) throws -> Bool {
        let configuration = try metadata("configuration")
        return configuration?["workspace"]?.text == key.workspace && configuration?["device"]?.text == key.device
    }

    private static func projectorBindings(_ key: UsageProjectorRunKey) -> [SyncDatabase.Value] {
        [.text(key.workspace), .text(key.device), .text(key.claimDigest)]
    }
}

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

    package var fingerprints: [String: UsageSummaryFingerprint]
    package var scopeSnapshots: [String: [String]]
    package var inheritance: Inheritance
    package var unrecoverableThrough: String?

    package init(fingerprints: [String: UsageSummaryFingerprint] = [:], scopeSnapshots: [String: [String]] = [:],
                 inheritance: Inheritance = .pending, unrecoverableThrough: String? = nil) {
        self.fingerprints = fingerprints
        self.scopeSnapshots = scopeSnapshots
        self.inheritance = inheritance
        self.unrecoverableThrough = unrecoverableThrough
    }
}

package struct UsageProjectorPublication: Equatable, Sendable {
    package let inputs: [SyncUsageSummary.InputHead]
    package let summaryDigest: String
    package let configurationDigest: String
    package fileprivate(set) var acknowledgedRecords: [String: String]

    package init(inputs: [SyncUsageSummary.InputHead], summaryDigest: String, configurationDigest: String) {
        self.inputs = inputs
        self.summaryDigest = summaryDigest
        self.configurationDigest = configurationDigest
        self.acknowledgedRecords = [:]
    }
}

private struct ProjectorStateVersion: Decodable { let version: Int }

private struct StoredProjectorState: Codable {
    var version = 1
    let state: UsageProjectorRunState
}

private struct StoredProjectorPublication: Codable {
    struct Head: Codable {
        let owner: String
        let number: Int64
        let hash: String
        let observedThrough: Int64?
    }
    var version = 1
    let inputs: [Head]
    let summaryDigest: String
    let configurationDigest: String

    init(_ publication: UsageProjectorPublication) {
        inputs = publication.inputs.map { Head(owner: $0.owner, number: $0.number, hash: $0.hash, observedThrough: $0.observedThrough) }
        summaryDigest = publication.summaryDigest
        configurationDigest = publication.configurationDigest
    }
}

extension SyncStore {
    package func usageProjectorRunState(for key: UsageProjectorRunKey) throws -> UsageProjectorRunState? {
        guard exists(), try matchesUsageProjectorIdentity(key) else { return nil }
        guard let bytes = try db().all("""
            SELECT body FROM usage_projector_runs WHERE workspace=? AND device=? AND claim=?
            """, Self.projectorBindings(key)).first?.first?.bytes else { return nil }
        guard (try? JSONDecoder().decode(ProjectorStateVersion.self, from: bytes).version) == 1 else { return nil }
        return try JSONDecoder().decode(StoredProjectorState.self, from: bytes).state
    }

    package func saveUsageProjectorRunState(_ state: UsageProjectorRunState, for key: UsageProjectorRunKey) throws {
        try syncRequire(matchesUsageProjectorIdentity(key), "usage_projector_identity")
        try syncRequire(UsageSummaryInput.isDigest(key.claimDigest), "usage_projector_claim")
        try db().run("INSERT OR REPLACE INTO usage_projector_runs VALUES (?,?,?,?)",
                     Self.projectorBindings(key) + [.bytes(JSONEncoder().encode(StoredProjectorState(state: state)))])
    }

    package func usageProjectorPublication(for key: UsageProjectorRunKey) throws -> UsageProjectorPublication? {
        guard exists(), try matchesUsageProjectorIdentity(key), let stored = try storedPublication(key) else { return nil }
        var result = UsageProjectorPublication(inputs: stored.inputs.map {
            SyncUsageSummary.InputHead(owner: $0.owner, checkpoint: SyncCheckpoint(number: $0.number, hash: $0.hash),
                                       observedThrough: $0.observedThrough)
        }, summaryDigest: stored.summaryDigest, configurationDigest: stored.configurationDigest)
        try db().rows("""
            SELECT record_id,digest FROM usage_projector_acknowledged WHERE workspace=? AND device=? AND claim=?
            """, Self.projectorBindings(key)) { row in
            if let id = row[0].text, let digest = row[1].text { result.acknowledgedRecords[id] = digest }
        }
        return result
    }

    package func saveUsageProjectorPublication(_ publication: UsageProjectorPublication, for key: UsageProjectorRunKey) throws {
        try validateProjectorKey(key)
        let stored = StoredProjectorPublication(publication)
        if let previous = try storedPublication(key), matches(previous, publication) { return }
        let db = try db()
        let bindings = Self.projectorBindings(key)
        // A new target replans against what the Relay has already confirmed.
        try db.run("INSERT OR REPLACE INTO usage_projector_publications VALUES (?,?,?,?)",
                   bindings + [.bytes(JSONEncoder().encode(stored))])
    }

    package func acknowledgeUsageProjectorRecords(_ records: [String: String], removedRecordIDs: Set<String> = [],
                                                  publication: UsageProjectorPublication,
                                                  for key: UsageProjectorRunKey) throws {
        try validateProjectorKey(key)
        guard let previous = try storedPublication(key), matches(previous, publication) else {
            throw SyncProtocolError("usage_projector_publication_changed")
        }
        let db = try db()
        let bindings = Self.projectorBindings(key)
        try db.transaction {
            for (id, digest) in records {
                try db.run("INSERT OR REPLACE INTO usage_projector_acknowledged VALUES (?,?,?,?,?)",
                           bindings + [.text(id), .text(digest)])
            }
            for id in removedRecordIDs {
                try db.run("""
                    DELETE FROM usage_projector_acknowledged WHERE workspace=? AND device=? AND claim=? AND record_id=?
                    """, bindings + [.text(id)])
            }
        }
    }

    package func deleteUsageProjectorRun(for key: UsageProjectorRunKey) throws {
        try validateProjectorKey(key)
        let db = try db()
        try db.transaction {
            for table in ["usage_projector_acknowledged", "usage_projector_publications", "usage_projector_runs"] {
                try db.run("DELETE FROM \(table) WHERE workspace=? AND device=? AND claim=?", Self.projectorBindings(key))
            }
        }
    }

    private func validateProjectorKey(_ key: UsageProjectorRunKey) throws {
        try syncRequire(matchesUsageProjectorIdentity(key), "usage_projector_identity")
        try syncRequire(UsageSummaryInput.isDigest(key.claimDigest), "usage_projector_claim")
    }

    private func storedPublication(_ key: UsageProjectorRunKey) throws -> StoredProjectorPublication? {
        guard let bytes = try db().all("""
            SELECT body FROM usage_projector_publications WHERE workspace=? AND device=? AND claim=?
            """, Self.projectorBindings(key)).first?.first?.bytes,
            (try? JSONDecoder().decode(ProjectorStateVersion.self, from: bytes).version) == 1 else { return nil }
        return try JSONDecoder().decode(StoredProjectorPublication.self, from: bytes)
    }

    private func matches(_ stored: StoredProjectorPublication, _ publication: UsageProjectorPublication) -> Bool {
        stored.summaryDigest == publication.summaryDigest && stored.configurationDigest == publication.configurationDigest
            && stored.inputs.count == publication.inputs.count
            && zip(stored.inputs, publication.inputs).allSatisfy {
                $0.owner == $1.owner && $0.number == $1.number && $0.hash == $1.hash
                    && $0.observedThrough == $1.observedThrough
            }
    }

    private func matchesUsageProjectorIdentity(_ key: UsageProjectorRunKey) throws -> Bool {
        let configuration = try metadata("configuration")
        return configuration?["workspace"]?.text == key.workspace && configuration?["device"]?.text == key.device
    }

    private static func projectorBindings(_ key: UsageProjectorRunKey) -> [SyncDatabase.Value] {
        [.text(key.workspace), .text(key.device), .text(key.claimDigest)]
    }
}

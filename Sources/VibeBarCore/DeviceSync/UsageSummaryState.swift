import Foundation

/// All amounts use signed micro-USD. Day strings are published civil labels.
public struct SharedUsageState: Sendable, Equatable {
    public enum Badge: Sendable, Equatable { case current, catchingUp, offline, attention, failed }
    public enum Action: Sendable, Equatable {
        case retry, takeOver, reviewPrice, reviewLoss, answer, updateApp, useLocal, waitForOwner(String)
    }
    public enum Problem: Sendable, Equatable {
        case storage, conflict, missingEvidence, unsupported, decision, price, loss, removed, failure(String)
    }
    public struct Notice: Sendable, Equatable {
        public let problem: Problem
        public let action: Action
    }
    public struct Machine: Sendable, Equatable, Identifiable {
        public enum Sharing: Sendable, Equatable { case localOnly, sharing, withdrawn, paused }
        public let id: String
        public let workspace: UUID
        public let producer: UUID
        public let name: String
        public let importer: String?
        public let sharing: Sharing
    }
    public struct Question: Sendable, Equatable {
        public let subject: String
        public let writer: String
        public let from: Int64
    }
    public internal(set) var revision: UInt64 = 0
    public let available: Bool
    public internal(set) var localDevice: String?
    public internal(set) var enabled = false
    public internal(set) var publisher: String?
    public internal(set) var publisherName: String?
    public internal(set) var isPublisher = false
    public internal(set) var generatedAt: Date?
    public internal(set) var badge: Badge = .catchingUp
    public internal(set) var notice: Notice?
    public internal(set) var machines: [Machine] = []
    public internal(set) var questions: [Question] = []
    public internal(set) var incomplete: Set<String> = []
    public internal(set) var nextRetry: Date?
    public static let unavailable = Self(available: false)
}

public enum SharedUsageResult: Equatable, Sendable {
    public struct Price: Equatable, Sendable {
        public let from: String?
        public let previousMicros: Int64
        public let proposedMicros: Int64
        public let priceEffect: Int64?
        public let otherEffect: Int64
        public internal(set) var partial = false
        public internal(set) var dailyAmountsChanged = false
    }
    case completed
    case confirmPrice(UUID, Price)
    case confirmLoss(UUID, through: String?)
    case catchingUp
    case failed(String)
}

extension DeviceSyncEngine {
    func summaryIdentity() throws -> (String, String) {
        guard let current = context, current.configuration.phase == .member,
              current.pin?.latest?.devices[current.device]?.active == true else {
            throw UsageAuthoritySnapshotError.notMember
        }
        try Self.requireFull(current)
        return (current.workspace, current.device)
    }

    func setSummaryEnabled(_ enabled: Bool, availability: UsageSummaryAvailability) async throws {
        guard availability.available else { throw SyncProtocolError("usage_unavailable") }
        if !enabled {
            let scope = usageSummaryScope
            let identity = try? summaryIdentity()
            usageSummaryScope = nil
            usageClaimRetry = nil
            publicationPrice = nil
            await store.closeUsageReadConnections()
            // stop() discards the engine context. The persisted membership
            // still identifies the local preference after a privacy pause.
            let config = try await store.metadata("configuration")
            guard let workspace = scope?.workspace ?? identity?.0 ?? config?["workspace"]?.text,
                  let owner = scope?.owner ?? identity?.1 ?? config?["device"]?.text else {
                throw SyncProtocolError("usage_disable_identity_missing")
            }
            try await store.setMetadata("usage_enabled/\(workspace)/\(owner)", .bool(false))
            return
        }
        let (workspace, owner) = try summaryIdentity()
        if try await summaryExplicitlyDisabled() {
            // Settle an interrupted envelope while its no-replay fence still applies.
            try await exclusive { try await flush("usage") }
        }
        try await store.setMetadata("usage_enabled/\(workspace)/\(owner)", .bool(true))
        guard context?.workspace == workspace, context?.device == owner else { throw UsageAuthoritySnapshotError.changing }
        usageAvailability = availability
        usageSummaryScope = (workspace, owner)
        usageAuthorityReadsPaused = false
        try await ensureCurrentCollections()
    }

    func restoreSummary(_ availability: UsageSummaryAvailability, localOnly: Bool = false) async throws -> Bool {
        guard availability.available else { return false }
        let (workspace, owner) = try summaryIdentity()
        if legacyUsageEnabled { return true }
        guard try await store.metadata("usage_enabled/\(workspace)/\(owner)") == .bool(true) else { return false }
        if localOnly {
            guard context?.workspace == workspace, context?.device == owner else { throw UsageAuthoritySnapshotError.changing }
            usageAvailability = availability
            usageSummaryScope = (workspace, owner)
        } else {
            try await setSummaryEnabled(true, availability: availability)
        }
        return true
    }

    func summaryDecisions(_ now: Int64) async throws -> UsageDecisionState {
        guard legacyUsageEnabled, let current = context else { throw UsageAuthoritySnapshotError.notMember }
        return try await usageDecisionState(current, now: now, allowMissingAccepted: true)
    }
}

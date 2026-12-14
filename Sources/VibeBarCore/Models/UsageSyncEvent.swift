import Foundation

/// A locally stored detail event ready for the sync layer to project.
public struct UsageSyncEvent: Sendable, Equatable {
    public let date: Date
    public let harness: Harness
    public let model: String
    public let sessionId: String?
    public let freshInput: Int64
    public let output: Int64
    public let cacheRead: Int64
    public let cacheCreation: Int64
    public let cacheCreation1h: Int64
    public let reportedCostMicros: Int64?
    let accountedCostMicros: Int64?
    let sourceDay: String
    public let serviceTier: String?
    public let status: UsageRequestStatus?
    public let projectPath: String?
    public let nativeIdentity: UsageNativeIdentity?
    public let parserVersion: Int
}

public struct UsageSyncPage: Sendable {
    public let events: [UsageSyncEvent]
    /// Continue with the same bounds until this cursor is nil, even after a
    /// page of account-wide rows returned no per-device events.
    public let nextCursor: UsageRequestCursor?
}

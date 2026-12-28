import Foundation

/// Shipping policy. Neither settings nor an environment variable can enable it.
public struct UsageSummaryAvailability: Sendable, Equatable {
    public let available: Bool
    private init(_ enabled: Bool) { available = enabled }
    public static let production = Self(false)
    #if DEBUG
    package static let testing = Self(true)
    #endif
}

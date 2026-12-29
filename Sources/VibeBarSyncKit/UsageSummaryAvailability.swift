import Foundation

/// This compiled policy is also the marker checked by the packaging scripts.
/// No preference or environment variable can turn a standard build into a trial.
public struct UsageSummaryAvailability: Sendable, Equatable {
    private let marker: String
    private init(_ marker: String) { self.marker = marker }

    public var available: Bool { isTrial || marker == "test" }
    public var isTrial: Bool { marker.hasSuffix(".trial") }
    public var versionSuffix: String { isTrial ? " Trial" : "" }

    #if VIBEBAR_SHARED_TOTALS_TRIAL
    public static let production = Self("VibeBar.SharedTotals.Build.trial")
    #else
    public static let production = Self("VibeBar.SharedTotals.Build.standard")
    #endif

    #if DEBUG
    package static let testing = Self("test")
    #endif
}

import Foundation

/// The user's choices for quota alerts (system notifications).
///
/// Off by default: a settings file written before alerts existed decodes to
/// "off", and nothing ever asks macOS for notification permission until the
/// user turns the switch on in Settings. What was already said lives in
/// `~/.vibebar/quota_alert_state.json` (`QuotaAlertStateStore`), never here —
/// it changes on refreshes, and every `AppSettings` write fans out to every
/// subscriber. These values change only when the user edits them.
public struct QuotaAlertSettings: Codable, Equatable, Sendable {
    public static let `default` = QuotaAlertSettings()

    /// Master switch.
    public var enabled: Bool

    /// "A window has reached N% used." One alert per window, threshold and
    /// cycle; several thresholds crossed by one read say only the highest.
    public var usageThresholdsEnabled: Bool
    /// Used percentages, ascending, each in 1...100.
    public var usageThresholds: [Int]

    /// "A long window renews soon with much of it unused." Weekly and longer
    /// windows only; the 5-hour window renews too often to be news.
    public var unusedBeforeResetEnabled: Bool
    public var unusedBeforeResetLeadHours: Int
    /// Minimum remaining percent for the reminder to be worth sending.
    public var unusedBeforeResetMinimumRemainingPercent: Int

    /// "Reset credits expire soon."
    public var resetCreditExpiryEnabled: Bool
    public var resetCreditExpiryLeadHours: Int

    /// "A balance fell to the amount you chose." Only providers that report
    /// a dollar balance (Codex credits, OpenRouter, Ollama). Off by default.
    public var lowBalanceEnabled: Bool
    public var lowBalanceThresholdUSD: Double

    /// `ToolType` raw values whose alerts are muted. Raw strings, so a tool
    /// a newer build added survives a round trip through this one.
    public var mutedTools: [String]

    public static let defaultUsageThresholds = [80, 95]
    public static let leadHoursRange = 1...336
    public static let maximumThresholdCount = 4

    public init(
        enabled: Bool = false,
        usageThresholdsEnabled: Bool = true,
        usageThresholds: [Int] = QuotaAlertSettings.defaultUsageThresholds,
        unusedBeforeResetEnabled: Bool = true,
        unusedBeforeResetLeadHours: Int = 24,
        unusedBeforeResetMinimumRemainingPercent: Int = 50,
        resetCreditExpiryEnabled: Bool = true,
        resetCreditExpiryLeadHours: Int = 48,
        lowBalanceEnabled: Bool = false,
        lowBalanceThresholdUSD: Double = 5,
        mutedTools: [String] = []
    ) {
        self.enabled = enabled
        self.usageThresholdsEnabled = usageThresholdsEnabled
        self.usageThresholds = Self.normalizedThresholds(usageThresholds)
        self.unusedBeforeResetEnabled = unusedBeforeResetEnabled
        self.unusedBeforeResetLeadHours = Self.clampedLead(unusedBeforeResetLeadHours)
        self.unusedBeforeResetMinimumRemainingPercent = min(100, max(1, unusedBeforeResetMinimumRemainingPercent))
        self.resetCreditExpiryEnabled = resetCreditExpiryEnabled
        self.resetCreditExpiryLeadHours = Self.clampedLead(resetCreditExpiryLeadHours)
        self.lowBalanceEnabled = lowBalanceEnabled
        self.lowBalanceThresholdUSD = lowBalanceThresholdUSD.isFinite ? max(0, lowBalanceThresholdUSD) : 5
        self.mutedTools = Self.normalizedMutedTools(mutedTools)
    }

    /// Sorted, unique, in 1...100, at most `maximumThresholdCount`.
    public static func normalizedThresholds(_ raw: [Int]) -> [Int] {
        Array(Set(raw.filter { (1...100).contains($0) }).sorted().prefix(maximumThresholdCount))
    }

    static func clampedLead(_ hours: Int) -> Int {
        min(leadHoursRange.upperBound, max(leadHoursRange.lowerBound, hours))
    }

    static func normalizedMutedTools(_ raw: [String]) -> [String] {
        Array(Set(raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
    }

    public func isMuted(_ tool: ToolType) -> Bool {
        mutedTools.contains(tool.rawValue)
    }

    public mutating func setMuted(_ tool: ToolType, _ muted: Bool) {
        var set = Set(mutedTools)
        if muted { set.insert(tool.rawValue) } else { set.remove(tool.rawValue) }
        mutedTools = Self.normalizedMutedTools(Array(set))
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case usageThresholdsEnabled
        case usageThresholds
        case unusedBeforeResetEnabled
        case unusedBeforeResetLeadHours
        case unusedBeforeResetMinimumRemainingPercent
        case resetCreditExpiryEnabled
        case resetCreditExpiryLeadHours
        case lowBalanceEnabled
        case lowBalanceThresholdUSD
        case mutedTools
    }

    /// Lossy per field: one value a newer client wrote in a shape this build
    /// cannot read costs that value, not the whole group.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            ((try? c.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
        }
        self.init(
            enabled: value(.enabled, d.enabled),
            usageThresholdsEnabled: value(.usageThresholdsEnabled, d.usageThresholdsEnabled),
            usageThresholds: value(.usageThresholds, d.usageThresholds),
            unusedBeforeResetEnabled: value(.unusedBeforeResetEnabled, d.unusedBeforeResetEnabled),
            unusedBeforeResetLeadHours: value(.unusedBeforeResetLeadHours, d.unusedBeforeResetLeadHours),
            unusedBeforeResetMinimumRemainingPercent: value(
                .unusedBeforeResetMinimumRemainingPercent, d.unusedBeforeResetMinimumRemainingPercent
            ),
            resetCreditExpiryEnabled: value(.resetCreditExpiryEnabled, d.resetCreditExpiryEnabled),
            resetCreditExpiryLeadHours: value(.resetCreditExpiryLeadHours, d.resetCreditExpiryLeadHours),
            lowBalanceEnabled: value(.lowBalanceEnabled, d.lowBalanceEnabled),
            lowBalanceThresholdUSD: value(.lowBalanceThresholdUSD, d.lowBalanceThresholdUSD),
            mutedTools: value(.mutedTools, d.mutedTools)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(usageThresholdsEnabled, forKey: .usageThresholdsEnabled)
        try c.encode(Self.normalizedThresholds(usageThresholds), forKey: .usageThresholds)
        try c.encode(unusedBeforeResetEnabled, forKey: .unusedBeforeResetEnabled)
        try c.encode(unusedBeforeResetLeadHours, forKey: .unusedBeforeResetLeadHours)
        try c.encode(unusedBeforeResetMinimumRemainingPercent, forKey: .unusedBeforeResetMinimumRemainingPercent)
        try c.encode(resetCreditExpiryEnabled, forKey: .resetCreditExpiryEnabled)
        try c.encode(resetCreditExpiryLeadHours, forKey: .resetCreditExpiryLeadHours)
        try c.encode(lowBalanceEnabled, forKey: .lowBalanceEnabled)
        try c.encode(lowBalanceThresholdUSD, forKey: .lowBalanceThresholdUSD)
        try c.encode(Self.normalizedMutedTools(mutedTools), forKey: .mutedTools)
    }
}

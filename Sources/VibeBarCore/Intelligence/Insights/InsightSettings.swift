import Foundation

// The model layer's applications: small, narrow judgements the code asks
// for when its own rules run out. Each application has a purpose (counted
// and logged by `ModelGateway` like any other caller), a fixed data class,
// and a switch of its own that is off by default. Every application works
// without a model; the model only refines what the rules could not settle.

/// One application of the model layer. The raw value is the
/// `ModelCallPurpose.purpose` string the gateway logs and counts.
public enum InsightPurpose: String, CaseIterable, Codable, Sendable {
    /// "Which sessions are waiting for me": the last assistant message,
    /// truncated, when the session's structure alone cannot say whether the
    /// agent asked something or finished.
    case sessionStatus = "insights.sessionStatus"
    /// "Where does the money go": a work category from a session's metadata.
    case workCategory = "insights.workCategory"
    /// Skill diagnostics: whether two skill descriptions point at the same
    /// kind of request.
    case skillOverlap = "insights.skillOverlap"
    /// Which known project a session started outside any project belongs to.
    case projectAttribution = "insights.projectAttribution"
    /// The memory engine's decision seam (`MemoryJudge`).
    case memoryJudge = "memory.judge"
    /// The memory engine's embedding seam (`MemoryEmbedder`).
    case memoryEmbed = "memory.embed"

    /// What the call carries off the Mac. Fixed per purpose, never chosen by
    /// a call site.
    public var dataClass: ModelDataClass {
        switch self {
        case .sessionStatus: .sessionExcerpt
        case .workCategory, .skillOverlap, .projectAttribution: .metadataOnly
        case .memoryJudge, .memoryEmbed: .memoryNote
        }
    }

    public var callPurpose: ModelCallPurpose {
        ModelCallPurpose(purpose: rawValue, dataClass: dataClass)
    }
}

/// The applications' switches and their shared daily cap, persisted inside
/// `ModelEndpointSettings` (`modelEndpoints.insights` in `settings.json`).
///
/// Every switch is off by default. A switch turns its application on as a
/// whole — the rule-based part included; whether the application may also
/// ask a model is decided by the model layer's own switches (master switch,
/// route, data class) on every call.
public struct ModelInsightSettings: Codable, Equatable, Sendable {
    public static let `default` = ModelInsightSettings()
    public static let dailyRequestLimitRange = 1...1_000

    /// Session status ("waiting for me") on the Sessions page.
    public var sessionStatusEnabled: Bool
    /// A notification when a session moves from running to waiting for the
    /// user. Separate from the status switch and off by default.
    public var turnEndNotificationsEnabled: Bool
    /// Work categories and the spend-by-category card.
    public var workCategoriesEnabled: Bool
    /// The Skills page's diagnostics section.
    public var skillDiagnosticsEnabled: Bool
    /// Project suggestions for sessions started outside any project.
    public var projectAttributionEnabled: Bool
    /// Lets the memory engine use the decision model (`memoryNote` class).
    public var memoryModelEnabled: Bool
    /// Requests per purpose per local day, on top of the gateway's own
    /// request and token budgets.
    public var dailyRequestLimitPerPurpose: Int

    public init(
        sessionStatusEnabled: Bool = false,
        turnEndNotificationsEnabled: Bool = false,
        workCategoriesEnabled: Bool = false,
        skillDiagnosticsEnabled: Bool = false,
        projectAttributionEnabled: Bool = false,
        memoryModelEnabled: Bool = false,
        dailyRequestLimitPerPurpose: Int = 40
    ) {
        self.sessionStatusEnabled = sessionStatusEnabled
        self.turnEndNotificationsEnabled = turnEndNotificationsEnabled
        self.workCategoriesEnabled = workCategoriesEnabled
        self.skillDiagnosticsEnabled = skillDiagnosticsEnabled
        self.projectAttributionEnabled = projectAttributionEnabled
        self.memoryModelEnabled = memoryModelEnabled
        self.dailyRequestLimitPerPurpose = min(
            max(dailyRequestLimitPerPurpose, Self.dailyRequestLimitRange.lowerBound),
            Self.dailyRequestLimitRange.upperBound
        )
    }

    /// Whether the application behind `purpose` is switched on.
    public func isEnabled(_ purpose: InsightPurpose) -> Bool {
        switch purpose {
        // Turn-end notifications are decided by the same status judgement,
        // so either switch enables the purpose (data class and cap still apply).
        case .sessionStatus: sessionStatusEnabled || turnEndNotificationsEnabled
        case .workCategory: workCategoriesEnabled
        case .skillOverlap: skillDiagnosticsEnabled
        case .projectAttribution: projectAttributionEnabled
        case .memoryJudge, .memoryEmbed: memoryModelEnabled
        }
    }

    private enum CodingKeys: String, CodingKey {
        case sessionStatusEnabled, turnEndNotificationsEnabled, workCategoriesEnabled
        case skillDiagnosticsEnabled, projectAttributionEnabled, memoryModelEnabled
        case dailyRequestLimitPerPurpose
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = Self.default
        self.init(
            sessionStatusEnabled: c.lenient(Bool.self, .sessionStatusEnabled, false),
            turnEndNotificationsEnabled: c.lenient(Bool.self, .turnEndNotificationsEnabled, false),
            workCategoriesEnabled: c.lenient(Bool.self, .workCategoriesEnabled, false),
            skillDiagnosticsEnabled: c.lenient(Bool.self, .skillDiagnosticsEnabled, false),
            projectAttributionEnabled: c.lenient(Bool.self, .projectAttributionEnabled, false),
            memoryModelEnabled: c.lenient(Bool.self, .memoryModelEnabled, false),
            dailyRequestLimitPerPurpose: c.lenient(Int.self, .dailyRequestLimitPerPurpose, fallback.dailyRequestLimitPerPurpose)
        )
    }
}

/// Every confidence threshold the applications use, in one place.
///
/// A model answer is taken only at or above `modelAnswer`; below it the
/// application keeps its rule result and shows it as uncertain. Rule results
/// carry the confidence their rule earned, and anything under `display` is
/// shown as "uncertain" rather than as a conclusion.
public enum InsightConfidence {
    /// The least a result needs to be shown as a conclusion.
    public static let display = 0.6
    /// The least a model's top probability needs to replace a rule result.
    public static let modelAnswer = 0.6
    /// A structural fact (a write seconds ago, an aborted turn).
    public static let ruleDefinite = 0.9
    /// A strong structural pattern (a pending call on an idle log).
    public static let ruleLikely = 0.7
    /// A rule that found something but not enough to conclude.
    public static let ruleWeak = 0.45
    /// A Noul's yes probability at which two skills are reported as
    /// overlapping.
    public static let overlapYes = 0.7
    /// Text similarity at which two skill descriptions overlap without
    /// asking a model.
    public static let overlapTextSimilarity = 0.6
    /// Text similarity at which a pair is worth asking a model about.
    public static let overlapCandidateSimilarity = 0.25

    public static func isUncertain(_ confidence: Double) -> Bool {
        confidence < display
    }
}

/// Where a result came from.
public enum InsightSource: String, Codable, Sendable, Hashable {
    case rule
    case model
}

extension ModelGatewayEnvironment {
    /// A cheap synchronous answer to "could `purpose` reach a decision model
    /// right now": the master switch, a decision route, the purpose's data
    /// class and its application switch, privacy and demo mode. Reads no key
    /// and sends nothing; the gateway checks all of it again per request.
    public func allowsDecision(for purpose: InsightPurpose, demoMode: Bool = DemoMode.isEnabled) -> Bool {
        guard !demoMode, !privacyModeEnabled, settings.enabled,
              settings.insights.isEnabled(purpose),
              settings.permittedDataClasses.contains(purpose.dataClass)
        else { return false }
        return settings.decisionProvider(id: settings.routing.decisionProviderID) != nil
    }
}

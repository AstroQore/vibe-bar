import Foundation
import VibeBarCore

/// Picks the catalogue string (or SF Symbol) for a session intelligence
/// value — attention state, work category, suggestion reason, skill finding
/// or feature. Every string comes from `L10n`; this only chooses the key.
enum SessionInsightLabels {
    static func status(_ state: SessionAttentionState) -> String {
        switch state {
        case .waitingReply: L10n.Workbench.Sessions.Insights.Status.waitingReply
        case .waitingApproval: L10n.Workbench.Sessions.Insights.Status.waitingApproval
        case .running: L10n.Workbench.Sessions.Insights.Status.running
        case .ended: L10n.Workbench.Sessions.Insights.Status.ended
        case .error: L10n.Workbench.Sessions.Insights.Status.error
        }
    }

    static func statusSymbol(_ state: SessionAttentionState) -> String {
        switch state {
        case .waitingReply: "bubble.left.and.exclamationmark.bubble.right"
        case .waitingApproval: "hand.raised"
        case .running: "circle.dotted"
        case .ended: "checkmark.circle"
        case .error: "exclamationmark.triangle"
        }
    }

    static func category(_ category: SessionWorkCategory?) -> String {
        switch category {
        case .feature: L10n.Workbench.Sessions.Insights.Category.feature
        case .bugFix: L10n.Workbench.Sessions.Insights.Category.bugFix
        case .refactor: L10n.Workbench.Sessions.Insights.Category.refactor
        case .research: L10n.Workbench.Sessions.Insights.Category.research
        case .ops: L10n.Workbench.Sessions.Insights.Category.ops
        case .writing: L10n.Workbench.Sessions.Insights.Category.writing
        case .other: L10n.Workbench.Sessions.Insights.Category.other
        case nil: L10n.Workbench.Sessions.Insights.Status.uncertain
        }
    }

    static func reason(_ reason: ProjectAttributionSuggestion.Reason) -> String {
        switch reason {
        case .pathInside: L10n.Workbench.Sessions.Insights.Project.Reason.pathInside
        case .nameMentioned: L10n.Workbench.Sessions.Insights.Project.Reason.nameMentioned
        case .model: L10n.Workbench.Sessions.Insights.Project.Reason.model
        }
    }

    static func finding(_ kind: SkillFinding.Kind) -> String {
        switch kind {
        case let .neverTriggered(days):
            L10n.Workbench.Skills.Diagnostics.Finding.neverTriggered(days: days)
        case let .overlaps(other):
            L10n.Workbench.Skills.Diagnostics.Finding.overlaps(skill: other)
        case let .descriptionTooLong(characters):
            L10n.Workbench.Skills.Diagnostics.Finding.descriptionTooLong(characters: characters)
        case .missingTrigger:
            L10n.Workbench.Skills.Diagnostics.Finding.missingTrigger
        case let .oftenAbandoned(abandoned, triggered):
            L10n.Workbench.Skills.Diagnostics.Finding.oftenAbandoned(triggered: triggered, abandoned: abandoned)
        }
    }

    static func feature(_ purpose: InsightPurpose) -> String {
        switch purpose {
        case .sessionStatus: L10n.Settings.Models.Insights.sessionStatus
        case .workCategory: L10n.Settings.Models.Insights.workCategory
        case .skillOverlap: L10n.Workbench.Skills.Diagnostics.title
        case .projectAttribution: L10n.Settings.Models.Insights.projectAttribution
        case .memoryJudge, .memoryEmbed: L10n.Settings.Models.Insights.memory
        }
    }

    static func sends(_ purpose: InsightPurpose) -> String {
        switch purpose {
        case .sessionStatus: L10n.Settings.Models.Insights.Sends.sessionStatus
        case .workCategory: L10n.Settings.Models.Insights.Sends.workCategory
        case .skillOverlap: L10n.Settings.Models.Insights.Sends.skillOverlap
        case .projectAttribution: L10n.Settings.Models.Insights.Sends.projectAttribution
        case .memoryJudge, .memoryEmbed: L10n.Settings.Models.Insights.Sends.memory
        }
    }

    static func notificationTitle(harness: String, state: SessionAttentionState) -> String {
        state == .waitingApproval
            ? L10n.Session.Notification.waitingApproval(harness: harness)
            : L10n.Session.Notification.waitingReply(harness: harness)
    }
}

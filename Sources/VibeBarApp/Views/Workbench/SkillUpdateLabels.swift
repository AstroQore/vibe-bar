import Foundation
import VibeBarCore

/// Picks the catalogue string for a Skills update state that has more than
/// one wording. Every string comes from `L10n`; this only chooses the key.
enum SkillUpdateLabels {
    static func unavailableHelp(_ reason: SkillUpdateUnavailableReason) -> String {
        switch reason {
        case .sourceUnknown: return L10n.Workbench.Skills.Badge.UnavailableHelp.sourceUnknown
        case .localCopyUnreadable: return L10n.Workbench.Skills.Badge.UnavailableHelp.localCopyUnreadable
        case .network: return L10n.Workbench.Skills.Badge.UnavailableHelp.network
        case .repositoryUnreachable: return L10n.Workbench.Skills.Badge.UnavailableHelp.repositoryUnreachable
        case let .rateLimited(retryAfter):
            guard let retryAfter else { return L10n.Workbench.Skills.Badge.UnavailableHelp.rateLimited }
            return L10n.Workbench.Skills.Badge.UnavailableHelp.rateLimitedUntil(
                time: AppLocale.string(retryAfter, dateStyle: .none, timeStyle: .short)
            )
        }
    }

    static func notApplicableHelp(_ eligibility: SkillUpstreamEligibility) -> String {
        switch eligibility {
        case .linked: L10n.Workbench.Skills.Update.notApplicableLinked
        case .noSource, .tracked: L10n.Workbench.Skills.Update.notApplicableLocal
        }
    }

    static func lastChecked(_ date: Date?) -> String {
        guard let date else { return L10n.Workbench.Skills.Update.neverChecked }
        return L10n.Workbench.Skills.Update.lastChecked(
            when: AppLocale.relativeDateTimeFormatter().localizedString(for: date, relativeTo: Date())
        )
    }

    static func checkInconclusive(unavailable: Int, baselineUnknown: Int) -> String {
        if unavailable == 0 {
            return L10n.Workbench.Skills.Toast.checkInconclusiveBaseline(count: baselineUnknown)
        }
        return L10n.Workbench.Skills.Toast.checkInconclusive(unavailable: unavailable, baselineUnknown: baselineUnknown)
    }

    static func bulkUpdated(updated: Int, skipped: Int, failed: Int) -> String {
        switch (skipped > 0, failed > 0) {
        case (false, false): L10n.Workbench.Skills.Toast.bulkUpdated(updated: updated)
        case (true, false): L10n.Workbench.Skills.Toast.bulkUpdatedSkipped(updated: updated, skipped: skipped)
        case (false, true): L10n.Workbench.Skills.Toast.bulkUpdatedFailed(updated: updated, failed: failed)
        case (true, true):
            L10n.Workbench.Skills.Toast.bulkUpdatedSkippedFailed(updated: updated, skipped: skipped, failed: failed)
        }
    }
}

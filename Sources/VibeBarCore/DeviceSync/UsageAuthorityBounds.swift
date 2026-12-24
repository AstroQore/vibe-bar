import Foundation

/// Bounds for the indexed projection. A provisional conflict bound may
/// limit projected legacy facts, but only a retained contract can cut the
/// old local contribution when D activates an accepted result.
package struct UsageAuthorityBounds: Sendable {
    package let legacyUpper: [String: Int64]
    package let fixedReplacements: [String: Int64]
    package let writers: [String: SyncUsageSummary.WriterPlan]

    init(_ view: SyncUsageSummary.ResolvedInput) {
        legacyUpper = view.vias.compactMapValues(\.bound)
        fixedReplacements = view.vias.compactMapValues {
            $0.contractWriter == nil ? nil : $0.bound
        }
        writers = view.writers
    }

    package func includesLegacy(via: String, timestamp: Int64) -> Bool {
        legacyUpper[via].map { timestamp < $0 } ?? true
    }

    package func includesWriter(_ writer: String, timestamp: Int64) -> Bool {
        guard let plan = writers[writer], !plan.held else { return false }
        return plan.lower.map { timestamp >= $0 } ?? true
    }
}

extension UsageAuthoritySnapshot {
    /// Resolve against A's pinned catalogue. The caller may supply
    /// subjects paused by its verified coverage pass, as the calculator does.
    package func decisionBounds(coveragePaused: Set<String> = []) -> UsageAuthorityBounds {
        let input = metadata.input(controls: controls)
        let subjects = SyncUsageSummary.selectSubjects(input)
        return UsageAuthorityBounds(SyncUsageSummary.resolveHandoffs(input, subjects: subjects,
                                                                     coveragePaused: coveragePaused))
    }
}

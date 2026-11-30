import VibeBarCore

/// Picks the catalogue string for a Memory review-queue category. Every
/// string comes from `L10n`; this only chooses the key.
enum MemoryLabels {
    static func category(_ category: MemoryReviewEntry.Category) -> String {
        switch category {
        case .candidate: L10n.Workbench.Memory.Review.Category.candidate
        case .conflict: L10n.Workbench.Memory.Review.Category.conflict
        case .stale: L10n.Workbench.Memory.Review.Category.stale
        case .oversized: L10n.Workbench.Memory.Review.Category.oversized
        case .nonconforming: L10n.Workbench.Memory.Review.Category.nonconforming
        case .duplicate: L10n.Workbench.Memory.Review.Category.duplicate
        case .proposal: L10n.Workbench.Memory.Review.Category.proposal
        case .pending: L10n.Workbench.Memory.Review.Category.pending
        }
    }
}

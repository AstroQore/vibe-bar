import SwiftUI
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
        // Only the memory.review tool lists it (`includeWeaklyLinked`); the
        // Workbench never asks for it, so it has no catalogue string yet.
        case .weaklyLinked: L10n.Workbench.Memory.Review.Category.proposal
        }
    }
}

/// Labels and glyphs for the Memory page's Browse view. Every string comes
/// from `L10n` or is an identifier the vault itself spells (a hub title, a
/// folder path, a kind or status value); this only chooses.
enum MemoryBrowseLabels {
    static func sort(_ sort: MemoryBrowseSort) -> String {
        switch sort {
        case .recent: L10n.Workbench.Sessions.Sort.recentFirst
        case .title: L10n.Common.name
        case .size: L10n.Workbench.Usage.Health.Metric.largest
        }
    }

    static func title(section: MemoryBrowseSection) -> String {
        switch section {
        case .main: L10n.Workbench.Memory.title
        // The domain's folder name, as `memory.json` spells it.
        case let .domain(name): name
        case .cold: L10n.Workbench.Sessions.Filter.folders
        }
    }

    static func symbol(section: MemoryBrowseSection) -> String {
        switch section {
        case .main: "books.vertical"
        case .domain: "lock.fill"
        case .cold: "archivebox"
        }
    }

    static func title(group: MemoryBrowseGroup) -> String {
        switch group.kind {
        case .hub, .folder: group.title
        case .unfiled: L10n.Usage.Mix.other
        }
    }

    static func symbol(group: MemoryBrowseGroup) -> String {
        switch group.kind {
        case .unfiled: "tray"
        case .folder: "folder"
        case .hub:
            switch group.hubKind {
            case "project": "shippingbox"
            case "host": "server.rack"
            case "service": "cloud"
            case "harness": "terminal"
            case "user": "person"
            default: "circle.hexagongrid"
            }
        }
    }

    static func symbol(kind: String?) -> String {
        switch kind.flatMap(MemoryNoteKind.init(rawValue:)) {
        case .hub?: "point.3.connected.trianglepath.dotted"
        case .fact?: "text.alignleft"
        case .decision?: "checkmark.diamond"
        case .incident?: "exclamationmark.triangle"
        case .runbook?: "list.number"
        case .preference?: "slider.horizontal.3"
        case .capability?: "bolt"
        case .workstream?: "arrow.triangle.branch"
        case .reference?: "book"
        case nil: "doc.text"
        }
    }

    static func tint(status: MemoryNoteStatus) -> Color {
        switch status {
        case .active: .secondary
        case .candidate: .blue
        case .superseded: .purple
        case .archived: .secondary
        }
    }

    /// Stale first, then volatile, then a verified source; `nil` when the
    /// note carries none of them.
    static func trustSymbol(_ row: MemoryBrowseRow) -> String? {
        if row.stale { return "clock.badge.exclamationmark" }
        if row.volatility == .volatile { return "waveform.path.ecg" }
        if row.sourceVerified { return "checkmark.seal" }
        return nil
    }

    /// "12 notes · Nov 28, 2026": the rows the filter keeps and the newest
    /// update among them.
    static func countLine(_ group: MemoryBrowseGroup) -> String {
        var parts = [count(shown: group.shown, total: group.total, narrowing: group.shown != group.total)]
        if let latest = group.latestUpdated { parts.append(AppLocale.string(latest, template: "yMMMd")) }
        return parts.joined(separator: " · ")
    }

    static func sectionCount(_ section: MemoryBrowseSectionSummary) -> String {
        section.isLoaded
            ? count(shown: section.shown, total: section.total, narrowing: section.shown != section.total)
            : L10n.Workbench.Memory.Status.notes(count: section.total)
    }

    static func count(shown: Int, total: Int, narrowing: Bool) -> String {
        narrowing
            ? L10n.Workbench.Memory.Status.notes(count: shown) + " / " + AppLocale.number(total)
            : L10n.Workbench.Memory.Status.notes(count: total)
    }
}

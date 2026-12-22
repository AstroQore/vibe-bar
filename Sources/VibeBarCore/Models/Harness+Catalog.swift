import Foundation

/// The one bridge between the session library's `Harness` and the
/// catalogue's `HarnessID`.
///
/// `VibeBarSyncKit` does not depend on agent-session-kit, so the catalogue
/// refers to a harness by `HarnessID` — the session library's raw value,
/// verbatim — and holds only its own facts about it (display company, ledger
/// classification, mark) plus a projection of its display name.
/// `ProviderCatalogTests` holds the two lists, and the names, equal.
extension Harness {
    /// This harness's catalogue identifier.
    public var catalogID: HarnessID { HarnessID(rawValue: rawValue) }
}

extension HarnessID {
    /// The session library's harness, or `nil` for an id it does not know.
    public var harness: Harness? { Harness(rawValue: rawValue) }
}

extension ProviderCatalog {
    /// The catalogue entry of a session-library harness. (Labelled, because
    /// `Harness` and `HarnessID` both spell `.codex`.)
    public static func harness(for harness: Harness) -> UsageHarness? {
        self.harness(harness.catalogID)
    }

    /// The catalogue entry for a session-library raw value as the ledger and
    /// MCP arguments store it; `nil` for a raw value the session library
    /// does not know.
    public static func harness(id rawValue: String) -> UsageHarness? {
        Harness(rawValue: rawValue).flatMap { harness(for: $0) }
    }
}

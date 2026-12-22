import Foundation

/// A quota card's buckets as the card lays them out: the headline windows
/// (no `groupTitle`) first, then one titled group per `groupTitle`, in the
/// order each group first appears.
///
/// The group title is what tells Claude's per-model "Weekly" windows apart
/// (All Models, Sonnet, Opus, …), so every surface that lists a provider's
/// buckets — the popover card, the Usage page's quota cards and table —
/// splits them here rather than each keeping its own copy. It lives in the
/// kit so a viewer phone groups a synced account's buckets the same way.
public enum QuotaBucketGroups {
    public struct Group: Identifiable, Equatable, Sendable {
        /// The group's title as `title` mapped it (the App localizes it).
        public var title: String
        public var buckets: [QuotaBucket]
        public var id: String { title }

        public init(title: String, buckets: [QuotaBucket]) {
            self.title = title
            self.buckets = buckets
        }
    }

    /// The headline buckets and the titled groups. `title` maps a bucket's
    /// raw `groupTitle` to the title drawn; groups whose mapped titles
    /// coincide are one group.
    public static func split(
        _ buckets: [QuotaBucket],
        title: (String) -> String = { $0 }
    ) -> (primary: [QuotaBucket], groups: [Group]) {
        let split = split(buckets, groupTitle: \.groupTitle, title: title)
        return (split.primary, split.groups.map { Group(title: $0.title, buckets: $0.items) })
    }

    /// The same rule over any bucket shape — a synced bucket on a viewer
    /// phone (`SyncViewQuotaBucket`) is split by exactly this code.
    public static func split<Item>(
        _ items: [Item],
        groupTitle: (Item) -> String?,
        title: (String) -> String = { $0 }
    ) -> (primary: [Item], groups: [(title: String, items: [Item])]) {
        var primary: [Item] = []
        var groups: [(title: String, items: [Item])] = []
        var index: [String: Int] = [:]
        for item in items {
            guard let raw = groupTitle(item) else {
                primary.append(item)
                continue
            }
            let shown = title(raw)
            if let at = index[shown] {
                groups[at].items.append(item)
            } else {
                index[shown] = groups.count
                groups.append((shown, [item]))
            }
        }
        return (primary, groups)
    }

    /// The buckets in drawing order: headline windows, then each group's.
    public static func ordered(_ buckets: [QuotaBucket], title: (String) -> String = { $0 }) -> [QuotaBucket] {
        let split = split(buckets, title: title)
        return split.primary + split.groups.flatMap(\.buckets)
    }
}

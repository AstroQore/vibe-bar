import Foundation

/// A quota card's buckets as the card lays them out: the headline windows
/// (no `groupTitle`) first, then one titled group per `groupTitle`, in the
/// order each group first appears.
///
/// The group title is what tells Claude's per-model "Weekly" windows apart
/// (All Models, Sonnet, Opus, …), so every surface that lists a provider's
/// buckets — the popover card, the Usage page's quota cards and table —
/// splits them here rather than each keeping its own copy.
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
        var primary: [QuotaBucket] = []
        var groups: [Group] = []
        var index: [String: Int] = [:]
        for bucket in buckets {
            guard let raw = bucket.groupTitle else {
                primary.append(bucket)
                continue
            }
            let shown = title(raw)
            if let at = index[shown] {
                groups[at].buckets.append(bucket)
            } else {
                index[shown] = groups.count
                groups.append(Group(title: shown, buckets: [bucket]))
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

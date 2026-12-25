import Foundation

/// These rules follow the adapters' label sources, including cached readings
/// produced before the rules existed. They apply only to publication.
package enum SyncQuotaPublicationLabels {
    package static func plan(_ label: String?, provider: String) -> String? {
        switch provider {
        case "openRouter":
            // The adapter's plan is a free-form API key label.
            return nil
        case "kilo":
            // The adapter appends a top-up method or the configured dollar amount.
            let parts = (label ?? "").components(separatedBy: " · ").compactMap { part -> String? in
                guard !part.isEmpty else { return nil }
                let normalized = part.lowercased().replacingOccurrences(of: "-", with: " ")
                guard normalized.hasPrefix("auto top up:") || normalized.hasPrefix("kilo auto top up:") else { return part }
                return normalized.hasSuffix(": off") ? "Auto top-up: off" : "Auto top-up: enabled"
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        case "museAgent":
            // The adapter appends "<provider's row label>: <top-up value>"
            // after the tier, or uses the row alone when there is no tier.
            let tier = label?.components(separatedBy: " · ").first
            return tier.flatMap { $0.contains(":") || $0.isEmpty ? nil : $0 }
        default:
            return label
        }
    }

    package static func bucketLabels(provider: String, id: String, title: String, shortLabel: String,
                                     groupTitle: String?, windowSeconds: Int?)
        -> (title: String, shortLabel: String, groupTitle: String?) {
        let group: String?
        switch (provider, id) {
        case ("openRouter", "openrouter.key"), ("openRouter", "openrouter.credits"),
             ("kiro", "kiro.credits"), ("kiro", "kiro.bonus"),
             ("kilo", "kilo.credits"), ("kilo", "kilo.pass"):
            group = nil
        case ("minimax", _) where id.hasPrefix("minimax.coding.") || id == "minimax.weekly":
            // The adapter appends a window label after the count or percentage.
            let window = groupTitle?.components(separatedBy: " · ").last
            let isWindow = window.map { value in
                value == "Today" || value == "weekly" ||
                    (value.hasSuffix(" hours") && Int(value.dropLast(" hours".count)) != nil)
            } ?? false
            group = isWindow ? window : nil
        case ("minimax", _), ("warp", "warp.bonus"):
            group = nil
        case ("warp", "warp.credits"):
            group = groupTitle == "Unlimited" || groupTitle == "No active plan" ? groupTitle : nil
        case ("claude", "daily_routines") where windowSeconds == 86_400:
            return ("Today", "Routines", groupTitle)
        default:
            group = groupTitle
        }
        return (title, shortLabel, group)
    }

    private static func bucket(_ wire: SyncJSON, provider: String) -> SyncJSON {
        guard let id = wire["id"]?.text, let title = wire["title"]?.text,
              let shortLabel = wire["short_label"]?.text else { return wire }
        let labels = bucketLabels(provider: provider, id: id, title: title, shortLabel: shortLabel,
                                  groupTitle: wire["group_title"]?.text, windowSeconds: wire["window_seconds"]?.number.map(Int.init))
        return wire.setting("title", .string(labels.title)).setting("short_label", .string(labels.shortLabel))
            .setting("group_title", labels.groupTitle.map(SyncJSON.string) ?? .null)
    }

    package static func clean(_ snapshot: SyncJSON) -> SyncJSON {
        guard let accounts = snapshot["accounts"]?.items else { return snapshot }
        return snapshot.setting("accounts", .array(accounts.map { account in
            guard let provider = account["provider"]?.text, let buckets = account["buckets"]?.items else { return account }
            return account.setting("plan", plan(account["plan"]?.text, provider: provider).map(SyncJSON.string) ?? .null)
                .setting("plan_label", plan(account["plan_label"]?.text, provider: provider).map(SyncJSON.string))
                .setting("buckets", .array(buckets.map { bucket($0, provider: provider) }))
        }))
    }
}

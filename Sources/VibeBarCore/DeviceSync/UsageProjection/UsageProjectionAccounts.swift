import Foundation

extension UsageProjectionContext {
    struct TableRow {
        var device: String
        var tool: ToolType
        var day: String
        var account: String
        var tokens: Int64
        var micros: Int64
        var models: [ModelRow]
        /// The publisher's own row set was already capped at 20 models.
        var capped: Bool
        var gx: Bool { account.hasPrefix("gx-") }
    }

    static func utcLabel(_ t: Int64) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(t)))
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func shift(_ day: String, by days: Int64) -> String? {
        Input.dayValue(day).map { utcLabel($0 + days * 86_400) }
    }

    /// The Cursor account selection of `SyncCostAuthority.table`: the
    /// anonymous-copy rule, one copy per day and account, and the known
    /// accounts against the unknown copy.
    private func baseline(_ selected: [TableRow]) -> [TableRow] {
        let anonymous = selected.filter { $0.tool == .cursor && $0.account.isEmpty && $0.tokens > 0 }
        let anonymousByDevice = Dictionary(grouping: anonymous, by: \.device)
        var doubled: Set<String> = []
        for a in anonymousByDevice.keys.sorted(by: Self.less) {
            for b in anonymousByDevice.keys.sorted(by: Self.less) where a != b {
                let rowsA = anonymousByDevice[a] ?? []
                let rowsB = Dictionary(grouping: anonymousByDevice[b] ?? [], by: \.day)
                var pairs: [(TableRow, TableRow)] = []
                for row in rowsA { for other in rowsB[row.day] ?? [] { pairs.append((row, other)) } }
                guard pairs.count >= 7, Set(pairs.map { $0.1.tokens }).count >= 3,
                      (pairs.map { $0.1.micros }.min() ?? 0) > 0,
                      pairs.count == rowsA.count, pairs.count == (anonymousByDevice[b] ?? []).count,
                      pairs.allSatisfy({ $0.0.tokens == 2 * $0.1.tokens && abs($0.0.micros - 2 * $0.1.micros) <= 2 })
                else { continue }
                doubled.insert(a)
            }
        }
        let cursor = selected.filter { $0.tool == .cursor && (!$0.account.isEmpty || !doubled.contains($0.device)) }
        var first: [String: TableRow] = [:]
        for row in cursor {
            let key = row.day + "|" + row.account
            if let current = first[key] {
                let better = (row.micros, row.tokens) > (current.micros, current.tokens)
                    || ((row.micros, row.tokens) == (current.micros, current.tokens) && Self.less(row.device, current.device))
                if better { first[key] = row }
            } else {
                first[key] = row
            }
        }
        var named: [String: (micros: Int64, tokens: Int64)] = [:]
        for row in first.values where !row.account.isEmpty {
            let previous = named[row.day] ?? (0, 0)
            named[row.day] = (previous.micros + row.micros, previous.tokens + row.tokens)
        }
        var result = selected.filter { $0.tool != .cursor }
        for key in first.keys.sorted(by: Self.less) {
            guard let row = first[key] else { continue }
            let total = named[row.day]
            if row.account.isEmpty {
                if total == nil || (row.micros, row.tokens) > (total!.micros, total!.tokens) { result.append(row) }
            } else if let total {
                let unknownWins = first[row.day + "|"].map { ($0.micros, $0.tokens) > (total.micros, total.tokens) } ?? false
                if !unknownWins { result.append(row) }
            }
        }
        return result
    }

    /// `SyncCostAuthority.table` over value rows. `observed` is the step-6
    /// baseline (group) or a device's unadjusted rows (device view);
    /// `ledger` replaces the native rows by ledger rows. `counted` are the
    /// full copies that count, for the Grok cross-midnight overlap;
    /// `covered` adds writer and legacy Grok tokens per UTC day.
    func accountTable(observed: [TableRow], combine: Bool, ledger: [TableRow]?, counted: [Copy],
                      covered extra: [String: Int64]) -> [TableRow] {
        let selected = observed.filter { !$0.gx }
        let native = ledger ?? (combine ? baseline(selected) : selected)
        var cloud: [String: TableRow] = [:]
        for row in observed where row.gx {
            let key = "\(row.day)|\(row.tool.rawValue)|\(row.account)"
            if let current = cloud[key] {
                if row.tokens > current.tokens || (row.tokens == current.tokens && Self.less(row.device, current.device)) {
                    cloud[key] = row
                }
            } else {
                cloud[key] = row
            }
        }
        guard !cloud.isEmpty else { return native }
        let cloudTools = Set(cloud.values.map(\.tool))
        var totals: [String: Int64] = [:]
        for row in native where cloudTools.contains(row.tool) {
            totals["\(row.device)|\(row.day)|\(row.tool.rawValue)", default: 0] += row.tokens
        }
        // Shifted amounts per (device, tool, day) → [utc: amount].
        var shifted: [String: [String: Int64]] = [:]
        for copy in counted where copy.full && copy.event.tool == .grok && !copy.failed {
            let key = "\(copy.event.owner)|\(copy.day)|grok"
            guard totals[key] != nil else { continue }
            let utc = Self.utcLabel(copy.event.t)
            guard utc != copy.day else { continue }
            shifted[key, default: [:]][utc, default: 0] += copy.tokens
        }
        if cloudTools.contains(.cursor) {
            for device in input.full.keys.sorted(by: Self.less) {
                for row in input.full[device]?.tokenDays ?? [] where row.tool == .cursor {
                    let key = "\(device)|\(row.day)|cursor"
                    guard totals[key] != nil else { continue }
                    if row.previousUTC > 0, let day = Self.shift(row.day, by: -1) {
                        shifted[key, default: [:]][day, default: 0] += row.previousUTC
                    }
                    if row.nextUTC > 0, let day = Self.shift(row.day, by: 1) {
                        shifted[key, default: [:]][day, default: 0] += row.nextUTC
                    }
                }
            }
        }
        var covered: [String: Int64] = [:]
        for (key, total) in totals {
            let parts = key.split(separator: "|").map(String.init)
            covered["\(parts[1])|\(parts[2])", default: 0] += total
        }
        for key in shifted.keys.sorted(by: Self.less) {
            let parts = key.split(separator: "|").map(String.init)
            var before: Int64 = 0
            for utc in (shifted[key] ?? [:]).keys.sorted(by: Self.less) {
                let amount = shifted[key]?[utc] ?? 0
                let moved = min(max(0, (totals[key] ?? 0) - before), amount)
                before += amount
                covered["\(parts[1])|\(parts[2])", default: 0] -= moved
                covered["\(utc)|\(parts[2])", default: 0] += moved
            }
        }
        for (key, value) in extra { covered[key, default: 0] += value }
        var result = native
        let groups = Dictionary(grouping: cloud.values, by: { "\($0.day)|\($0.tool.rawValue)" })
        for key in groups.keys.sorted(by: Self.less) {
            let rows = (groups[key] ?? []).sorted { a, b in
                let ga = a.account.hasSuffix("-Grok-Build"), gb = b.account.hasSuffix("-Grok-Build")
                if ga != gb { return ga }
                let ca = a.account.hasSuffix("-Cursor"), cb = b.account.hasSuffix("-Cursor")
                if ca != cb { return ca }
                return Self.less(a.account, b.account)
            }
            let counted = covered[key] ?? 0
            var before: Int64 = 0
            for row in rows {
                let extra = max(0, row.tokens - max(0, counted - before))
                before += row.tokens
                guard extra > 0 else { continue }
                var remainder = row
                remainder.tokens = extra
                remainder.micros = 0
                remainder.models = Self.adjust(row.models, losses: nil, tokens: extra, micros: 0)
                result.append(remainder)
            }
        }
        return result
    }

    /// A device view's Cursor rows for one day, combined by the rule of
    /// `SyncCostAuthority.combine` over integer micros: the known accounts,
    /// or the unknown copy when it is larger, plus every dashboard remainder.
    static func combineCursor(_ rows: [TableRow]) -> (tokens: Int64, micros: Int64) {
        var byAccount: [String: TableRow] = [:]
        for row in rows {
            if let current = byAccount[row.account], (current.micros, current.tokens) >= (row.micros, row.tokens) {
                continue
            }
            byAccount[row.account] = row
        }
        let named = byAccount.filter { !$0.key.isEmpty && !$0.key.hasPrefix("gx-") }.values
        let remainder = byAccount.filter { $0.key.hasPrefix("gx-") }.values.reduce(Int64(0)) { $0 + $1.tokens }
        let micros = named.reduce(Int64(0)) { $0 + $1.micros }
        let tokens = named.reduce(Int64(0)) { $0 + $1.tokens }
        if let unknown = byAccount[""], (unknown.micros, unknown.tokens) > (micros, tokens) {
            return (unknown.tokens + remainder, unknown.micros)
        }
        return (tokens + remainder, micros)
    }
}

import Foundation

/// The dashboard CSV reports UTC calendar labels, not request timestamps.
/// These totals are workspace-wide. They must never become artificial
/// requests or overwrite per-request API price estimates with included $0.
struct GrokDashboardUsage: Codable, Equatable, Sendable {
    let workspace: String
    let day: String
    let product: String
    let tokens: Int64
    let chargedMicros: Int64

    static let products: Set<String> = ["Grok Build", "Cursor", "Grok Bot", "Bugbot", "Chat", "Voice", "Imagine", "API"]

    var tool: ToolType {
        product == "Cursor" || product == "Grok Bot" || product == "Bugbot" ? .cursor : .grok
    }

    static func load(home: String, retentionDays: Int, now: Date) -> [Self] {
        let directory = VibeBarLocalStore.baseDirectory(homeDirectory: home)
            .appendingPathComponent("grok_usage", isDirectory: true)
        guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let files = try? FileManager.default.contentsOfDirectory(at: directory,
                    includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]) else { return [] }
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.dateFormat = "yyyy-MM-dd"
        let last = formatter.string(from: now)
        let first = retentionDays > 0
            ? formatter.string(from: calendar.date(byAdding: .day, value: 1 - retentionDays, to: now) ?? now) : ""
        var seen: [String: Self] = [:]
        for file in files where file.pathExtension == "json" {
            guard let v = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  v.isSymbolicLink != true, v.isRegularFile == true, (v.fileSize ?? .max) <= 8_388_608,
                  let data = try? Data(contentsOf: file), let rows = try? JSONDecoder().decode([Self].self, from: data)
            else { continue }
            for row in rows where row.day >= first && row.day <= last {
                guard row.workspace.count == 64, row.workspace.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                      file.deletingPathExtension().lastPathComponent == row.workspace, SyncUsage.validDay(row.day),
                      products.contains(row.product),
                      (0...1_000_000_000_000).contains(row.tokens), row.chargedMicros >= 0 else { continue }
                seen[row.workspace + "/" + row.day + "/" + row.product] = row
            }
        }
        return seen.keys.sorted().compactMap { seen[$0] }
    }

    struct Transfer: Sendable {
        let tool: ToolType
        let local: String
        let utc: String
        let tokens: Int
    }

    /// Fill only the difference above known local usage. The synchronized
    /// path does the same comparison after combining all devices in SQL.
    static func supplement(_ input: [ToolType: CostSnapshot], rows: [Self], now: Date, transfers: [Transfer] = [],
                           ledgerDays: [ToolType: [String: Int]] = [:], extrasOnly: Bool = false) -> [ToolType: CostSnapshot] {
        var output = extrasOnly ? [:] : input
        guard !rows.isEmpty else { return output }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        for (tool, group) in Dictionary(grouping: rows, by: \.tool) {
            let base = input[tool]
            var local = ledgerDays[tool] ?? [:]
            for p in base?.dailyHistory ?? [] { local[formatter.string(from: p.date), default: 0] += p.totalTokens }
            var available = local
            for transfer in transfers where transfer.tool == tool {
                let moved = min(available[transfer.local] ?? 0, transfer.tokens)
                available[transfer.local, default: 0] -= moved
                local[transfer.local, default: 0] -= moved
                local[transfer.utc, default: 0] += moved
            }
            var builder = RemoteCostSnapshotBuilder(tool: tool, now: now)
            var changed = false
            func priority(_ row: Self) -> String {
                let order = (row.product == "Grok Build" || row.product == "Cursor") ? "0" : "1"
                return order + row.workspace + row.product
            }
            for row in group.sorted(by: { priority($0) < priority($1) }) {
                guard let date = formatter.date(from: row.day) else { continue }
                let covered = min(local[row.day] ?? 0, Int(row.tokens))
                local[row.day, default: 0] -= covered
                let delta = Int(row.tokens) - covered
                guard delta > 0 else { continue }
                builder.add(occurredAt: date, model: row.product, tokens: delta, costUSD: 0, requestCount: 0, dailyOnly: true)
                changed = true
            }
            if changed {
                let extra = builder.snapshot(sourceCount: 1)
                if !extrasOnly, let base {
                    output[tool] = CostSnapshotAggregator.combinedSnapshot(tool: tool, snapshots: [base, extra], now: now)
                } else {
                    output[tool] = extra
                }
            }
        }
        return output
    }
}

extension CostSnapshot {
    public var hasUnpricedDashboardUsage: Bool {
        modelBreakdowns.contains {
            $0.totalTokens > 0 && $0.costUSD == 0 && GrokDashboardUsage.products.contains($0.modelName)
        }
    }
}

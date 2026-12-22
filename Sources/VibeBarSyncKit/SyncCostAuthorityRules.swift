import Foundation

public enum SyncCostAuthority {
    public static let kind = "usage_cost_day"
    public static let coverageKind = "usage_cost_coverage"
    public static let coverageID = "coverage/cost"
    public static let prefix = "cost/"
    public static let coverage = SyncMutation(identifier: coverageID, payload: .object([
        "schema": .int(1), "kind": .string(coverageKind), "id": .string(coverageID)
    ]))
    public static let limit: Int64 = 10_000_000_000_000

    public static func micros(_ usd: Double) -> Int64? {
        Int64(exactly: (usd * 1_000_000).rounded()).flatMap { (0...limit).contains($0) ? $0 : nil }
    }

    public static func identifier(tool: ToolType, day: String, account: String) -> String {
        "\(prefix)\(tool.rawValue)/\(day)" + (account.isEmpty ? "" : "/\(account)")
    }

    public static func validate(_ value: SyncJSON) -> SyncJSON? {
        if value["kind"] == .string(coverageKind) {
            return value["id"] == .string(coverageID) && value["schema"] == .int(1) ? coverage.payload : nil
        }
        guard value["kind"] == .string(kind), value["schema"] == .int(1),
              let tool = value["tool"]?.text.flatMap(ToolType.init(rawValue:)), tool.supportsTokenCost,
              let day = value["day"]?.text, SyncUsage.validDay(day),
              value["early"]?.boolean != nil,
              let tokens = value["tokens"]?.number, (0...limit).contains(tokens),
              let cost = value["micros"]?.number, (0...limit).contains(cost) else { return nil }
        let account = value["account"]?.text ?? ""
        if !account.isEmpty {
            guard tool == .cursor || (tool == .grok && account.hasPrefix("gx-")), account.utf8.count <= 96,
                  account.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                      || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        }
        return value["id"] == .string(identifier(tool: tool, day: day, account: account)) ? value : nil
    }
}

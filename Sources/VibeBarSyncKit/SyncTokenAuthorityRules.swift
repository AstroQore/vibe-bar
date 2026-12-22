import Foundation

/// The local request ledger's civil-day token total, independent of cost snapshots.
public struct SyncLedgerTokenDay: Sendable {
    public let tool: ToolType
    public let day: String
    public let tokens: Int64
    public var previousUTC: Int64 = 0
    public var nextUTC: Int64 = 0

    public init(tool: ToolType, day: String, tokens: Int64, previousUTC: Int64 = 0, nextUTC: Int64 = 0) {
        self.tool = tool
        self.day = day
        self.tokens = tokens
        self.previousUTC = previousUTC
        self.nextUTC = nextUTC
    }
}

public enum SyncTokenAuthority {
    public static let kind = "usage_token_day"
    public static let coverageKind = "usage_token_coverage"
    public static let coverageID = "coverage/tokens"
    public static let prefix = "tokens/"
    public static let coverage = SyncMutation(identifier: coverageID, payload: .object([
        "schema": .int(1), "kind": .string(coverageKind), "id": .string(coverageID)
    ]))

    public static func record(_ day: SyncLedgerTokenDay, early: Bool) -> SyncMutation {
        let id = "\(prefix)\(day.tool.rawValue)/\(day.day)"
        var payload: [SyncJSONKey: SyncJSON] = [
            "schema": .int(1), "kind": .string(kind), "id": .string(id), "tool": .string(day.tool.rawValue),
            "day": .string(day.day), "tokens": .int(day.tokens), "early": .bool(early)
        ]
        // Cursor requests are intentionally never synced. The two counts
        // are sufficient for UTC overlap without exporting request details.
        if day.tool == .cursor {
            if day.previousUTC > 0 { payload["previous_utc"] = .int(day.previousUTC) }
            if day.nextUTC > 0 { payload["next_utc"] = .int(day.nextUTC) }
        }
        return .init(identifier: id, payload: .object(payload))
    }

    public static func validate(_ value: SyncJSON) -> SyncJSON? {
        guard value["schema"] == .int(1) else { return nil }
        if value["kind"] == .string(coverageKind) {
            return value["id"] == .string(coverageID) ? coverage.payload : nil
        }
        guard value["kind"] == .string(kind),
              let tool = value["tool"]?.text.flatMap(ToolType.init(rawValue:)),
              let day = value["day"]?.text, SyncUsage.validDay(day),
              let tokens = value["tokens"]?.number, (0...10_000_000_000_000).contains(tokens),
              value["early"]?.boolean != nil,
              value["id"] == .string("\(prefix)\(tool.rawValue)/\(day)") else { return nil }
        let previous = value["previous_utc"]?.number ?? 0
        let next = value["next_utc"]?.number ?? 0
        guard (0...tokens).contains(previous), (0...(tokens - previous)).contains(next) else { return nil }
        return record(.init(tool: tool, day: day, tokens: tokens, previousUTC: previous, nextUTC: next),
                      early: value["early"]?.boolean == true).payload
    }
}

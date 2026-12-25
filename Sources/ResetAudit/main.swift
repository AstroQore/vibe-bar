import Foundation
import SQLite3
import VibeBarCore

enum AuditError: Error { case snapshot }

func timeline(_ url: URL) throws -> [FillTimelinePoint] {
    // immutable avoids creating -shm/-wal even in a writable directory.
    for suffix in ["-wal", "-journal"] where FileManager.default.fileExists(atPath: url.path + suffix) {
        throw AuditError.snapshot
    }
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(url.absoluteString + "?immutable=1&mode=ro", &db,
                          SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { throw AuditError.snapshot }
    var stmt: OpaquePointer?
    defer { sqlite3_finalize(stmt) }
    let sql = "SELECT account_id,tool,bucket_id,slot_start,used_percent,sampled_at,reset_at,raw_window_seconds FROM fill_points"
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw AuditError.snapshot }
    func string(_ i: Int32) throws -> String {
        guard let value = sqlite3_column_text(stmt, i) else { throw AuditError.snapshot }
        return String(cString: value)
    }
    func date(_ i: Int32) -> Date { Date(timeIntervalSince1970: sqlite3_column_double(stmt, i)) }
    var points: [FillTimelinePoint] = []
    while true {
        let status = sqlite3_step(stmt)
        if status == SQLITE_DONE { return points }
        guard status == SQLITE_ROW else { throw AuditError.snapshot }
        guard let tool = ToolType(rawValue: try string(1)) else { continue }
        points.append(try .init(accountId: string(0), tool: tool, bucketId: string(2), slotStart: date(3),
                                usedPercent: sqlite3_column_double(stmt, 4), sampledAt: date(5),
                                resetAt: sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : date(6),
                                rawWindowSeconds: sqlite3_column_type(stmt, 7) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 7))))
    }
}

func group(_ samples: [SubscriptionWindowSample]) -> [SubscriptionHistoryKey: [SubscriptionWindowSample]] {
    Dictionary(grouping: samples) { SubscriptionHistoryKey(accountId: $0.accountId, bucketId: $0.bucketId) }
}

do {
    let hints = CommandLine.arguments.last == "--bucket-hint"
    guard CommandLine.arguments.count == (hints ? 4 : 3) else { throw AuditError.snapshot }
    let history = URL(fileURLWithPath: CommandLine.arguments[1])
    let points = try timeline(URL(fileURLWithPath: CommandLine.arguments[2]))
    let (old, new) = try await SubscriptionHistoryStore(fileURL: history)
        .previewMigration(Data(contentsOf: history), points: points)
    let before = group(old), after = group(new)
    let keys = Set(before.keys).union(after.keys).sorted { ($0.accountId, $0.bucketId) < ($1.accountId, $1.bucketId) }
    print("bucket,relative_seconds,before_pct,after_pct,anchor_delta_seconds,kind,evidence,confidence,diff" + (hints ? ",bucket_hint" : ""))
    for (n, key) in keys.enumerated() {
        let a = before[key] ?? [], b = after[key] ?? []
        guard let base = (a + b).map(\.firstSeenAt).min() else { continue }
        let dates = Set((a + b).compactMap(\.completedAt)).sorted()
        func hint(_ sample: SubscriptionWindowSample?) -> String {
            guard hints, let sample else { return "" }
            let window = switch sample.rawWindowSeconds {
            case 18_000: "5h"
            case 86_400: "daily"
            case 604_800: "weekly"
            default: "other"
            }
            return ",\(sample.tool.rawValue)/\(window)"
        }
        if dates.isEmpty { print("\(n+1),,,,,none,none,,unchanged" + hint(b.first ?? a.first)) }
        for time in dates {
            let original = a.first { $0.completedAt == time }
            let revised = b.first { $0.completedAt == time }
            guard let s = revised ?? original else { continue }
            let d = s.resetDetails
            let next = d.map { String($0.nextUsedPercent) } ?? ""
            var delta = ""
            if let start = d?.previousResetAt, let end = d?.nextResetAt { delta = String(end.timeIntervalSince(start)) }
            let diff = original == nil ? "added" : revised == nil ? "merged" : original == revised ? "unchanged" : "revised"
            let evidence = s.creditRedemptionDate != nil ? "credit" : s.hasObservationGap == true ? "gap" :
                s.resetConfirmedAt != nil ? "sustained-drop" : d == nil ? "missing" : "pair"
            let kind = s.creditRedemptionDate != nil ? "redeemed" : s.resetKind?.rawValue ?? "unknown"
            let values = [String(n+1), String(time.timeIntervalSince(base)), String(d?.previousUsedPercent ?? s.lastUsedPercent),
                          next, delta, kind, evidence, s.isStableCycle ? "stable" : "tentative", diff]
            print(values.joined(separator: ",") + hint(s))
        }
    }
} catch {
    FileHandle.standardError.write(Data("Expected history JSON and a standalone SQLite backup (without WAL), optionally followed by --bucket-hint.\n".utf8))
    exit(1)
}

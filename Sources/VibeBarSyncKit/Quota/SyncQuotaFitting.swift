import Foundation

/// V2-QUOTA size fitting operates on the complete wire candidate so unknown
/// fields survive fitting and both reductions remove whole field cohorts.
public enum SyncQuotaFitting {
    public static let maximumBytes = 400 * 1024

    public struct Result: Sendable {
        public let snapshot: SyncJSON?
        package let stages: [String]
        package let presentationRemoved: [SyncJSON]
    }

    /// Trim a well-formed presentation in the order specified by §5.
    package static func fitPresentation(_ presentation: SyncJSON) throws -> (value: SyncJSON, removed: [SyncJSON]) {
        var result = presentation
        var bytes = try result.encoded().count
        var removed: [SyncJSON] = []
        for field in ["hidden_buckets", "hidden_amounts", "hidden_providers",
                      "visible_misc", "misc_order", "visible_core", "core_order"] {
            guard bytes > SyncQuotaPresentation.maximumBytes else { break }
            if field == "visible_misc" || field == "visible_core" {
                // Removing only part of an allowlist would hide more than
                // the publisher chose, including all providers if emptied.
                guard result[field] != nil else { continue }
                result = result.setting(SyncJSONKey(field), nil)
                bytes = try result.encoded().count
                removed.append(.array([.string("presentation"), .string(field)]))
                continue
            }
            while bytes > SyncQuotaPresentation.maximumBytes, let values = result[field]?.items, !values.isEmpty {
                result = result.setting(SyncJSONKey(field), .array(Array(values.dropLast())))
                bytes = try result.encoded().count
                removed.append(.array([.string("presentation"), .string(field), .int(Int64(values.count - 1))]))
            }
        }
        try syncRequire(bytes <= SyncQuotaPresentation.maximumBytes, "presentation_size")
        return (result, removed)
    }

    /// Returns a nil snapshot when the caller must delete the old record.
    public static func fit(_ snapshot: SyncJSON, limit: Int = maximumBytes) throws -> Result {
        guard let accounts = snapshot["accounts"]?.items else {
            return Result(snapshot: nil, stages: ["invalid_snapshot"], presentationRemoved: [])
        }
        // Only a publisher that knows device_local adds its marker.
        // Size fitting must preserve absent and malformed presentation values.
        let presentation: (value: SyncJSON, removed: [SyncJSON])?
        do {
            presentation = try snapshot["presentation"].flatMap {
                guard $0.dictionary != nil else { return nil }
                return try fitPresentation($0)
            }
        } catch let failure as SyncProtocolError where failure.code == "presentation_size" {
            return Result(snapshot: nil, stages: ["delete"], presentationRemoved: [])
        }
        let removed = presentation?.removed ?? []
        guard !accounts.isEmpty else {
            return Result(snapshot: nil, stages: ["empty"], presentationRemoved: removed)
        }
        let full = presentation.map { snapshot.setting("presentation", $0.value) } ?? snapshot
        if try full.encoded().count <= limit {
            return Result(snapshot: full, stages: [], presentationRemoved: removed)
        }
        let unshared = removing(from: full, bucketFields: ["shares", "window_estimate"])
        let firstStage = ["shares_and_estimates"]
        if try unshared.encoded().count <= limit {
            return Result(snapshot: unshared, stages: firstStage, presentationRemoved: removed)
        }
        let amountsRemoved = stripAmounts(unshared)
        let stripped = presentation.map {
            amountsRemoved.setting("presentation", $0.value.without(["hidden_buckets", "hidden_amounts"]))
        } ?? amountsRemoved
        let secondStage = firstStage + ["amounts_and_hiding"]
        if try stripped.encoded().count <= limit {
            return Result(snapshot: stripped, stages: secondStage, presentationRemoved: removed)
        }
        return Result(snapshot: nil, stages: secondStage + ["delete"], presentationRemoved: removed)
    }

    /// Strip the complete candidate, then fit that result independently of
    /// any previous fit. A smaller candidate may be able to keep its shares.
    public static func stripAmounts(_ snapshot: SyncJSON) -> SyncJSON {
        removing(from: snapshot, accountFields: ["credits", "reset_credits"],
                 bucketFields: ["money", "window_estimate"])
    }

    static func stripShares(_ snapshot: SyncJSON) -> SyncJSON {
        removing(from: snapshot, bucketFields: ["shares"])
    }

    private static func removing(from snapshot: SyncJSON, accountFields: [SyncJSONKey] = [],
                                 bucketFields: [SyncJSONKey]) -> SyncJSON {
        guard let accounts = snapshot["accounts"]?.items else { return snapshot }
        return snapshot.setting("accounts", .array(accounts.map { account in
            guard account.dictionary != nil else { return account }
            var result = account.without(accountFields)
            if let buckets = account["buckets"]?.items {
                result = result.setting("buckets", .array(buckets.map {
                    $0.dictionary == nil ? $0 : $0.without(bucketFields)
                }))
            }
            return result
        }))
    }
}

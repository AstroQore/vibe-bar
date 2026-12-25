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
        for fields in [["hidden_buckets"], ["hidden_amounts"], ["hidden_providers"],
                       ["visible_misc", "misc_order"], ["visible_core", "core_order"]] {
            while bytes > SyncQuotaPresentation.maximumBytes {
                var changed = false
                for field in fields {
                    guard let values = result[field]?.items, !values.isEmpty,
                          bytes > SyncQuotaPresentation.maximumBytes else { continue }
                    result = result.setting(SyncJSONKey(field), .array(Array(values.dropLast())))
                    bytes = try result.encoded().count
                    removed.append(.array([.string("presentation"), .string(field), .int(Int64(values.count - 1))]))
                    changed = true
                }
                if !changed { break }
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
        let presentation: (value: SyncJSON, removed: [SyncJSON])
        do {
            presentation = try fitPresentation(.object(snapshot["presentation"]?.dictionary ?? [:]))
        } catch let failure as SyncProtocolError where failure.code == "presentation_size" {
            return Result(snapshot: nil, stages: ["delete"], presentationRemoved: [])
        }
        guard !accounts.isEmpty else {
            return Result(snapshot: nil, stages: ["empty"], presentationRemoved: presentation.removed)
        }
        let full = snapshot.setting("presentation", presentation.value)
        if try full.encoded().count <= limit {
            return Result(snapshot: full, stages: [], presentationRemoved: presentation.removed)
        }
        let unshared = removing(from: full, bucketFields: ["shares", "window_estimate"])
        let firstStage = ["shares_and_estimates"]
        if try unshared.encoded().count <= limit {
            return Result(snapshot: unshared, stages: firstStage, presentationRemoved: presentation.removed)
        }
        let stripped = stripAmounts(unshared)
        let secondStage = firstStage + ["amounts_and_hiding"]
        if try stripped.encoded().count <= limit {
            return Result(snapshot: stripped, stages: secondStage, presentationRemoved: presentation.removed)
        }
        return Result(snapshot: nil, stages: secondStage + ["delete"], presentationRemoved: presentation.removed)
    }

    /// Strip the complete candidate, then fit that result independently of
    /// any previous fit. A smaller candidate may be able to keep its shares.
    public static func stripAmounts(_ snapshot: SyncJSON) -> SyncJSON {
        var result = removing(from: snapshot, accountFields: ["credits", "reset_credits"],
                              bucketFields: ["money", "window_estimate"])
        if let presentation = result["presentation"], presentation.dictionary != nil {
            result = result.setting("presentation", presentation.without(["hidden_buckets", "hidden_amounts"]))
        }
        return result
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

extension SyncQuotaFitting {
    /// Carry unknown JSON values when replacing our own record. Known keys
    /// belong to the new reading even when it omits them. In particular a
    /// changed account tag never inherits an older account's extensions.
    package static func preservingExtensions(in candidate: SyncJSON, from previous: SyncJSON) -> SyncJSON {
        let recordFields: [SyncJSONKey] = ["kind", "schema", "published_at", "accounts", "presentation", "shared_pool"]
        let presentationFields: [SyncJSONKey] = ["core_order", "visible_core", "misc_order", "visible_misc", "display_mode",
                                                "stale_after_seconds", "hidden_providers", "hidden_buckets", "hidden_amounts"]
        let accountFields: [SyncJSONKey] = ["provider", "account", "fetched_at", "plan", "buckets", "plan_label",
                                           "state", "last_attempt_at", "device_local", "credits", "reset_credits"]
        let bucketFields: [SyncJSONKey] = ["id", "title", "short_label", "group_title", "used_ppm", "reset_at",
                                          "window_seconds", "not_started", "rolling_reset", "grant_expires_at",
                                          "shares", "money", "window_estimate"]
        func indexed(_ items: [SyncJSON]?, by fields: [String]) -> [[SyncJSONKey]: SyncJSON] {
            Dictionary((items ?? []).compactMap { item -> ([SyncJSONKey], SyncJSON)? in
                let key = fields.compactMap { item[$0]?.text }.map { SyncJSONKey($0) }
                return key.count == fields.count ? (key, item) : nil
            }, uniquingKeysWith: { first, _ in first })
        }
        let accounts = indexed(previous["accounts"]?.items, by: ["provider", "account"])
        let rebuilt = candidate["accounts"]?.items?.map { account in
            let key = [account["provider"]?.text, account["account"]?.text].compactMap { $0 }.map { SyncJSONKey($0) }
            guard let old = accounts[key] else { return account }
            let buckets = indexed(old["buckets"]?.items, by: ["id"])
            let rebuiltBuckets = account["buckets"]?.items?.map { bucket in
                guard let id = bucket["id"]?.text, let oldBucket = buckets[[SyncJSONKey(id)]] else { return bucket }
                return oldBucket.without(bucketFields).merging(bucket)
            }
            return old.without(accountFields).merging(account).setting("buckets", rebuiltBuckets.map(SyncJSON.array))
        }
        let presentation = (previous["presentation"] ?? .object([:])).without(presentationFields)
            .merging(candidate["presentation"] ?? .object([:]))
        return previous.without(recordFields).merging(candidate)
            .setting("accounts", rebuilt.map(SyncJSON.array)).setting("presentation", presentation)
    }
}

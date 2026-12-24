import Foundation

extension SyncUsageSummary {
    public static func day(_ value: SyncJSON) throws -> UsageSummaryDay {
        let f = Fields(value)
        try syncRequire(value["schema"] == .int(1) && value["kind"] == .string(Kind.day.rawValue), "payload_schema")
        let subject = try f.nullable("subject", subject)
        let scope = try f.text("scope") { $0 == (subject == nil ? "group" : "device") }
        let tool = try f.checked("tool") { $0.text.flatMap(ToolType.init(rawValue:)).flatMap { $0.supportsTokenCost ? $0 : nil } }
        let day = try f.text("day", dayText)
        let amount = 0...SyncCostAuthority.limit
        let micros = try f.number("micros", amount)
        let tokens = try f.number("tokens", amount)
        let ledger = try f.optional("ledger_tokens") { try? $0.integer(0, SyncCostAuthority.limit) }
        let unpriced = try f.number("unpriced_tokens", 0...tokens)
        let models = try f.list("models", max: 20).map { item in
            guard let row = item.items, row.count == 3, let name = row[0].text, SyncUsage.validModel(name) else {
                throw SyncProtocolError("models")
            }
            return try UsageSummaryInput.ModelRow(name: name, tokens: row[1].integer(0, tokens),
                                                  micros: row[2].integer(0, micros))
        }
        try syncRequire(Set(models.map { Data($0.name.utf8) }).count == models.count, "models")
        try syncRequire(zip(models, models.dropFirst()).allSatisfy { a, b in
            if a.micros != b.micros { return a.micros > b.micros }
            if a.tokens != b.tokens { return a.tokens > b.tokens }
            return less(a.name, b.name)
        }, "models")
        let truncated = try f.checked("models_truncated", { $0.boolean })
        let sources = try f.texts("sources", max: 3, sorted: true) { ["full_snapshot", "writer_hour", "legacy_hour"].contains($0) }
        let partial = try f.checked("partial", { $0.boolean })
        let final = try f.nullable("final") { ["frozen", "regenerate", "unavailable"].contains($0) }
        let reason = try f.nullable("final_reason") { _ in true }
        switch final {
        case "frozen": try syncRequire(reason == nil || reason == "late", "final_reason")
        case "regenerate":
            try syncRequire(reason.map { ["new_history", "correction", "scope_change", "awaiting_link"].contains($0) } == true,
                            "final_reason")
        case "unavailable":
            try syncRequire(reason == "withdrawn" && partial && micros == 0 && tokens == 0 &&
                            ledger == 0 && unpriced == 0 && models.isEmpty, "unavailable_day")
        default: try syncRequire(reason == nil, "final_reason")
        }
        let result = UsageSummaryDay(scope: scope, subject: subject, tool: tool, day: day, micros: micros,
                                     tokens: tokens, ledgerTokens: ledger, unpricedTokens: unpriced, models: models,
                                     modelsTruncated: truncated, sources: sources, partial: partial,
                                     final: final, finalReason: reason)
        try syncRequire(value["id"] == .string(result.id), "invalid_identifier")
        return result
    }

    public static func state(_ value: SyncJSON) throws -> UsageSummaryState {
        let f = Fields(value)
        try syncRequire(value["schema"] == .int(1) && value["kind"] == .string(Kind.state.rawValue), "payload_schema")
        let id = try f.text("subject", subject)
        try syncRequire(value["id"] == .string("state/\(id)"), "invalid_identifier")
        let revision: UsageSummaryState.Revision? = try f.optional("revision") {
            guard let row = $0.items, row.count == 2, let number = try? row[0].integer(1),
                  let digest = row[1].text, digestText(digest) else { return nil }
            return .init(number: number, digest: digest)
        }
        let timeZone = try f.nullable("time_zone", zone)
        let handoffs = try f.texts("handoffs", max: 16, sorted: true, digestText)
        let history = try f.nullable("history") { ["complete", "importing", "gap", "unknown", "check_failed", "withdrawn"].contains($0) }
        let reasons: [String: Set<String>] = [
            "unknown": ["importer_unavailable", "revision_missing", "coverage_missing", "not_started"],
            "importing": ["storage_limit"], "gap": ["importer_revoked", "v1_stuck", "out_of_bounds"],
            "withdrawn": ["sharing_paused"]
        ]
        let historyReason = try f.nullable("history_reason") { reasons[history ?? ""]?.contains($0) == true }
        let legacy = id.hasPrefix("s-")
        try syncRequire(history == nil || legacy, "history")
        try syncRequire(history != "unknown" || historyReason != nil, "history_reason")
        try syncRequire(legacy || (value["grant"] == nil && value["binding_evidence"] == nil), "usage_binding_subject")
        let earlierMissing = try f.checked("earlier_missing", { $0.boolean })
        let link = try f.text("link") {
            ["none", "own", "waiting", "bound", "rejected", "conflict", "needs_recovery", "confirm_again"].contains($0)
        }
        let writers = try f.texts("writers", max: 8, uuid)
        try syncRequire(Set(writers).count == writers.count, "writers")
        let partialFrom = try f.nullable("partial_from", dayText)
        let gaps = try f.list("gaps", max: 16).map { item in
            guard let row = item.items, row.count == 2, let first = row[0].text, let last = row[1].text,
                  dayText(first), dayText(last), first <= last else { throw SyncProtocolError("gaps") }
            return UsageSummaryState.DayRange(first: first, last: last)
        }
        let detail = try f.text("request_detail") { ["full", "partial", "none"].contains($0) }
        let forwarded = try f.optional("forwarded_through") { $0.text.flatMap(UsageSummaryInput.hourValue) }
        let legacyVia: String?
        if let hint = value["legacy_via"] {
            guard id.hasPrefix("s-"), let via = hint.text, uuid(via) else {
                throw SyncProtocolError("legacy_via")
            }
            legacyVia = via
        } else {
            legacyVia = nil
        }
        var bindings: [BindingEvidence] = []
        if let raw = value["binding_evidence"] {
            guard let items = raw.items else { throw SyncProtocolError("usage_binding_subject") }
            bindings = try items.map(BindingEvidence.init)
            let keys = bindings.map { "\($0.writer)/\($0.binding)" }
            try syncRequire(bindings.count <= 16 && Set(bindings.map(\.writer)).count <= 8 &&
                keys == Array(Set(keys)).sorted() &&
                bindings.allSatisfy { $0.subject == id && (legacyVia == nil || $0.via == legacyVia) }, "usage_binding_subject")
        }
        let grant: String?
        if let raw = value["grant"] {
            guard let digest = raw.text, digestText(digest) else { throw SyncProtocolError("grant") }
            grant = digest
        } else {
            grant = nil
        }
        var state = UsageSummaryState(subject: id, revision: revision, timeZone: timeZone, handoffs: handoffs, history: history,
                     historyReason: historyReason, earlierMissing: earlierMissing, link: link, writers: writers,
                     partialFrom: partialFrom, gaps: gaps, requestDetail: detail, forwardedThrough: forwarded, legacyVia: legacyVia, grant: grant)
        state.bindings = bindings
        return state
    }
}

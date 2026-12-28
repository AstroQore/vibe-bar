import Foundation

enum UsageAuthorityPriceHistory {
    private struct Entry: Codable {
        let digest: String
        let table: PricingDataSet
    }

    private static let lock = NSLock()
    private static let limit = 8 * 1_024 * 1_024

    private static func quarantine(_ url: URL) throws {
        let files = FileManager.default
        let bad = url.appendingPathExtension("bad")
        if files.fileExists(atPath: bad.path) { try files.removeItem(at: bad) }
        // Keep one diagnostic copy and reserve space for resolved prices.
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        if try handle.seekToEnd() > UInt64(limit / 2) { try handle.truncate(atOffset: UInt64(limit / 2)) }
        try files.moveItem(at: url, to: bad)
    }

    private static func load(_ url: URL) throws -> [Entry] {
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            try syncRequire(size <= limit, "usage_price_history_size")
            let entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))
            try syncRequire(entries.count <= 5 && Set(entries.map(\.digest)).count == entries.count, "usage_price_history_format")
            return entries
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        } catch is DecodingError {
            try quarantine(url)
            return []
        } catch let error as SyncProtocolError where error.code.hasPrefix("usage_price_history_") {
            try quarantine(url)
            return []
        }
    }

    static func remember(_ table: PricingDataSet, identity: UsageSummaryInput.Pricing, at url: URL) throws {
        try lock.withLock {
            var entries = try load(url)
            let bad = url.appendingPathExtension("bad")
            let diagnosticBytes = (try? bad.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let available = limit - diagnosticBytes
            entries.removeAll { $0.digest == identity.digest }
            entries.insert(.init(digest: identity.digest, table: table), at: 0)
            entries = Array(entries.prefix(5))
            let encoder = JSONEncoder()
            var bytes = try encoder.encode(entries)
            while bytes.count > available && entries.count > 1 {
                entries.removeLast()
                bytes = try encoder.encode(entries)
            }
            try syncRequire(bytes.count <= available, "usage_price_history_size")
            try bytes.write(to: url, options: .atomic)
        }
    }

    static func table(for manifest: SyncUsageSummary.Manifest, at url: URL) throws -> PricingDataSet? {
        try lock.withLock {
            guard let entry = try load(url).first(where: { $0.digest == manifest.pricingDigest }) else { return nil }
            let identity = try UsageAuthorityPricing.identity(revision: PricingResolver.revision(of: entry.table),
                                                               rows: entry.table.effectiveModelPrices)
            if identity.digest != manifest.pricingDigest {
                try quarantine(url)
                return nil
            }
            try syncRequire(identity.revision == manifest.pricingRevision, "usage_price_history_digest")
            return entry.table
        }
    }
}

struct UsageAuthorityPriceComparison: Sendable {
    enum Attribution: Sendable { case complete, priceOnly, resultOnly }
    let attribution: Attribution
    let previousMicros: Int64
    let proposedMicros: Int64
    let priceEffect: Int64?
    let unattributedMicros: Int64
    let unpricedTokenChange: Int64
    let firstDay: String?
    let lastDay: String?
    let missingOldTable: Bool
    var partial = false
    var dailyAmountsChanged = false
    var dailyPriceImpact = false

    // A verified counterfactual isolates repricing from new facts. If
    // the old table is unavailable, disclose only the observed delta.
    var requiresTakeoverConfirmation: Bool {
        if partial || dailyPriceImpact { return true }
        if let priceEffect { return priceEffect != 0 }
        return dailyAmountsChanged || previousMicros != proposedMicros
    }

    private static func total(_ values: [Int64]) throws -> Int64 {
        try values.reduce(0) { total, value in
            let (next, overflow) = total.addingReportingOverflow(value)
            try syncRequire(!overflow, "usage_price_report_overflow")
            return next
        }
    }

    // Keep each price table scoped to its own accumulator, with one
    // ordered SQLite event scan across both counterfactuals.
    static func projections(_ input: UsageSummaryInput, stream: SelectionStream, table: PricingDataSet,
                            previous: (UsageSummaryInput.Pricing, PricingDataSet)?) throws -> [UsageProjectionResult] {
        let prices = [(input.pricing, table)] + (previous.map { [$0] } ?? [])
        let passes = try prices.map { identity, table in
            try PricingResolver.$authorityProjectionTable.withValue(table) {
                var priced = input
                priced.pricing = identity
                guard identity.revision == PricingResolver.activeRevision else { throw UsageProjectionFailure.pricingMismatch }
                let context = try UsageProjection.prepare(priced, reader: stream.legacyReader)
                return (table, context, context.dayPass())
            }
        }
        try stream.scan { events in
            for (table, _, pass) in passes {
                try PricingResolver.$authorityProjectionTable.withValue(table) { try pass.consume(events) }
            }
        }
        return try passes.map { table, context, pass in
            try PricingResolver.$authorityProjectionTable.withValue(table) {
                try pass.finish()
                try context.finalise()
                context.buildStates()
                return context.summarise()
            }
        }
    }

    static func report(snapshot: UsageAuthoritySnapshot, predecessor: SyncUsageSummary.PublishedResult,
                       proposed: UsageSummaryInput.Pricing, table: PricingDataSet, history: URL, partial: Bool = false) async throws
        -> UsageAuthorityPriceDifference {
        let incomplete = snapshot.mark.usage.contains { owner, verified in
            !snapshot.controls.omittable.contains(owner) && snapshot.mark.visibleUsage[owner] != verified
        }
        try syncRequire(!incomplete || partial, "usage_price_report_incomplete")
        var input = try await snapshot.streamingInput()
        let previous = try predecessor.days.map { try SyncUsageSummary.day($0) }
        let predecessorStates = try predecessor.states.map { try SyncUsageSummary.state($0) }
        input.reference = .init(days: previous, states: predecessorStates,
                                unrecoverableThrough: predecessor.manifest.payload["unrecoverable_through"]?.text,
                                inherited: true)
        let retention = snapshot.metadata.retentionStart ?? UsageProjection.retention(input.now)
        let frozen = Set(previous.filter { $0.final != nil || UsageProjection.isFinal($0.day, retention: retention) }.map(\.day))
        func openGroup(_ days: [UsageSummaryDay]) -> [UsageSummaryDay] {
            days.filter { $0.scope == "group" && !frozen.contains($0.day) && $0.final == nil &&
                !UsageProjection.isFinal($0.day, retention: retention) }
        }
        let oldTable = partial ? nil : try UsageAuthorityPriceHistory.table(for: predecessor.manifest, at: history)
        let a = openGroup(previous)
        input.pricing = proposed
        let oldIdentity = UsageSummaryInput.Pricing(revision: predecessor.manifest.pricingRevision,
                                                    digest: predecessor.manifest.pricingDigest)
        let results = try projections(input, stream: snapshot.facts.selectionStream(), table: table,
                                      previous: oldTable.map { (oldIdentity, $0) })
        let c = openGroup(results[0].days)
        let b = results.count > 1 ? openGroup(results[1].days) : []
        let reproduced = results.count > 1 && snapshot.inputs == predecessor.manifest.inputs &&
            predecessorStates == results[1].states
        return try compare(previous: a, baseline: oldTable == nil ? nil : b, proposed: c, reproduced: reproduced, incompleteInput: partial)
    }

    static func compare(previous a: [UsageSummaryDay], baseline: [UsageSummaryDay]?, proposed c: [UsageSummaryDay],
                        reproduced: Bool, incompleteInput: Bool = false) throws -> UsageAuthorityPriceDifference {
        let b = baseline ?? []
        let partial = incompleteInput || [a, b, c].contains { $0.contains(where: \.partial) }
        func daily(_ days: [UsageSummaryDay]) throws -> [String: Int64] {
            try Dictionary(grouping: days, by: \.day).mapValues { try total($0.map(\.micros)) }.filter { $0.value != 0 }
        }
        let proposedDaily = try daily(c)
        let changed = try proposedDaily != daily(a)
        let priceImpact = try baseline != nil && !partial && proposedDaily != daily(b)
        let oldAmount = try total(a.map(\.micros))
        let newAmount = try total(c.map(\.micros))
        let labels = (a + c).map(\.day).sorted()
        var attribution = Attribution.resultOnly
        var effect: Int64?
        var remainder = newAmount - oldAmount
        var writerRepricing: Int64 = 0
        var legacyRepricing: Int64 = 0
        if baseline != nil && !partial {
            let repriced = try total(b.map(\.micros))
            effect = newAmount - repriced
            remainder = repriced - oldAmount
            attribution = .priceOnly
            // Identical verified inputs and a reproduced baseline prove
            // that there is no fact or attribution remainder. A single
            // priced source then identifies the full repricing class.
            let sources = Set((b + c).flatMap(\.sources)).subtracting(["full_snapshot"])
            if reproduced && a == b && sources.count <= 1 {
                if sources == ["writer_hour"] { writerRepricing = newAmount - repriced }
                if sources == ["legacy_hour"] { legacyRepricing = newAmount - repriced }
                if !sources.isEmpty || newAmount == repriced { attribution = .complete }
            }
        }
        let comparison = try UsageAuthorityPriceComparison(attribution: attribution, previousMicros: oldAmount,
            proposedMicros: newAmount, priceEffect: effect, unattributedMicros: remainder,
            unpricedTokenChange: total(c.map(\.unpricedTokens)) - total(a.map(\.unpricedTokens)),
            firstDay: labels.first, lastDay: labels.last, missingOldTable: baseline == nil,
            partial: partial, dailyAmountsChanged: changed, dailyPriceImpact: priceImpact)
        return .init(fullSnapshots: 0, writerRepricing: writerRepricing, legacyRepricing: legacyRepricing, newOrCorrectedFacts: 0,
                     deduplicationAndAttribution: 0, comparison: comparison)
    }
}

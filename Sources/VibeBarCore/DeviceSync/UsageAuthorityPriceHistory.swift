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

    // A verified counterfactual isolates repricing from new facts. If
    // the old table is unavailable, disclose only the observed delta.
    var requiresTakeoverConfirmation: Bool {
        previousMicros != proposedMicros && priceEffect != 0
    }

    private static func total(_ values: [Int64]) throws -> Int64 {
        try values.reduce(0) { total, value in
            let (next, overflow) = total.addingReportingOverflow(value)
            try syncRequire(!overflow, "usage_price_report_overflow")
            return next
        }
    }

    static func report(snapshot: UsageAuthoritySnapshot, predecessor: SyncUsageSummary.PublishedResult,
                       proposed: UsageSummaryInput.Pricing, table: PricingDataSet, history: URL) async throws
        -> UsageAuthorityPriceDifference {
        let incomplete = snapshot.mark.usage.contains { owner, verified in
            !snapshot.controls.omittable.contains(owner) && snapshot.mark.visibleUsage[owner] != verified
        }
        try syncRequire(!incomplete, "usage_price_report_incomplete")
        var input = try await snapshot.materialize()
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
        func project(_ pricing: UsageSummaryInput.Pricing, _ table: PricingDataSet) throws
            -> (days: [UsageSummaryDay], states: [UsageSummaryState]) {
            var pricedInput = input
            pricedInput.pricing = pricing
            let result = try PricingResolver.$authorityProjectionTable.withValue(table) {
                try UsageProjection.run(pricedInput).get()
            }
            return (openGroup(result.days), result.states)
        }

        let oldTable = try UsageAuthorityPriceHistory.table(for: predecessor.manifest, at: history)
        let a = openGroup(previous)
        let c = try project(proposed, table).days
        try syncRequire(!a.contains(where: \.partial) && !c.contains(where: \.partial), "usage_price_report_incomplete")
        let oldAmount = try total(a.map(\.micros))
        let newAmount = try total(c.map(\.micros))
        let labels = (a + c).map(\.day).sorted()
        var attribution = Attribution.resultOnly
        var effect: Int64?
        var remainder = newAmount - oldAmount
        var writerRepricing: Int64 = 0
        var legacyRepricing: Int64 = 0
        if let oldTable {
            let oldIdentity = UsageSummaryInput.Pricing(revision: predecessor.manifest.pricingRevision,
                                                        digest: predecessor.manifest.pricingDigest)
            let baseline = try project(oldIdentity, oldTable)
            let b = baseline.days
            try syncRequire(!b.contains(where: \.partial), "usage_price_report_incomplete")
            let repriced = try total(b.map(\.micros))
            effect = newAmount - repriced
            remainder = repriced - oldAmount
            attribution = .priceOnly
            // Identical verified inputs and a reproduced baseline prove
            // that there is no fact or attribution remainder. A single
            // priced source then identifies the full repricing class.
            let sources = Set((b + c).flatMap(\.sources)).subtracting(["full_snapshot"])
            if snapshot.inputs == predecessor.manifest.inputs && a == b && predecessorStates == baseline.states && sources.count <= 1 {
                if sources == ["writer_hour"] { writerRepricing = newAmount - repriced }
                if sources == ["legacy_hour"] { legacyRepricing = newAmount - repriced }
                if !sources.isEmpty || newAmount == repriced { attribution = .complete }
            }
        }
        let comparison = try UsageAuthorityPriceComparison(attribution: attribution, previousMicros: oldAmount,
            proposedMicros: newAmount, priceEffect: effect, unattributedMicros: remainder,
            unpricedTokenChange: total(c.map(\.unpricedTokens)) - total(a.map(\.unpricedTokens)),
            firstDay: labels.first, lastDay: labels.last, missingOldTable: oldTable == nil)
        return .init(fullSnapshots: 0, writerRepricing: writerRepricing, legacyRepricing: legacyRepricing, newOrCorrectedFacts: 0,
                     deduplicationAndAttribution: 0, comparison: comparison)
    }
}

import Foundation

extension UsageProjection {
    static func legacyTool(_ tool: String) -> ToolType? {
        switch tool {
        case "codex": return .codex
        case "claude": return .claude
        case "antigravity": return .antigravity
        case "grok": return .grok
        default: return nil
        }
    }

    /// The checked sum of `parts`, or nil when it leaves `Int64`.
    static func total(_ parts: [Int64]) -> Int64? {
        var result: Int64 = 0
        for part in parts {
            guard let next = UsageProjectionContext.checked(result, part) else { return nil }
            result = next
        }
        return result
    }

    /// `tokenTotal` of the v1 ledger (`RemoteUsageLedger`), including the
    /// AntiGravity output rule; nil when the sum leaves `Int64`.
    static func legacyTokens(_ fact: UsageSummaryInput.LegacyFact) -> Int64? {
        if let total = fact.total { return total }
        if fact.tool == "antigravity" {
            guard let output = fact.output > 0 ? fact.output : total([fact.reasoning, fact.toolTokens]) else { return nil }
            return total([fact.input, output, fact.cacheRead, fact.cacheWrite])
        }
        return total([fact.input, fact.output, fact.cacheRead, fact.cacheWrite, fact.reasoning, fact.toolTokens])
    }

    /// The per-tool price call `RemoteUsageLedger.costUSD` makes, returning
    /// nil instead of 0 for a fact with no price: an unknown model, no model,
    /// or a total-only fact (§ 6 steps 8–9). The ledger keeps its own copy
    /// until stage 3 switches it over.
    static func legacyCostMicros(tool: String, model: String?, input: Int64, output: Int64, cacheRead: Int64,
                                 cacheWrite: Int64, reasoning: Int64, toolTokens: Int64, total: Int64?,
                                 tier: String?) -> Int64? {
        guard total == nil, let model,
              Self.total([input, output, cacheRead, cacheWrite, reasoning, toolTokens]) != nil,
              let inputWithCache = Int(exactly: input + cacheRead) else { return nil }
        let usd: Double?
        switch tool {
        case "codex":
            usd = CostUsagePricing.codexCostUSD(model: model, inputTokens: inputWithCache,
                                                cachedInputTokens: Int(cacheRead), outputTokens: Int(output),
                                                serviceTier: tier)
        case "claude":
            usd = CostUsagePricing.claudeCostUSD(model: model, inputTokens: Int(input),
                                                 cacheReadInputTokens: Int(cacheRead),
                                                 cacheCreationInputTokens: Int(cacheWrite), outputTokens: Int(output),
                                                 isFast: tier == "fast" || tier == "priority")
        case "antigravity":
            let whole = output > 0 ? output : reasoning + toolTokens
            usd = CostUsagePricing.antigravityCostUSD(model: model, inputTokens: Int(input),
                                                      cacheReadInputTokens: Int(cacheRead),
                                                      cacheCreationInputTokens: Int(cacheWrite),
                                                      outputTokens: Int(whole))
        case "grok":
            usd = CostUsagePricing.grokCostUSD(model: model, inputTokens: inputWithCache,
                                               cachedInputTokens: Int(cacheRead), outputTokens: Int(output))
        default:
            usd = nil
        }
        return usd.flatMap(SyncCostAuthority.micros)
    }
}

extension UsageProjectionContext {
    /// § 6 step 4: one class per fact, in priority order; only `counted`
    /// facts contribute. A subject outside a custom selection is still
    /// reported, but its overflows are not noted: no record holds it.
    func classifyLegacy(_ reader: UsageAuthorityFactReader?) throws {
        var frozen: [String: Bool] = [:]
        for id in legacy.keys.sorted(by: Self.less) {
            guard let subject = legacy[id], subject.sharing, let zone = subject.zone,
                  !subject.facts.isEmpty || trustedCoverage(subject) != nil else { continue }
            var difference = UsageProjectionDifference()
            difference.outOfBounds.facts = trustedCoverage(subject)?.outOfBounds ?? 0
            let bound = subject.via.flatMap { vias[$0]?.bound }
            let noted = overflowIDs
            defer { if !inScope(id) { overflowIDs = noted } }
            func consume(_ fact: Fact) throws {
                let day = label(fact.t, zone: zone)
                let record = Self.recordID(id, UsageProjection.legacyTool(fact.tool) ?? .codex, day)
                let tokens: Int64
                if let total = UsageProjection.legacyTokens(fact) {
                    tokens = total
                } else {
                    overflowIDs.insert(record)
                    tokens = .max
                }
                difference.forwarded += 1
                if let bound, fact.t >= bound {
                    difference.afterHandoff.facts += 1
                    difference.afterHandoff.tokens = sum(difference.afterHandoff.tokens, tokens, record)
                } else if fact.tool == "grok", fact.total != nil {
                    difference.contextSize.facts += 1
                    difference.contextSize.tokens = sum(difference.contextSize.tokens, tokens, record)
                } else if fact.t > now {
                    nextPartialChange = min(nextPartialChange, fact.t)
                    difference.notDue.facts += 1
                    difference.notDue.tokens = sum(difference.notDue.tokens, tokens, record)
                } else if let tool = UsageProjection.legacyTool(fact.tool) {
                    difference.counted.facts += 1
                    difference.counted.tokens = sum(difference.counted.tokens, tokens, record)
                    difference.contributing += 1
                    let micros = UsageProjection.legacyCostMicros(
                        tool: fact.tool, model: fact.m, input: fact.input, output: fact.output,
                        cacheRead: fact.cacheRead, cacheWrite: fact.cacheWrite, reasoning: fact.reasoning,
                        toolTokens: fact.toolTokens, total: fact.total, tier: fact.tier)
                    if reader == nil {
                        counted.append(CountedFact(subject: id, fact: fact, tool: tool, tokens: tokens, micros: micros,
                                                   day: day))
                    } else if inScope(id) {
                        let key = tool.rawValue + "|" + day
                        var acc = legacyTotals.removeValue(forKey: key) ?? Accumulator()
                        acc.add(\.tokens, tokens)
                        acc.add(\.micros, micros ?? 0)
                        if micros == nil { acc.add(\.unpriced, tokens) }
                        if let via = subject.via { acc.handoffs.formUnion(vias[via]?.applied ?? []) }
                        if isGroup {
                            // Only final days consume per-ID fingerprints in finalise().
                            // Verify every ID in the stream, releasing open-day IDs immediately.
                            let retain = frozen[day] ?? UsageProjection.isFinal(day, retention: UsageProjection.retention(now))
                            frozen[day] = retain
                            if retain { acc.legacy[id, default: [:]][fact.lid] = fact.hash }
                            add(.init(subject: id, fact: fact, tool: tool, tokens: tokens, micros: micros, day: day),
                                to: &legacyDevices[id, default: [:]][key, default: .init()], retainID: retain)
                        }
                        legacyTotals[key] = acc
                        legacyUsed[id, default: []].insert(key)
                        if let name = fact.m {
                            if legacyModels == nil { legacyModels = LegacyModelMerge() }
                            try legacyModels?.add(.init(day: key, model: name, tokens: tokens, micros: micros ?? 0))
                        }
                        if tool == .grok {
                            let utc = Self.utcLabel(fact.t)
                            legacyUTC[utc] = sum(legacyUTC[utc] ?? 0, tokens, Self.recordID(nil, tool, utc))
                        }
                    }
                    contributing.insert(id)
                }
            }
            if let reader, let importer = subject.importer {
                let key = Self.key(importer, id)
                if let set = trusted[key], inScope(id) {
                    let current = verified.contains(key)
                    do { try reader.streamLegacy(set, current: current, visit: consume) }
                    catch let failure as SyncProtocolError where current && failure.code == "usage_legacy_digest" {
                        throw UsageProjection.RejectedFeed(importer: importer, subject: id)
                    }
                }
            } else {
                for fact in subject.facts.sorted(by: { Self.less($0.lid, $1.lid) }) { try consume(fact) }
            }
            report[id] = difference
        }
    }

    func trustedCoverage(_ subject: LegacySubject) -> Input.Coverage? {
        guard let importer = subject.importer else { return nil }
        return trusted[Self.key(importer, subject.id)]?.coverage
    }
}

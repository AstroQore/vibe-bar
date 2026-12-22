import Foundation

extension UsageProjectionContext {
    struct Accumulator {
        var micros: Int64 = 0
        var tokens: Int64 = 0
        var ledger: Int64 = 0
        var ledgerNull = false
        var unpriced: Int64 = 0
        var models: [String: (tokens: Int64, micros: Int64)] = [:]
        var capped = false
        var sources: Set<String> = []
        var partial = false
        var full: [String: String] = [:]
        var legacy: [String: [String: String]] = [:]
        var writers: Set<String> = []
        var handoffs: Set<String> = []

        mutating func model(_ name: String, _ tokens: Int64, _ micros: Int64) {
            let previous = models[name] ?? (0, 0)
            models[name] = (previous.tokens + tokens, previous.micros + micros)
        }
    }

    var customSelection: Set<String> {
        if case let .custom(set) = input.scope { return set }
        return []
    }

    func inScope(_ subject: String) -> Bool { isGroup || customSelection.contains(subject) }

    /// § 6 step 8 for a writer event: its reported cost, else the hour
    /// publisher's price at the active table.
    static func writerPrice(_ event: Event) -> Int64? {
        if let cost = event.reportedCost { return cost }
        return UsageEventLedger.syncCostMicros(tool: event.tool, model: event.model, freshInput: event.freshInput,
                                               output: event.output, cacheRead: event.cacheRead,
                                               cacheCreation: event.cacheCreation, cacheCreation1h: event.cache1h,
                                               serviceTier: event.tier)
    }

    static func eventTokens(_ event: Event) -> Int64 {
        event.freshInput + event.output + event.cacheRead + event.cacheCreation
    }

    /// Digest of one full device's raw rows for a tool and day (fingerprints).
    func fullDigest(_ device: String, _ tool: ToolType, _ day: String) -> String {
        guard let data = input.full[device] else { return "" }
        var rows: [SyncJSON] = []
        for row in data.costDays where row.tool == tool && row.day == day {
            rows.append(.array([.string("cost"), .string(row.account), .int(row.tokens), .int(row.micros),
                                .array(row.models.map { .array([.string($0.name), .int($0.tokens), .int($0.micros)]) })]))
        }
        for row in data.tokenDays where row.tool == tool && row.day == day {
            rows.append(.array([.string("tokens"), .int(row.tokens), .int(row.previousUTC), .int(row.nextUTC)]))
        }
        let encoded = rows.map { (try? $0.encoded()) ?? Data() }.sorted { $0.lexicographicallyPrecedes($1) }
        let list = SyncJSON.array(encoded.compactMap { try? SyncJSON.parse($0) })
        return (try? SyncCrypto.hash("vibebar/v2/summary-fingerprint", .object(["rows": list]))).map(SyncCrypto.b64) ?? ""
    }

    func rawRows(_ device: String) -> [TableRow] {
        guard let data = input.full[device], data.costCoverage else { return [] }
        return data.costDays.map {
            TableRow(device: device, tool: $0.tool, day: $0.day, account: $0.account, tokens: $0.tokens,
                     micros: $0.micros, models: Self.adjust($0.models, losses: nil, tokens: $0.tokens, micros: $0.micros),
                     capped: $0.models.count >= 20)
        }
    }

    func rawTokenRows(_ device: String) -> [TableRow] {
        guard let data = input.full[device], data.tokenCoverage else { return [] }
        return data.tokenDays.map {
            TableRow(device: device, tool: $0.tool, day: $0.day, account: "", tokens: $0.tokens, micros: 0,
                     models: [], capped: false)
        }
    }

    /// The best copy per portable id among one subject's copies, plus every
    /// copy without an id (device views, § 6 step 11).
    static func best(_ copies: [Copy]) -> [Copy] {
        var result: [Copy] = []
        var byID: [String: Copy] = [:]
        for copy in copies where !copy.failed {
            guard let id = copy.event.nativeID else { result.append(copy); continue }
            if let current = byID[id], !precedes(copy, current) { continue }
            byID[id] = copy
        }
        for id in byID.keys.sorted(by: less) { if let copy = byID[id] { result.append(copy) } }
        return result
    }

    func partialLabels(_ subject: LegacySubject) -> (open: String?, all: Set<String>) {
        guard let zone = subject.zone else { return (nil, []) }
        let today = label(now, zone: zone)
        var open: String?
        var all: Set<String> = []
        for range in subject.unknown {
            let first = label(range.from, zone: zone)
            let last = range.to.map { label($0 - 1, zone: zone) } ?? today
            guard !Self.less(last, first) else { continue }
            if range.to == nil, open.map({ Self.less(first, $0) }) ?? true { open = first }
            all.formUnion(labels(from: first, through: last))
        }
        return (open, all)
    }

    /// § 6 steps 5–11.
    func buildDays() throws {
        let fullDevices = input.devices.filter { $0.kind == .full && !$0.unavailable }.map(\.id).sorted(by: Self.less)
        var fullCopies: [Copy] = []
        for device in fullDevices {
            for event in input.full[device]?.events ?? [] where event.via == nil && event.tool.supportsTokenCost {
                var event = event
                event.owner = device
                fullCopies.append(Copy(event: event, full: true, subject: device, day: event.sourceDay ?? "",
                                       tokens: Self.eventTokens(event), micros: event.basisCost ?? 0))
            }
        }
        var writerCopies: [Copy] = []
        for id in writers.keys.sorted(by: Self.less) {
            guard let plan = writers[id], !plan.held else { continue }
            for event in input.writerEvents[id] ?? [] where event.via == nil && event.tool.supportsTokenCost {
                if let lower = plan.lower, event.t < lower { continue }
                var event = event
                event.owner = id
                writerCopies.append(Copy(event: event, full: false, subject: plan.subject,
                                         day: label(event.t, zone: plan.zone), tokens: Self.eventTokens(event),
                                         micros: Self.writerPrice(event)))
            }
        }

        // The group or custom scope.
        let scopeFull = fullDevices.filter(inScope)
        let scopeFullCopies = fullCopies.filter { inScope($0.subject) }
        let scopeWriters = writerCopies.filter { inScope($0.subject) }
        let scopeFacts = counted.filter { inScope($0.subject) }
        let copies = scopeFullCopies + scopeWriters
        let cost = axis(copies, ledger: false)
        let ledger = axis(copies, ledger: true)
        let costRows = scopeFull.flatMap { adjustedCostRows($0, losses: cost.losses) }
        let tokenRows = scopeFull.flatMap { adjustedTokenRows($0, losses: ledger.losses) }
        var costExtra: [String: Int64] = [:]
        var ledgerExtra: [String: Int64] = [:]
        for copy in scopeWriters where copy.event.tool == .grok {
            let key = Self.utcLabel(copy.event.t) + "|grok"
            if cost.counts(copy) { costExtra[key, default: 0] += copy.tokens }
            if ledger.counts(copy) { ledgerExtra[key, default: 0] += copy.tokens }
        }
        for fact in scopeFacts where fact.tool == .grok {
            let key = Self.utcLabel(fact.fact.t) + "|grok"
            costExtra[key, default: 0] += fact.tokens
            ledgerExtra[key, default: 0] += fact.tokens
        }
        let costTable = accountTable(observed: costRows, combine: true, ledger: nil,
                                     counted: scopeFullCopies.filter(cost.counts), covered: costExtra)
        let ledgerTable = accountTable(observed: costRows, combine: true, ledger: tokenRows,
                                       counted: scopeFullCopies.filter(ledger.counts), covered: ledgerExtra)

        var group: [String: Accumulator] = [:]
        func key(_ tool: ToolType, _ day: String) -> String { tool.rawValue + "|" + day }
        for row in costTable {
            let k = key(row.tool, row.day)
            group[k, default: .init()].tokens += row.tokens
            group[k]?.micros += row.micros
            for model in row.models { group[k]?.model(model.name, model.tokens, model.micros) }
            if row.capped { group[k]?.capped = true }
            group[k]?.sources.insert("full_snapshot")
            group[k]?.full[row.device] = fullDigest(row.device, row.tool, row.day)
        }
        for row in ledgerTable {
            let k = key(row.tool, row.day)
            group[k, default: .init()].ledger += row.tokens
            group[k]?.sources.insert("full_snapshot")
            group[k]?.full[row.device] = fullDigest(row.device, row.tool, row.day)
        }
        for device in scopeFull {
            guard let data = input.full[device], data.costCoverage, !data.tokenCoverage else { continue }
            for row in data.costDays where !row.account.hasPrefix("gx-") {
                group[key(row.tool, row.day), default: .init()].ledgerNull = true
            }
        }
        for copy in scopeWriters where !copy.failed {
            let inCost = cost.counts(copy)
            let inLedger = ledger.counts(copy)
            guard inCost || inLedger else { continue }
            let k = key(copy.event.tool, copy.day)
            var acc = group[k] ?? Accumulator()
            if inCost {
                acc.tokens += copy.tokens
                acc.micros += copy.micros ?? 0
                if copy.micros == nil { acc.unpriced += copy.tokens }
                acc.model(copy.event.model, copy.tokens, copy.micros ?? 0)
            }
            if inLedger { acc.ledger += copy.tokens }
            acc.sources.insert("writer_hour")
            acc.writers.insert("\(copy.event.owner)@\(copy.subject)")
            acc.handoffs.formUnion(writers[copy.event.owner]?.handoffs ?? [])
            group[k] = acc
        }
        for fact in scopeFacts {
            let k = key(fact.tool, fact.day)
            var acc = group[k] ?? Accumulator()
            add(fact, to: &acc)
            group[k] = acc
        }

        var device: [String: [String: Accumulator]] = [:]
        if isGroup {
            for id in fullDevices {
                guard let data = input.full[id] else { continue }
                let own = Self.best(fullCopies.filter { $0.event.owner == id })
                let raw = rawRows(id)
                let table = accountTable(observed: raw, combine: false, ledger: nil, counted: own, covered: [:])
                var accs: [String: Accumulator] = [:]
                let cursorRows = Dictionary(grouping: table.filter { $0.tool == .cursor }, by: \.day)
                for day in cursorRows.keys.sorted(by: Self.less) {
                    let combined = Self.combineCursor(cursorRows[day] ?? [])
                    let k = key(.cursor, day)
                    accs[k, default: .init()].tokens += combined.tokens
                    accs[k]?.micros += combined.micros
                    accs[k]?.sources.insert("full_snapshot")
                }
                for row in table where row.tool != .cursor {
                    let k = key(row.tool, row.day)
                    accs[k, default: .init()].tokens += row.tokens
                    accs[k]?.micros += row.micros
                    for model in row.models { accs[k]?.model(model.name, model.tokens, model.micros) }
                    if row.capped { accs[k]?.capped = true }
                    accs[k]?.sources.insert("full_snapshot")
                }
                if data.tokenCoverage {
                    for row in accountTable(observed: raw, combine: false, ledger: rawTokenRows(id), counted: own,
                                            covered: [:]) {
                        let k = key(row.tool, row.day)
                        accs[k, default: .init()].ledger += row.tokens
                        accs[k]?.sources.insert("full_snapshot")
                    }
                } else if data.costCoverage {
                    for row in data.costDays where !row.account.hasPrefix("gx-") {
                        accs[key(row.tool, row.day), default: .init()].ledgerNull = true
                    }
                }
                for k in accs.keys {
                    let parts = k.split(separator: "|").map(String.init)
                    if let tool = ToolType(rawValue: parts[0]) { accs[k]?.full[id] = fullDigest(id, tool, parts[1]) }
                }
                if !accs.isEmpty { device[id] = accs }
            }
            for id in writers.keys.sorted(by: Self.less) {
                guard let plan = writers[id], !plan.held, plan.subject == id else { continue }
                var accs: [String: Accumulator] = [:]
                for copy in Self.best(writerCopies.filter { $0.subject == id }) {
                    let k = key(copy.event.tool, copy.day)
                    var acc = accs[k] ?? Accumulator()
                    addDevice(copy, to: &acc)
                    accs[k] = acc
                }
                if !accs.isEmpty { device[id] = accs }
            }
            for id in legacy.keys.sorted(by: Self.less) {
                var accs: [String: Accumulator] = [:]
                for fact in counted where fact.subject == id {
                    let k = key(fact.tool, fact.day)
                    var acc = accs[k] ?? Accumulator()
                    add(fact, to: &acc)
                    accs[k] = acc
                }
                for copy in Self.best(writerCopies.filter { $0.subject == id }) {
                    let k = key(copy.event.tool, copy.day)
                    var acc = accs[k] ?? Accumulator()
                    addDevice(copy, to: &acc)
                    accs[k] = acc
                }
                if !accs.isEmpty { device[id] = accs }
            }
        }

        // Partial days (§ 8.7, § 9.2).
        for id in legacy.keys.sorted(by: Self.less) where inScope(id) {
            guard let subject = legacy[id] else { continue }
            let marks = partialLabels(subject)
            partialDays[id] = marks.all
            guard !marks.all.isEmpty else { continue }
            var tools = Set(subject.facts.compactMap { UsageProjection.legacyTool($0.tool) })
            for plan in writers.values where plan.via != nil && plan.via == subject.via {
                for event in input.writerEvents[plan.id] ?? [] where event.tool.supportsTokenCost {
                    tools.insert(event.tool)
                }
            }
            for day in marks.all {
                for tool in tools {
                    let k = key(tool, day)
                    group[k, default: .init()].partial = true
                    if isGroup { device[id, default: [:]][k, default: .init()].partial = true }
                }
            }
        }

        for k in group.keys.sorted(by: Self.less) {
            try store(subject: nil, key: k, group[k]!)
        }
        for id in device.keys.sorted(by: Self.less) {
            for k in (device[id] ?? [:]).keys.sorted(by: Self.less) { try store(subject: id, key: k, device[id]![k]!) }
        }
    }

    private func add(_ fact: CountedFact, to acc: inout Accumulator) {
        acc.tokens += fact.tokens
        acc.ledger += fact.tokens
        acc.micros += fact.micros ?? 0
        if fact.micros == nil { acc.unpriced += fact.tokens }
        if let model = fact.fact.m { acc.model(model, fact.tokens, fact.micros ?? 0) }
        acc.sources.insert("legacy_hour")
        acc.legacy[fact.subject, default: [:]][fact.fact.lid] = fact.fact.hash
        if let via = legacy[fact.subject]?.via { acc.handoffs.formUnion(vias[via]?.applied ?? []) }
    }

    private func addDevice(_ copy: Copy, to acc: inout Accumulator) {
        acc.tokens += copy.tokens
        acc.ledger += copy.tokens
        acc.micros += copy.micros ?? 0
        if copy.micros == nil { acc.unpriced += copy.tokens }
        acc.model(copy.event.model, copy.tokens, copy.micros ?? 0)
        acc.sources.insert("writer_hour")
        acc.writers.insert("\(copy.event.owner)@\(copy.subject)")
        acc.handoffs.formUnion(writers[copy.event.owner]?.handoffs ?? [])
    }

    private func store(subject: String?, key: String, _ acc: Accumulator) throws {
        let parts = key.split(separator: "|").map(String.init)
        guard parts.count == 2, let tool = ToolType(rawValue: parts[0]) else { return }
        let id = UsageSummaryDay.identifier(subject: subject, tool: tool, day: parts[1])
        let limit = SyncCostAuthority.limit
        guard (0...limit).contains(acc.tokens), (0...limit).contains(acc.micros), (0...limit).contains(acc.ledger),
              (0...acc.tokens).contains(acc.unpriced) else { throw UsageProjectionFailure.amountOverflow(id) }
        let sorted = acc.models.map { ModelRow(name: $0.key, tokens: $0.value.tokens, micros: $0.value.micros) }
            .sorted { a, b in
                if a.micros != b.micros { return a.micros > b.micros }
                if a.tokens != b.tokens { return a.tokens > b.tokens }
                return Self.less(a.name, b.name)
            }
        let models = sorted.prefix(20).map {
            ModelRow(name: $0.name, tokens: min($0.tokens, acc.tokens), micros: min($0.micros, acc.micros))
        }
        computed[id] = UsageSummaryDay(
            scope: subject == nil ? "group" : "device", subject: subject, tool: tool, day: parts[1],
            micros: acc.micros, tokens: acc.tokens, ledgerTokens: acc.ledgerNull ? nil : acc.ledger,
            unpricedTokens: acc.unpriced, models: Array(models), modelsTruncated: sorted.count > 20 || acc.capped,
            sources: acc.sources.sorted(by: Self.less), partial: acc.partial)
        currentPrints[id] = UsageSummaryFingerprint(full: acc.full, legacy: acc.legacy,
                                                    writers: acc.writers.sorted(by: Self.less),
                                                    handoffs: acc.handoffs.sorted(by: Self.less))
    }
}

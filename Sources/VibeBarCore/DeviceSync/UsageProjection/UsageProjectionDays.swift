import Foundation

extension UsageProjectionContext {
    struct Accumulator {
        var micros: Int64 = 0
        var tokens: Int64 = 0
        var ledger: Int64 = 0
        var ledgerNull = false
        var unpriced: Int64 = 0
        /// Keyed by the name's UTF-8 bytes: model identity is the byte
        /// sequence, so canonically equivalent spellings stay two models.
        var models: [ModelKey: (name: String, tokens: Int64, micros: Int64)] = [:]
        var capped = false
        var sources: Set<String> = []
        var partial = false
        var full: [String: String] = [:]
        var legacy: [String: [String: String]] = [:]
        var writers: Set<String> = []
        var handoffs: Set<String> = []
        /// A sum left `Int64`; the record cannot be published.
        var overflow = false

        /// Checked addition into one amount; saturates and flags on overflow.
        mutating func add(_ field: WritableKeyPath<Accumulator, Int64>, _ amount: Int64) {
            self[keyPath: field] = plus(self[keyPath: field], amount)
        }

        /// The ledger amount, unless `ledger_tokens` is already null: a null
        /// ledger is not published, so it is not accumulated and cannot
        /// overflow (§ 4.5).
        mutating func addLedger(_ amount: Int64) {
            guard !ledgerNull else { return }
            add(\.ledger, amount)
        }

        mutating func plus(_ a: Int64, _ b: Int64) -> Int64 {
            if let value = UsageProjectionContext.checked(a, b) { return value }
            overflow = true
            return b < 0 ? .min : .max
        }

        mutating func model(_ name: String, _ tokens: Int64, _ micros: Int64) {
            let key = ModelKey(name.utf8)
            let previous = models[key] ?? (name, 0, 0)
            models[key] = (previous.name, plus(previous.tokens, tokens), plus(previous.micros, micros))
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
        // A token sum that leaves `Int64` has no price; the sum itself fails
        // the run.
        guard eventTokens(event) != nil else { return nil }
        return UsageEventLedger.syncCostMicros(tool: event.tool, model: event.model, freshInput: event.freshInput,
                                               output: event.output, cacheRead: event.cacheRead,
                                               cacheCreation: event.cacheCreation, cacheCreation1h: event.cache1h,
                                               serviceTier: event.tier)
    }

    /// `fresh_input + output + cache_read + cache_creation`, nil when the
    /// sum leaves `Int64`.
    static func eventTokens(_ event: Event) -> Int64? {
        UsageProjection.total([event.freshInput, event.output, event.cacheRead, event.cacheCreation])
    }

    /// `eventTokens`, noting record `id` and saturating on overflow.
    func tokens(_ event: Event, _ id: @autoclosure () -> String) -> Int64 {
        if let total = Self.eventTokens(event) { return total }
        overflowIDs.insert(id())
        return .max
    }

    /// Digest of one full device's raw rows for a tool and day (fingerprints).
    func fullDigest(_ device: String, _ tool: ToolType, _ day: String) -> String {
        let key = DayKey(device, tool, day)
        var rows: [SyncJSON] = []
        for row in costsByDay[key] ?? [] {
            rows.append(.array([.string("cost"), .string(row.account), .int(row.tokens), .int(row.micros),
                                .array(row.models.map { .array([.string($0.name), .int($0.tokens), .int($0.micros)]) })]))
        }
        for row in tokensByDay[key] ?? [] {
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
        // Ranges and the clock may be values no decoder bounded. A day past
        // each end of the timestamp domain covers every zone offset, so a
        // clamped instant still falls outside the valid labels below.
        func dayLabel(_ t: Int64) -> String {
            let domain = Input.timestamps
            return label(min(max(t, domain.lowerBound - 86_400), domain.upperBound + 86_400), zone: zone)
        }
        let firstValid = Self.utcLabel(Input.timestamps.lowerBound)
        let lastValid = Self.utcLabel(Input.timestamps.upperBound)
        // A clamped instant can fall in year 10000 east of UTC; a longer
        // label is the later one, which byte order alone gets wrong.
        func earlier(_ a: String, _ b: String) -> Bool {
            a.utf8.count == b.utf8.count ? Self.less(a, b) : a.utf8.count < b.utf8.count
        }
        var open: String?
        var all: Set<String> = []
        for range in subject.unknown {
            // `[from, to)` with `to <= from` holds no instant; otherwise
            // `to - 1 >= from` cannot leave `Int64`.
            if let to = range.to, to <= range.from { continue }
            var first = dayLabel(range.from)
            var last = dayLabel(range.to.map { $0 - 1 } ?? now)
            if earlier(first, firstValid) { first = firstValid }
            if earlier(lastValid, last) { last = lastValid }
            guard !earlier(last, first) else { continue }
            if range.to == nil, open.map({ earlier(first, $0) }) ?? true { open = first }
            all.formUnion(labels(from: first, through: last))
        }
        return (open, all)
    }

    /// § 6 steps 5–11. Only subjects in scope are read: an excluded one is in
    /// no record of the result, so nothing of it may fail the run.
    struct DayPass {
        let consume: ([Event]) throws -> Void
        let finish: () throws -> Void
    }

    func buildDays(stream: SelectionStream? = nil) throws {
        let pass = dayPass(arrays: stream == nil)
        if let stream { try stream.scan(pass.consume) }
        else { try pass.consume([]) }
        try pass.finish()
    }

    func dayPass(arrays: Bool = false) -> DayPass {
        let fullDevices = input.devices.filter { $0.kind == .full && !$0.unavailable && inScope($0.id) }.map(\.id)
            .sorted(by: Self.less)
        // The group or custom scope.
        let scopeFacts = counted.filter { inScope($0.subject) }
        // § 4.5: a group record's `ledger_tokens` is null when a full device
        // in the scope has cost coverage and a `usage_cost_day` row for the
        // tool and day but no token coverage. Known before anything is
        // summed, so its ledger rows are never accumulated.
        var nullLedger: Set<String> = []
        for device in fullDevices {
            guard let data = input.full[device], data.costCoverage, !data.tokenCoverage else { continue }
            for row in data.costDays { nullLedger.insert(Self.recordID(nil, row.tool, row.day)) }
        }
        var group: [String: Accumulator] = [:]
        func key(_ tool: ToolType, _ day: String) -> String { tool.rawValue + "|" + day }
        for device in fullDevices {
            guard let data = input.full[device], data.costCoverage, !data.tokenCoverage else { continue }
            for row in data.costDays {
                group[key(row.tool, row.day), default: .init()].ledgerNull = true
            }
        }
        var costExtra: [String: Int64] = [:]
        var ledgerExtra: [String: Int64] = [:]
        var cost = Axis(), ledger = Axis()
        var costShifts: [String: [String: Int64]] = [:]
        var ledgerShifts: [String: [String: Int64]] = [:]
        var fullCopies: [Copy] = [], writerCopies: [Copy] = []
        var writerDays: [String: Set<String>] = [:]
        // Eligibility is the only difference between the two elections.
        let sharedEligibility = !arrays && isGroup && costKeys == tokenKeys
        var deviceDays = legacyDevices
        legacyDevices.removeAll()
        var deviceShifts: [String: [String: Int64]] = [:]
        func reduceBatch() {
            // Each batch contains every competitor for each native ID.
            // Reduce per-device winners before recycling the event buffers.
            if isGroup && !arrays {
                for (id, copies) in Dictionary(grouping: writerCopies, by: \.subject) {
                    guard legacy[id] != nil || (writers[id]?.subject == id && writers[id]?.held == false) else { continue }
                    for copy in Self.best(copies) {
                        addDevice(copy, to: &deviceDays[id, default: [:]][key(copy.event.tool, copy.day), default: .init()])
                    }
                }
                if fullCopies.contains(where: { $0.event.tool == .grok }) {
                    for (id, copies) in Dictionary(grouping: fullCopies, by: \.subject) {
                        for copy in Self.best(copies) where copy.event.tool == .grok {
                            let utc = Self.utcLabel(copy.event.t)
                            guard utc != copy.day else { continue }
                            let k = "\(id)|\(copy.day)|grok"
                            deviceShifts[k, default: [:]][utc] = sum(deviceShifts[k]?[utc] ?? 0, copy.tokens,
                                                                      Self.recordID(id, .grok, utc))
                        }
                    }
                }
            }
            if !legacy.isEmpty {
                for copy in writerCopies where !copy.failed {
                    writerDays[copy.subject, default: []].insert(key(copy.event.tool, copy.day))
                    // A writer can already contribute tomorrow. Open legacy
                    // gaps extend through the subject's current civil date,
                    // even if their first instant is later in that date.
                    if !isGroup, copy.event.t > now, let subject = legacy[copy.subject],
                       let zone = subject.zone, subject.unknown.contains(where: { $0.to == nil }),
                       let interval = calendar(zone).dateInterval(of: .day,
                           for: Date(timeIntervalSince1970: Double(copy.event.t))) {
                        let start = Int64(interval.start.timeIntervalSince1970)
                        let end = Int64(interval.end.timeIntervalSince1970)
                        if start > now, subject.unknown.contains(where: { $0.to == nil && $0.from < end }) {
                            nextPartialChange = min(nextPartialChange, start)
                        }
                    }
                }
            }
            let costBatch: Axis
            let ledgerBatch: Axis
            // A lone full Mac cannot lose to another owner. Only Grok
            // winners can shift its account coverage to a different day.
            if !isGroup, fullDevices.count == 1, writerCopies.isEmpty,
               !fullCopies.contains(where: { $0.event.tool == .grok }) { return }
            if fullCopies.isEmpty && !isGroup {
                // Both axes have exactly the same candidates.
                var best = Axis()
                for copy in writerCopies where !copy.failed {
                    guard let id = copy.event.nativeID else { continue }
                    if let old = best.winners[id], !Self.precedes(copy, old) { continue }
                    best.winners[id] = copy
                }
                costBatch = best
                ledgerBatch = best
            } else {
                let copies = fullCopies + writerCopies
                costBatch = axis(copies, ledger: false)
                ledgerBatch = sharedEligibility ? costBatch : axis(copies, ledger: true)
                mergeLosses(costBatch, into: &cost)
                mergeLosses(ledgerBatch, into: &ledger)
                for copy in fullCopies where copy.event.tool == .grok && Self.utcLabel(copy.event.t) != copy.day {
                    let key = "\(copy.subject)|\(copy.day)|grok"
                    let utc = Self.utcLabel(copy.event.t)
                    let id = Self.recordID(nil, .grok, utc)
                    if costBatch.counts(copy) {
                        costShifts[key, default: [:]][utc] = sum(costShifts[key]?[utc] ?? 0, copy.tokens, id)
                    }
                    if ledgerBatch.counts(copy) {
                        ledgerShifts[key, default: [:]][utc] = ledgerSum(ledgerShifts[key]?[utc] ?? 0, copy.tokens, id, nullLedger)
                    }
                }
            }
            for copy in writerCopies where copy.event.tool == .grok {
                let utc = Self.utcLabel(copy.event.t)
                let key = utc + "|grok"
                let id = Self.recordID(nil, .grok, utc)
                if costBatch.counts(copy) { costExtra[key] = sum(costExtra[key] ?? 0, copy.tokens, id) }
                if ledgerBatch.counts(copy) { ledgerExtra[key] = ledgerSum(ledgerExtra[key] ?? 0, copy.tokens, id, nullLedger) }
            }
            for copy in writerCopies where !copy.failed {
                let inCost = costBatch.counts(copy)
                let inLedger = ledgerBatch.counts(copy)
                guard inCost || inLedger else { continue }
                let k = key(copy.event.tool, copy.day)
                var acc = group.removeValue(forKey: k) ?? Accumulator()
                if inCost {
                    acc.add(\.tokens, copy.tokens)
                    acc.add(\.micros, copy.micros ?? 0)
                    if copy.micros == nil { acc.add(\.unpriced, copy.tokens) }
                    acc.model(copy.event.model, copy.tokens, copy.micros ?? 0)
                }
                if inLedger { acc.addLedger(copy.tokens) }
                acc.sources.insert("writer_hour")
                acc.writers.insert("\(copy.event.owner)@\(copy.subject)")
                acc.handoffs.formUnion(writers[copy.event.owner]?.handoffs ?? [])
                group[k] = acc
            }
        }
        let allowed = Set(fullDevices)
        var labels = [String: [Int64: String]]()
        func consume(_ events: [Event]) throws {
            if !arrays {
                try Task.checkCancellation()
                fullCopies.removeAll(keepingCapacity: true)
                writerCopies.removeAll(keepingCapacity: true)
                for event in events where event.via == nil && event.tool.supportsTokenCost {
                    let id = event.owner
                    if allowed.contains(id) {
                        let day = event.sourceDay ?? ""
                        fullCopies.append(Copy(event: event, full: true, subject: id, day: day,
                            tokens: tokens(event, Self.recordID(id, event.tool, day)), micros: event.basisCost ?? 0))
                    } else if let plan = writers[id], !plan.held, inScope(plan.subject),
                              plan.lower.map({ event.t >= $0 }) ?? true {
                        let day: String
                        if plan.zone == "UTC", event.t >= 0 {
                            let number = event.t / 86400
                            if let cached = labels[plan.zone]?[number] { day = cached }
                            else {
                                day = label(event.t, zone: plan.zone)
                                labels[plan.zone, default: [:]][number] = day
                            }
                        } else { day = label(event.t, zone: plan.zone) }
                        writerCopies.append(Copy(event: event, full: false, subject: plan.subject, day: day,
                            tokens: tokens(event, Self.recordID(plan.subject, event.tool, day)), micros: Self.writerPrice(event)))
                        if event.status != "failed" { contributing.insert(plan.subject) }
                    }
                }
                reduceBatch()
                fullCopies.removeAll(keepingCapacity: true)
                writerCopies.removeAll(keepingCapacity: true)
                return
            }
            for device in fullDevices {
                for event in input.full[device]?.events ?? [] where event.via == nil && event.tool.supportsTokenCost {
                    var event = event
                    event.owner = device
                    let day = event.sourceDay ?? ""
                    fullCopies.append(Copy(event: event, full: true, subject: device, day: day,
                                           tokens: tokens(event, Self.recordID(device, event.tool, day)),
                                           micros: event.basisCost ?? 0))
                }
            }
            for id in writers.keys.sorted(by: Self.less) {
                guard let plan = writers[id], !plan.held, inScope(plan.subject) else { continue }
                for event in input.writerEvents[id] ?? [] where event.via == nil && event.tool.supportsTokenCost {
                    if let lower = plan.lower, event.t < lower { continue }
                    var event = event
                    event.owner = id
                    let day = label(event.t, zone: plan.zone)
                    writerCopies.append(Copy(event: event, full: false, subject: plan.subject, day: day,
                                             tokens: tokens(event, Self.recordID(plan.subject, event.tool, day)),
                                             micros: Self.writerPrice(event)))
                    if event.status != "failed" { contributing.insert(plan.subject) }
                }
            }

            reduceBatch()
        }
        func finish() throws {
            let costRows = fullDevices.flatMap { adjustedCostRows($0, losses: cost.losses) }
            let tokenRows = fullDevices.flatMap { adjustedTokenRows($0, losses: ledger.losses) }
            for (utc, tokens) in legacyUTC {
                let key = utc + "|grok"
                let id = Self.recordID(nil, .grok, utc)
                costExtra[key] = sum(costExtra[key] ?? 0, tokens, id)
                ledgerExtra[key] = ledgerSum(ledgerExtra[key] ?? 0, tokens, id, nullLedger)
            }
            for fact in scopeFacts where fact.tool == .grok {
                let utc = Self.utcLabel(fact.fact.t)
                let key = utc + "|grok"
                let id = Self.recordID(nil, .grok, utc)
                costExtra[key] = sum(costExtra[key] ?? 0, fact.tokens, id)
                ledgerExtra[key] = ledgerSum(ledgerExtra[key] ?? 0, fact.tokens, id, nullLedger)
            }
            let costTable = accountTable(observed: costRows, combine: true, ledger: nil,
                                         counted: [], covered: costExtra, shifts: costShifts)
            let ledgerTable = ledgerOnly(nullLedger) {
                accountTable(observed: costRows, combine: true, ledger: tokenRows,
                             counted: [], covered: ledgerExtra, shifts: ledgerShifts)
            }

            for row in costTable {
                let k = key(row.tool, row.day)
                group[k, default: .init()].add(\.tokens, row.tokens)
                group[k]?.add(\.micros, row.micros)
                for model in row.models { group[k]?.model(model.name, model.tokens, model.micros) }
                if row.capped { group[k]?.capped = true }
                group[k]?.sources.insert("full_snapshot")
                group[k]?.full[row.device] = fullDigest(row.device, row.tool, row.day)
            }
            for row in ledgerTable {
                let k = key(row.tool, row.day)
                group[k, default: .init()].addLedger(row.tokens)
                group[k]?.sources.insert("full_snapshot")
                group[k]?.full[row.device] = fullDigest(row.device, row.tool, row.day)
            }
            for fact in scopeFacts {
                let k = key(fact.tool, fact.day)
                var acc = group[k] ?? Accumulator()
                add(fact, to: &acc)
                group[k] = acc
            }

            for (k, delta) in legacyTotals {
                var acc = group.removeValue(forKey: k) ?? Accumulator()
                acc.add(\.tokens, delta.tokens)
                acc.addLedger(delta.tokens)
                acc.add(\.micros, delta.micros)
                acc.add(\.unpriced, delta.unpriced)
                acc.overflow = acc.overflow || delta.overflow
                acc.sources.insert("legacy_hour")
                acc.handoffs.formUnion(delta.handoffs)
                acc.legacy = delta.legacy
                group[k] = acc
            }
            if let legacyModels {
                // Include existing models in the merge, so truncation only
                // compares complete totals for every UTF-8 identity.
                for k in legacyTotals.keys {
                    for (_, m) in group[k]?.models ?? [:] {
                        try legacyModels.add(.init(day: k, model: m.name, tokens: m.tokens, micros: m.micros))
                    }
                    group[k]?.models.removeAll()
                }
                try legacyModels.finish { item in
                    var acc = group.removeValue(forKey: item.day) ?? Accumulator()
                    acc.model(item.model, item.tokens, item.micros)
                    if acc.models.count > 20 {
                        acc.capped = true
                        let worst = acc.models.min { a, b in
                            if a.value.micros != b.value.micros { return a.value.micros < b.value.micros }
                            if a.value.tokens != b.value.tokens { return a.value.tokens < b.value.tokens }
                            return b.key.lexicographicallyPrecedes(a.key)
                        }
                        if let worst { acc.models[worst.key] = nil }
                    }
                    group[item.day] = acc
                }
            }
            var device = deviceDays
            if isGroup {
                for id in fullDevices {
                    guard let data = input.full[id] else { continue }
                    let own = Self.best(fullCopies.filter { $0.event.owner == id })
                    let raw = rawRows(id)
                    let table = accountTable(observed: raw, combine: false, ledger: nil, counted: own, covered: [:], subject: id, shifts: deviceShifts)
                    var accs = device.removeValue(forKey: id) ?? [:]
                    let cursorRows = Dictionary(grouping: table.filter { $0.tool == .cursor }, by: \.day)
                    for day in cursorRows.keys.sorted(by: Self.less) {
                        let combined = Self.combineCursor(cursorRows[day] ?? [])
                        let k = key(.cursor, day)
                        accs[k, default: .init()].add(\.tokens, combined.tokens)
                        accs[k]?.add(\.micros, combined.micros)
                        if combined.overflow { accs[k]?.overflow = true }
                        accs[k]?.sources.insert("full_snapshot")
                    }
                    for row in table where row.tool != .cursor {
                        let k = key(row.tool, row.day)
                        accs[k, default: .init()].add(\.tokens, row.tokens)
                        accs[k]?.add(\.micros, row.micros)
                        for model in row.models { accs[k]?.model(model.name, model.tokens, model.micros) }
                        if row.capped { accs[k]?.capped = true }
                        accs[k]?.sources.insert("full_snapshot")
                    }
                    if data.tokenCoverage {
                        for row in accountTable(observed: raw, combine: false, ledger: rawTokenRows(id), counted: own,
                                                covered: [:], subject: id, shifts: deviceShifts) {
                            let k = key(row.tool, row.day)
                            accs[k, default: .init()].addLedger(row.tokens)
                            accs[k]?.sources.insert("full_snapshot")
                        }
                    } else if data.costCoverage {
                        for row in data.costDays {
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
                    var accs = device.removeValue(forKey: id) ?? [:]
                    for copy in Self.best(writerCopies.filter { $0.subject == id }) {
                        let k = key(copy.event.tool, copy.day)
                        var acc = accs[k] ?? Accumulator()
                        addDevice(copy, to: &acc)
                        accs[k] = acc
                    }
                    if !accs.isEmpty { device[id] = accs }
                }
                for id in legacy.keys.sorted(by: Self.less) {
                    var accs = device.removeValue(forKey: id) ?? [:]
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

            // Partial days (§ 8.7, § 9.2), per day: only a tool and day on which
            // the subject itself has usage — its counted legacy facts and the
            // writer events counted under it — marks its device record and the
            // group record. No zero record is written for the rest of the
            // unknown range, and other devices' records are not marked; the
            // state record carries the range.
            for id in legacy.keys.sorted(by: Self.less) where inScope(id) {
                guard let subject = legacy[id] else { continue }
                let marks = partialLabels(subject)
                partialDays[id] = marks.all
                guard !marks.all.isEmpty else { continue }
                var used = Set(counted.filter { $0.subject == id }.map { key($0.tool, $0.day) })
                used.formUnion(writerDays[id] ?? [])
                used.formUnion(legacyUsed[id] ?? [])
                for k in used {
                    guard let day = k.split(separator: "|").last.map(String.init), marks.all.contains(day) else { continue }
                    if group[k] != nil { group[k]?.partial = true }
                    if isGroup, device[id]?[k] != nil { device[id]?[k]?.partial = true }
                }
            }

            // § 4.5: every record that cannot be published is collected first,
            // device and group alike, and the least id in UTF-8 order is the one
            // the run fails with.
            var records: [(subject: String?, accs: [String: Accumulator])] = [(nil, group)]
            for id in device.keys { records.append((id, device[id] ?? [:])) }
            for (subject, accs) in records {
                for (k, acc) in accs where !Self.publishable(acc) {
                    let parts = k.split(separator: "|").map(String.init)
                    if let tool = ToolType(rawValue: parts[0]) { overflowIDs.insert(Self.recordID(subject, tool, parts[1])) }
                }
            }
            if let first = overflowIDs.min(by: Self.less) { throw UsageProjectionFailure.amountOverflow(first) }

            for k in group.keys.sorted(by: Self.less) {
                store(subject: nil, key: k, group[k]!)
            }
            for id in device.keys.sorted(by: Self.less) {
                for k in (device[id] ?? [:]).keys.sorted(by: Self.less) { store(subject: id, key: k, device[id]![k]!) }
            }
        }
        return DayPass(consume: consume, finish: finish)
    }

    /// Checked addition into a ledger-only sum feeding record `id`; when that
    /// record's ledger is null the sum saturates without noting it.
    private func ledgerSum(_ a: Int64, _ b: Int64, _ id: String, _ nullLedger: Set<String>) -> Int64 {
        guard nullLedger.contains(id) else { return sum(a, b, id) }
        return Self.checked(a, b) ?? (b < 0 ? .min : .max)
    }

    /// Runs a ledger-only computation; an overflow it notes for a record
    /// whose ledger is null is dropped, since that ledger is never published.
    private func ledgerOnly<T>(_ nullLedger: Set<String>, _ body: () -> T) -> T {
        let before = overflowIDs
        let value = body()
        overflowIDs = before.union(overflowIDs.subtracting(nullLedger))
        return value
    }

    /// § 4.5 bounds: every published amount within `SyncCostAuthority.limit`
    /// and no sum that left `Int64`. A null ledger is not bounded.
    private static func publishable(_ acc: Accumulator) -> Bool {
        let limit = SyncCostAuthority.limit
        return !acc.overflow && (0...limit).contains(acc.tokens) && (0...limit).contains(acc.micros)
            && (acc.ledgerNull || (0...limit).contains(acc.ledger)) && acc.unpriced >= 0 && acc.unpriced <= acc.tokens
    }

    func add(_ fact: CountedFact, to acc: inout Accumulator, retainID: Bool = true) {
        acc.add(\.tokens, fact.tokens)
        acc.addLedger(fact.tokens)
        acc.add(\.micros, fact.micros ?? 0)
        if fact.micros == nil { acc.add(\.unpriced, fact.tokens) }
        if let model = fact.fact.m { acc.model(model, fact.tokens, fact.micros ?? 0) }
        acc.sources.insert("legacy_hour")
        if retainID { acc.legacy[fact.subject, default: [:]][fact.fact.lid] = fact.fact.hash }
        if let via = legacy[fact.subject]?.via { acc.handoffs.formUnion(vias[via]?.applied ?? []) }
    }

    private func addDevice(_ copy: Copy, to acc: inout Accumulator) {
        acc.add(\.tokens, copy.tokens)
        acc.addLedger(copy.tokens)
        acc.add(\.micros, copy.micros ?? 0)
        if copy.micros == nil { acc.add(\.unpriced, copy.tokens) }
        acc.model(copy.event.model, copy.tokens, copy.micros ?? 0)
        acc.sources.insert("writer_hour")
        acc.writers.insert("\(copy.event.owner)@\(copy.subject)")
        acc.handoffs.formUnion(writers[copy.event.owner]?.handoffs ?? [])
    }

    private func store(subject: String?, key: String, _ acc: Accumulator) {
        let parts = key.split(separator: "|").map(String.init)
        guard parts.count == 2, let tool = ToolType(rawValue: parts[0]) else { return }
        let id = UsageSummaryDay.identifier(subject: subject, tool: tool, day: parts[1])
        let sorted = acc.models.values.map { ModelRow(name: $0.name, tokens: $0.tokens, micros: $0.micros) }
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

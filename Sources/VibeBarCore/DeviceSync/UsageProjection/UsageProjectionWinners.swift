import Foundation

extension UsageProjectionContext {
    /// One copy of a request that passed steps 2–4 in some scope.
    struct Copy {
        var event: Event
        var full: Bool
        /// The device for a full copy; the subject a writer copy counts under.
        var subject: String
        /// A writer copy's day label in its subject's zone; a full copy's `source_day`.
        var day: String
        var tokens: Int64
        /// Writer: reported cost or the projector's price, nil when unpriced.
        /// Full: `COALESCE(basis_cost, 0)`.
        var micros: Int64?
        var failed: Bool { event.status == "failed" }
        var rank: Int64 { full ? 0 : 1 }
    }

    struct Loss {
        var tokens: Int64 = 0
        var micros: Int64 = 0
        var models: [String: (tokens: Int64, micros: Int64)] = [:]
    }

    struct Axis {
        var winners: [String: Copy] = [:]
        /// `device|tool|day` → what that device's row loses.
        var losses: [String: Loss] = [:]

        /// A writer copy is added on this axis only when it is the winner or
        /// carries no portable id.
        func counts(_ copy: Copy) -> Bool {
            guard !copy.failed else { return false }
            guard let id = copy.event.nativeID else { return true }
            guard let winner = winners[id] else { return false }
            return winner.event.owner == copy.event.owner && winner.event.recordKey == copy.event.recordKey
                && winner.event.position == copy.event.position && winner.event.wireID == copy.event.wireID
        }
    }

    /// V2 § 12's ranking as `chooseWinners` orders it: rank, highest parser,
    /// lowest device, record id and position descending, record key.
    static func precedes(_ a: Copy, _ b: Copy) -> Bool {
        if a.rank != b.rank { return a.rank < b.rank }
        if a.event.parser != b.event.parser { return a.event.parser > b.event.parser }
        if a.event.owner != b.event.owner { return less(a.event.owner, b.event.owner) }
        return withinDevice(a, b)
    }

    /// The `ROW_NUMBER` order of the adjusted views, within one device.
    static func withinDevice(_ a: Copy, _ b: Copy) -> Bool {
        if a.rank != b.rank { return a.rank < b.rank }
        if a.event.parser != b.event.parser { return a.event.parser > b.event.parser }
        if a.event.wireID != b.event.wireID { return less(b.event.wireID, a.event.wireID) }
        if a.event.position != b.event.position { return a.event.position > b.event.position }
        return less(a.event.recordKey, b.event.recordKey)
    }

    func hasCostRow(_ device: String, _ tool: ToolType, _ day: String) -> Bool {
        guard let data = input.full[device], data.costCoverage else { return false }
        return data.costDays.contains { $0.tool == tool && $0.day == day }
    }

    func hasTokenRow(_ device: String, _ tool: ToolType, _ day: String) -> Bool {
        guard let data = input.full[device], data.tokenCoverage else { return false }
        return data.tokenDays.contains { $0.tool == tool && $0.day == day }
    }

    /// § 6 steps 5–6 on one axis: the winner per portable id among that
    /// axis's candidates, and one deduction per losing full device.
    func axis(_ copies: [Copy], ledger: Bool) -> Axis {
        var result = Axis()
        var byID: [String: [Copy]] = [:]
        for copy in copies where !copy.failed {
            guard let id = copy.event.nativeID else { continue }
            if copy.full {
                let eligible = ledger ? hasTokenRow(copy.subject, copy.event.tool, copy.day)
                    : hasCostRow(copy.subject, copy.event.tool, copy.day)
                guard eligible else { continue }
            }
            byID[id, default: []].append(copy)
        }
        for id in byID.keys.sorted(by: Self.less) {
            let candidates = byID[id] ?? []
            guard let winner = candidates.min(by: Self.precedes) else { continue }
            result.winners[id] = winner
            let losers = Dictionary(grouping: candidates.filter { $0.full && $0.event.owner != winner.event.owner },
                                    by: \.event.owner)
            for owner in losers.keys.sorted(by: Self.less) {
                guard let copy = losers[owner]?.min(by: Self.withinDevice) else { continue }
                let key = "\(owner)|\(copy.event.tool.rawValue)|\(copy.day)"
                var loss = result.losses[key] ?? Loss()
                loss.tokens += copy.tokens
                loss.micros += copy.micros ?? 0
                let previous = loss.models[copy.event.model] ?? (0, 0)
                loss.models[copy.event.model] = (previous.tokens + copy.tokens, previous.micros + (copy.micros ?? 0))
                result.losses[key] = loss
            }
        }
        return result
    }

    /// `adjustedModels`: each model row loses its deduction, bounded by
    /// what the day row still has.
    static func adjust(_ models: [ModelRow], losses: [String: (tokens: Int64, micros: Int64)]?, tokens: Int64,
                       micros: Int64) -> [ModelRow] {
        var remainingTokens = tokens
        var remainingMicros = micros
        return models.map { row in
            let lost = losses?[row.name]
            let count = min(remainingTokens, max(0, row.tokens - (lost?.tokens ?? 0)))
            let amount = min(remainingMicros, max(0, row.micros - (lost?.micros ?? 0)))
            remainingTokens -= count
            remainingMicros -= amount
            return ModelRow(name: row.name, tokens: count, micros: amount)
        }
    }

    /// The step-6 cost baseline of one full device: its rows less the
    /// deductions of the cost axis, clamped at zero.
    func adjustedCostRows(_ device: String, losses: [String: Loss]?) -> [TableRow] {
        guard let data = input.full[device], data.costCoverage else { return [] }
        return data.costDays.map { row in
            let gx = row.account.hasPrefix("gx-")
            let loss = gx ? nil : losses?["\(device)|\(row.tool.rawValue)|\(row.day)"]
            let tokens = max(0, row.tokens - (loss?.tokens ?? 0))
            let micros = max(0, row.micros - (loss?.micros ?? 0))
            return TableRow(device: device, tool: row.tool, day: row.day, account: row.account, tokens: tokens,
                            micros: micros, models: Self.adjust(row.models, losses: loss?.models, tokens: tokens,
                                                                 micros: micros),
                            capped: row.models.count >= 20)
        }
    }

    func adjustedTokenRows(_ device: String, losses: [String: Loss]?) -> [TableRow] {
        guard let data = input.full[device], data.tokenCoverage else { return [] }
        return data.tokenDays.map { row in
            let loss = losses?["\(device)|\(row.tool.rawValue)|\(row.day)"]
            return TableRow(device: device, tool: row.tool, day: row.day, account: "",
                            tokens: max(0, row.tokens - (loss?.tokens ?? 0)), micros: 0, models: [], capped: false)
        }
    }
}

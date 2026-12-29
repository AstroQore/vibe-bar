import Foundation
import Synchronization

/// One immutable adoption shared by the cost service and ledger. Never
/// synthesize a group by summing device views (different winner sets).
struct AdoptedUsage: Equatable, Sendable {
    // Only derived rows survive a query. Reopen and verify the exact generation on a miss.
    final class ProjectionCache: Sendable {
        struct Rows: Sendable {
            let subjects: Set<String>
            let days: [UsageSummaryDay]
            let expired: [String]
            let expiredTools: [String: Set<ToolType>]
            var refreshAt: ContinuousClock.Instant = .now
            var stale = false
            var expedited = false
        }
        private let entries = Mutex<[Rows]>([])
        private let publication = Mutex((revision: UInt64(0), pending: false))
        var revision: UInt64 { publication.withLock { $0.revision } }
        func consumePublication() -> Bool {
            publication.withLock { state in
                defer { state.pending = false }
                return state.pending
            }
        }

        // One flight per scope spans compatible numeric generations.
        // The lane owns no snapshot chain. Only its latest destination
        // may receive the completed result as a newer stale value.
        private final class Lane: Sendable {
            struct State {
                weak var latest: ProjectionCache?
                var tasks: [Set<String>: Task<Void, Never>] = [:]
                var retired = false
            }
            let state = Mutex(State())
        }
        private let laneRef = Mutex(Lane())
        private var lane: Lane { laneRef.withLock { $0 } }

        func inherit(_ old: ProjectionCache) {
            guard old !== self else { return }
            let shared = old.lane
            shared.state.withLock { state in
                guard !state.retired else { return }
                let deadline = old.clock.withLock { $0.nextChange }
                clock.withLock { $0.nextChange = min($0.nextChange, deadline) }
                let prior = old.entries.withLock { $0 }
                entries.withLock { rows in
                    rows = prior.map { row in
                        var copy = row
                        copy.stale = true
                        return copy
                    }
                }
                laneRef.withLock { $0 = shared }
                state.latest = self
            }
        }

        var retired: Bool { lane.state.withLock { $0.retired } }

        func continues(_ old: ProjectionCache?) -> Bool { lane === old?.lane }

        func force() {
            entries.withLock { rows in
                for i in rows.indices where rows[i].stale {
                    rows[i].refreshAt = .now
                    rows[i].expedited = true
                }
            }
        }
        func launch(_ scope: Set<String>, work: @escaping @Sendable () async -> Void) {
            let shared = lane
            shared.state.withLock { state in
                guard !state.retired, state.tasks[scope] == nil,
                      state.latest == nil || state.latest === self else { return }
                // Consume only on admission, under the same lock as
                // inheritance. A force arriving afterwards belongs to
                // the next calculation.
                entries.withLock { rows in
                    if let i = rows.firstIndex(where: { $0.subjects == scope }) {
                        rows[i].expedited = false
                    }
                }
                state.tasks[scope] = Task.detached(priority: .utility) {
                    await work()
                    shared.state.withLock { $0.tasks[scope] = nil }
                }
            }
        }

        func cancel() {
            let tasks = lane.state.withLock { state in
                state.retired = true
                state.latest = nil
                return Array(state.tasks.values)
            }
            for task in tasks { task.cancel() }
        }
        func isUpdating(_ scope: Set<String>) -> Bool {
            entries.withLock { $0.contains { $0.subjects == scope && $0.stale } }
        }

        func lookup(_ subjects: Set<String>) -> Rows? {
            entries.withLock { rows in
                guard let i = rows.firstIndex(where: { $0.subjects == subjects }) else { return nil }
                let hit = rows.remove(at: i)
                rows.append(hit)
                return hit
            }
        }

        func publish(_ result: Rows) throws {
            try lane.state.withLock { state in
                try Task.checkCancellation()
                guard !state.retired else { throw CancellationError() }
                if let latest = state.latest, latest !== self {
                    var forwarded = result
                    forwarded.stale = true
                    let deadline = clock.withLock { $0.nextChange }
                    latest.clock.withLock { $0.nextChange = min($0.nextChange, deadline) }
                    latest.install(forwarded, replacingStaleOnly: true)
                } else {
                    install(result, replacingStaleOnly: false)
                }
            }
        }

        private func install(_ result: Rows, replacingStaleOnly: Bool) {
            entries.withLock { rows in
                if replacingStaleOnly && rows.contains(where: { $0.subjects == result.subjects && !$0.stale }) { return }
                if rows.count >= 4 || rows.contains(where: { $0.subjects == result.subjects }) {
                    publication.withLock { $0.revision &+= 1; $0.pending = true }
                }
                var replacement = result
                // Completion from an older flight must not consume a
                // refresh requested for the newer generation.
                if replacingStaleOnly, rows.contains(where: { $0.subjects == result.subjects && $0.expedited }) {
                    replacement.refreshAt = .now
                    replacement.expedited = true
                }
                rows.removeAll { $0.subjects == result.subjects }
                if rows.count >= 4 { rows.removeFirst() }
                rows.append(replacement)
            }
        }
        let prefix = Mutex<SelectionPrefix?>(nil)
        struct Clock {
            var asOf: Int64?
            var nextChange: Int64 = .max
        }
        let clock = Mutex(Clock())
        #if DEBUG
        let calculations = Mutex(0)
        let runs = Mutex(0)
        #endif
    }

    struct SelectionInput: Equatable, Sendable {
        let cache = ProjectionCache()
        var publisher: String? = nil
        var claim: String? = nil
        var input: UsageSummaryInput
        let mark: SyncStore.UsageSummaryReadMark
        let local: UsageAuthorityLocalEvidence
        var excludingEarly: Set<String> = []
        var reopen: (@Sendable () async throws -> UsageAuthoritySnapshot)? = nil
        var stream: SelectionStream? = nil
        var suffix: SelectionStream? = nil
        var cut: String? = nil
        var prepared: ProjectionCache.Rows? = nil

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.mark.matchesUsageControls(rhs.mark) && lhs.local.sameContent(rhs.local) && lhs.input.pricing == rhs.input.pricing
                && lhs.excludingEarly == rhs.excludingEarly && lhs.input.closedGrants == rhs.input.closedGrants
                && lhs.timeKey == rhs.timeKey
        }

        // A clock tick alone is not content. Advance the lazy reader
        // until a previously projected day freezes or a deferred fact is due.
        var timeKey: Int64 = 0

        func advance(to timestamp: Int64) -> Bool {
            cache.clock.withLock { clock in
                guard timestamp >= (clock.asOf ?? input.now), timestamp < clock.nextChange else { return false }
                clock.asOf = timestamp
                return true
            }
        }

        // The shared worker serializes misses. Never hold the cache
        // lock over SQLite or projection work.
        func projectedRows(_ subjects: Set<String>) throws -> ProjectionCache.Rows {
            try Task.checkCancellation()
            if let prepared, prepared.subjects == subjects { return prepared }
            if let hit = cache.lookup(subjects), !hit.stale { return hit }
            #if DEBUG
            cache.calculations.withLock { $0 += 1 }
            #endif
            let start = ContinuousClock.now
            let projection = try project(subjects)
            var rows = ProjectionCache.Rows(subjects: subjects, days: projection.days,
                expired: projection.expiredDays, expiredTools: projection.expiredTools)
            rows.refreshAt = .now + UsageRefreshPolicy.rest(after: start.duration(to: .now))
            try cache.publish(rows)
            return rows
        }

        func project(_ subjects: Set<String>) throws -> UsageProjectionResult {
            dispatchPrecondition(condition: .notOnQueue(.main))
            #if DEBUG
            cache.runs.withLock { $0 += 1 }
            #endif
            var copy = input
            copy.now = cache.clock.withLock { $0.asOf } ?? input.now
            copy.scope = .custom(subjects)
            guard reopen == nil || stream != nil else { throw UsageAuthoritySnapshotError.changing }
            let eligible = SelectionPrefix.eligible(copy, subjects: subjects)
            let prior = cache.prefix.withLock { $0 }
            let reuse = eligible && prior?.subjects == subjects && prior?.pricing == copy.pricing && cut != nil && suffix != nil
            let prefix = reuse ? prior?.days.filter { $0.day < (cut ?? "") } ?? [] : []
            var computed: [UsageSummaryDay] = []
            let projection = try UsageProjection.calculate(copy, stream: (reuse ? suffix : stream) ?? .arrays(copy),
                prefix: prefix, capture: eligible ? { computed = $0 } : nil)
            try Task.checkCancellation()
            let result = try finish(projection, copy: copy, subjects: subjects)
            if eligible, let generation = local.usageGeneration {
                cache.prefix.withLock { $0 = SelectionPrefix(generation: generation, subjects: subjects,
                    pricing: copy.pricing, days: computed) }
            }
            return result
        }

        func projections(group: Set<String>, cards: Set<String>) throws -> [Set<String>: UsageProjectionResult] {
            guard !cards.isEmpty else { return [group: try project(group)] }
            try Task.checkCancellation()
            guard input.pricing.revision == PricingResolver.activeRevision else { throw UsageProjectionFailure.pricingMismatch }
            guard Set(input.devices.map(\.id)).count == input.devices.count else { return [group: try project(group)] }
            guard reopen == nil || stream != nil else { throw UsageAuthoritySnapshotError.changing }
            #if DEBUG
            cache.runs.withLock { $0 += 1 }
            #endif
            let timestamp = cache.clock.withLock { $0.asOf } ?? input.now
            let passes = try Set(cards.map { Set([$0]) }).union([group]).map { subjects in
                var copy = input
                copy.now = timestamp
                copy.scope = .custom(subjects)
                let context = try UsageProjection.prepare(copy, reader: stream?.legacyReader)
                return (subjects, context, context.dayPass())
            }
            try (stream ?? .arrays(input)).scan { events in
                for (_, _, pass) in passes { try pass.consume(events) }
            }
            var results: [Set<String>: UsageProjectionResult] = [:]
            for (scope, context, pass) in passes {
                try Task.checkCancellation()
                try pass.finish()
                try context.finalise()
                context.buildStates()
                var raw = context.summarise()
                raw.nextPartialChange = context.nextPartialChange
                results[scope] = try finish(raw, copy: context.input, subjects: scope)
            }
            guard input.pricing.revision == PricingResolver.activeRevision else { throw UsageProjectionFailure.pricingMismatch }
            return results
        }

        private func finish(_ raw: UsageProjectionResult, copy: UsageSummaryInput,
                            subjects: Set<String>) throws -> UsageProjectionResult {
            var result = raw
            // A writer's last hourly contender can age out entirely. The
            // accepted device day proves coverage, but its aggregate cannot
            // be deduplicated against an arbitrary subset of other writers.
            let aliases = AdoptedUsage.writerAliases(input.reference.states)
            // Match finalise() on the reader. A publisher with a later
            // clock may already have frozen a day we can still recompute.
            let retention = UsageProjection.retention(copy.now)
            for row in input.reference.days {
                guard let owner = row.subject, subjects.contains(aliases[owner] ?? owner),
                      row.sources.contains("writer_hour") || row.sources.contains("legacy_hour"),
                      UsageProjection.isFinal(row.day, retention: retention) else { continue }
                result.expiredTools[row.day, default: []].insert(row.tool)
            }
            result.expiredDays = Set(result.expiredDays).union(result.expiredTools.keys).sorted()
            try Task.checkCancellation()
            var next = result.nextPartialChange
            func consider(_ day: String) {
                guard let earliest = UsageProjection.earliest(day) else { return }
                let transition = earliest + 400 * 86400 - 48 * 3600
                if transition > copy.now { next = min(next, transition) }
            }
            for row in result.days { consider(row.day) }
            for row in copy.reference.days where row.subject != nil &&
                (row.sources.contains("writer_hour") || row.sources.contains("legacy_hour")) {
                consider(row.day)
            }
            for feed in copy.legacyFeeds {
                for fact in feed.facts where fact.t > copy.now { next = min(next, fact.t) }
            }
            for set in copy.trusted {
                for fact in set.facts where fact.t > copy.now { next = min(next, fact.t) }
            }
            try Task.checkCancellation()
            try cache.clock.withLock { clock in
                guard (clock.asOf ?? copy.now) < next else { throw UsageAuthoritySnapshotError.changing }
                clock.nextChange = min(clock.nextChange, next)
            }
            return result
        }
    }
    static func deferred(digest: String, days: [UsageSummaryDay], states: [UsageSummaryState],
                         hidden: Set<String>, loss: String?, preferences: DeviceSyncPreferences,
                         selection: SelectionInput?) -> AdoptedUsage {
        let aliases = writerAliases(states)
        // A bound writer has no early Mac baseline. Match attachSelection:
        // filtering its alias would suppress an independent subject.
        let writers = Set(selection?.input.devices.filter { $0.kind == .writer }.map(\.id) ?? [])
        let filtered = Set(preferences.excludedLegacyDevices.compactMap { id -> String? in
            let normalized = aliases[id] ?? id
            return normalized.hasPrefix("s-") || writers.contains(id) ? nil : normalized
        })
        let independent = days.filter { row in
            guard let owner = row.subject else { return false }
            return !filtered.contains(aliases[owner] ?? owner)
        }
        var pending = AdoptedUsage(digest: digest, days: independent, states: states, hidden: hidden,
            status: .waitingForEvidence, unrecoverableThrough: loss)
        pending.deferredCards = filtered
        pending.excludedCostDevices = preferences.excludedCostDevices
        pending.selection = selection
        pending.refreshing = true
        return pending
    }

    // An accepted group can be shown before the selection index catches
    // up. Preserve its authorization separately from the optional index.
    struct ReadAuthority: Sendable, Equatable {
        let mark: SyncStore.UsageSummaryReadMark
        let devices: [String: UsageAuthorityLocalEvidence.Device]
        let closed: Set<String>

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.mark.matchesUsageAuthority(rhs.mark) && lhs.devices == rhs.devices && lhs.closed == rhs.closed
        }
    }
    var publishedAuthority: ReadAuthority?
    var localProjection = false
    var projectedAt: Date?
    // Local replay can remove every row of a withdrawn subject. Keep the
    // pre-replay authorization comparison independent of rendered rows.
    var sourceHidden: Set<String>?
    var authorizationHidden: Set<String> { sourceHidden ?? hidden }
    var selection: SelectionInput?
    var refreshing = false
    var deferredCards = Set<String>()
    var replayRunning = false
    var pendingFallbackGroup = false
    var awaitingFirstProjection: Bool { refreshing && ((refreshAt == nil && !replayRunning) || pendingFallbackGroup) }
    var refreshAt: ContinuousClock.Instant?
    func updating(_ devices: UsageDeviceSelection, local: String) -> Bool {
        if case .devices(let ids) = devices {
            let keys = normalized(ids, local: local)
            if keys.count > 1 { return selection?.cache.isUpdating(keys) == true }
        }
        return !devices.usesLocalLedger && refreshing
    }
    var excludedCostDevices: Set<String> = []

    let digest: String
    let unrecoverableThrough: String?
    let group: [UsageSummaryDay]
    private(set) var devices: [String: [UsageSummaryDay]]
    private(set) var expiredByDevice: [String: [String]] = [:]
    let states: [UsageSummaryState]
    let hidden: Set<String>
    let aliases: [String: String]

    static func writerAliases(_ states: [UsageSummaryState]) -> [String: String] {
        var aliases: [String: String] = [:]
        for state in states where state.link == "bound" && state.subject.hasPrefix("s-") {
            for writer in state.writers { aliases[writer] = state.subject }
        }
        return aliases
    }

    var waitingForRepublication: Set<String> {
        hidden.union(aliases.compactMap { hidden.contains($0.value) ? $0.key : nil })
    }

    func normalized(_ ids: Set<String>, local: String) -> Set<String> {
        Set(ids.map {
            let id = $0 == UsageDeviceSelection.localIdentifier ? local : $0
            return aliases[id] ?? id
        })
    }
    let expired: [String]
    private(set) var expiredTools: [String: Set<ToolType>] = [:]
    private(set) var expiredCardTools: [String: [String: Set<ToolType>]] = [:]

    static func affected(_ days: [String], by map: [String: Set<ToolType>], tools: [ToolType]?) -> [String] {
        guard let tools else { return days }
        return days.filter { map[$0]?.isDisjoint(with: tools) != true }
    }

    var status: SyncUsageSummary.ReadResult.Status
    var unavailable: Bool {
        status == .recoveryRequired || (status == .waitingForEvidence && group.isEmpty && devices.isEmpty)
    }

    init(digest: String, days: [UsageSummaryDay], states: [UsageSummaryState],
         hidden: Set<String> = [], custom: UsageProjectionResult? = nil,
         status: SyncUsageSummary.ReadResult.Status = .current, unrecoverableThrough: String? = nil) {
        self.digest = digest
        self.unrecoverableThrough = unrecoverableThrough
        self.states = states
        self.status = status
        // A republished withdrawal can keep independent writer rows and
        // zeroed unavailable days. Never expose residual subject history.
        let residual = Set(days.compactMap { $0.final == "unavailable" ? nil : $0.subject })
        let hidden = hidden.union(states.compactMap {
            $0.history == "withdrawn" && residual.contains($0.subject) ? $0.subject : nil
        })
        self.hidden = hidden
        aliases = Self.writerAliases(states)
        let groupRows = custom?.days ?? days.filter { $0.subject == nil }
        expiredTools = custom?.expiredTools ?? [:]
        for row in groupRows where row.final == "unavailable" {
            expiredTools[row.day, default: []].insert(row.tool)
        }
        let unavailableDays = groupRows.compactMap { $0.final == "unavailable" ? $0.day : nil }
        expired = Set(custom?.expiredDays ?? []).union(unavailableDays).sorted()
        group = hidden.isEmpty ? groupRows.filter { $0.final != "unavailable" } : []
        var cards: [String: [UsageSummaryDay]] = [:]
        for day in days {
            if let subject = day.subject { cards[subject, default: []].append(day) }
        }
        let original = cards
        for writer in aliases.keys.sorted() {
            guard let subject = aliases[writer] else { continue }
            guard let earlier = cards.removeValue(forKey: writer) else { continue }
            // A frozen writer record survives a later bind byte for byte.
            // Prefer the subject for the same finalized tool and day.
            let subjectRows = original[subject] ?? []
            let present = Set(subjectRows.map { $0.tool.rawValue + "/" + $0.day })
            let covered = Set(subjectRows.filter { $0.sources.contains("writer_hour") }.map { $0.tool.rawValue + "/" + $0.day })
            cards[subject, default: []] += earlier.filter {
                let key = $0.tool.rawValue + "/" + $0.day
                if $0.final == "unavailable" { return !present.contains(key) }
                return $0.final == nil || !covered.contains(key)
            }
        }
        for subject in hidden { cards[subject] = nil }
        for (id, rows) in cards {
            for row in rows where row.final == "unavailable" {
                expiredCardTools[id, default: [:]][row.day, default: []].insert(row.tool)
            }
            let lost = Set(rows.compactMap { $0.final == "unavailable" ? $0.day : nil })
            if !lost.isEmpty { expiredByDevice[id] = lost.sorted() }
        }
        devices = cards.mapValues { $0.filter { $0.final != "unavailable" } }
    }

    // Called once on the sync engine, never while rendering a card.
    mutating func attachSelection(_ input: SelectionInput?, excludingEarly: Set<String>,
                                  projections: [Set<String>: UsageProjectionResult] = [:]) throws {
        selection = input
        for owner in normalized(excludingEarly, local: UsageDeviceSelection.localIdentifier) where !hidden.contains(owner) {
            // Only full Mac cost/token snapshots carry the early bit. A
            // bound writer supplies hourly facts, never early daily rows.
            guard !owner.hasPrefix("s-") else { continue }
            guard let input else { devices[owner] = nil; continue }
            let projected = try projections[[owner]] ?? input.project([owner])
            // Preserve finalized rows backed by retained non-early input.
            // A custom projection deliberately omits every final day.
            let data = input.input.full[owner]
            let retained = Set((data?.costDays ?? []).map { $0.tool.rawValue + "/" + $0.day }
                + (data?.tokenDays ?? []).map { $0.tool.rawValue + "/" + $0.day })
            let frozen = (devices[owner] ?? []).filter {
                $0.final != nil && retained.contains($0.tool.rawValue + "/" + $0.day)
            }
            var uncovered = projected.expiredTools
            for row in frozen { uncovered[row.day]?.remove(row.tool) }
            for (day, tools) in uncovered where !tools.isEmpty {
                expiredCardTools[owner, default: [:]][day, default: []].formUnion(tools)
            }
            if let missing = expiredCardTools[owner] { expiredByDevice[owner] = missing.keys.sorted() }
            devices[owner] = frozen + projected.days.map { day in
                var row = day
                row.scope = "device"
                row.subject = owner
                return row
            }
        }
    }

    func rows(_ selection: UsageDeviceSelection, local: String,
              range: ClosedRange<String>? = nil, tools: [ToolType]? = nil, retainedOnly: Bool = false) throws -> [UsageSummaryDay] {
        func requireAvailable(_ days: [String], _ map: [String: Set<ToolType>]) throws {
            if !retainedOnly, Self.affected(days, by: map, tools: tools).contains(where: { range?.contains($0) ?? true }) {
                throw SyncProtocolError("usage_custom_history_expired")
            }
        }
        if !selection.usesLocalLedger, awaitingFirstProjection,
           selection == .all || unavailable {
            throw SyncProtocolError("usage_waiting_for_republication")
        }
        if unavailable && !selection.usesLocalLedger {
            throw SyncProtocolError("usage_summary_unavailable")
        }
        if !selection.usesLocalLedger, !retainedOnly, let limit = unrecoverableThrough,
           range.map({ $0.lowerBound <= limit }) ?? true {
            throw SyncProtocolError("usage_history_unrecoverable")
        }
        switch selection {
        case .all:
            guard hidden.isEmpty else { throw SyncProtocolError("usage_waiting_for_republication") }
            try requireAvailable(expired, expiredTools)
            return group
        case .local: return []
        case .devices(let ids):
            let selected = normalized(Set(ids), local: local)
            guard hidden.isDisjoint(with: selected) else { throw SyncProtocolError("usage_waiting_for_republication") }
            if selected.count > 1 {
                guard let selection = self.selection else {
                    throw SyncProtocolError("usage_custom_projection_required")
                }
                let result = try selection.projectedRows(selected)
                try requireAvailable(result.expired, result.expiredTools)
                return result.days
            }
            guard let id = selected.first else { return [] }
            if deferredCards.contains(id) { throw SyncProtocolError("usage_waiting_for_republication") }
            try requireAvailable(expiredByDevice[id] ?? [], expiredCardTools[id] ?? [:])
            return devices[id] ?? []
        }
    }

    func contribution(now: Date, calendar reader: Calendar) -> DeviceSyncCostContribution {
        let calendar = UsageAccountingDay.calendar(reader)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        func snapshots(_ days: [UsageSummaryDay]) -> [ToolType: CostSnapshot] {
            var builders: [ToolType: RemoteCostSnapshotBuilder] = [:]
            for row in days {
                guard let date = formatter.date(from: row.day) else { continue }
                var builder = builders[row.tool] ?? RemoteCostSnapshotBuilder(tool: row.tool, now: now, calendar: calendar)
                var tokens = row.tokens
                var micros = row.micros
                for model in row.models {
                    builder.add(occurredAt: date, model: model.name, tokens: Int(model.tokens),
                                costUSD: Double(model.micros) / 1_000_000, requestCount: 0, dailyOnly: true)
                    tokens -= model.tokens
                    micros -= model.micros
                }
                if tokens > 0 || micros > 0 || row.models.isEmpty {
                    builder.add(occurredAt: date, model: nil, tokens: Int(tokens), costUSD: Double(micros) / 1_000_000,
                                requestCount: 0, dailyOnly: true)
                }
                builders[row.tool] = builder
            }
            return builders.mapValues { $0.snapshot(sourceCount: 1) }
        }
        var tokens: [ToolType: [Date: Int64]] = [:]
        for day in group {
            if let date = formatter.date(from: day.day) { tokens[day.tool, default: [:]][date] = day.ledgerTokens ?? day.tokens }
        }
        var replacements: [String: Date] = [:]
        for state in states {
            for binding in state.bindings where binding.binding == "bind" {
                replacements[binding.via] = Date(timeIntervalSince1970: Double(binding.start))
            }
        }
        let blocked = Set(expiredTools.values.flatMap { $0 })
        let availableGroup = group.filter { !blocked.contains($0.tool) }
        let available = !awaitingFirstProjection && !unavailable && unrecoverableThrough == nil && (expired.isEmpty || !availableGroup.isEmpty)
        var complete: [String: [UsageSummaryDay]] = [:]
        var retainedTools: [String: [ToolType: CostSnapshot]] = [:]
        if !unavailable {
            for (id, rows) in devices {
                let missing = Set((expiredCardTools[id] ?? [:]).values.flatMap { $0 })
                let safe = rows.filter { !missing.contains($0.tool) }
                if missing.isEmpty && unrecoverableThrough == nil { complete[id] = safe }
                else if !safe.isEmpty { retainedTools[id] = snapshots(safe) }
            }
        }
        var contribution = DeviceSyncCostContribution(snapshots: complete.mapValues(snapshots), replacements: replacements,
            publishedTotal: available ? snapshots(availableGroup) : nil,
            publishedTokenDays: available ? tokens.filter { !blocked.contains($0.key) } : nil)
        if unrecoverableThrough != nil && !awaitingFirstProjection && !unavailable && hidden.isEmpty {
            contribution.recentGroup = snapshots(availableGroup)
            contribution.recentLedger = tokens.filter { !blocked.contains($0.key) }
        }
        contribution.retainedTools = retainedTools
        contribution.adopted = self
        return contribution
    }
}

private extension UsageAuthorityLocalEvidence {
    func sameContent(_ other: Self) -> Bool {
        // Deleting actual rows renews usageGeneration in the same transaction.
        usageGeneration == other.usageGeneration && legacyGeneration == other.legacyGeneration && devices == other.devices
    }
}

private extension SyncStore {
    func selectionUnchanged(_ previous: AdoptedUsage.SelectionInput, roster: SyncRoster) throws -> Bool {
        let mark = try usageSummaryReadMark(includeDevice: true)
        guard previous.mark.matchesUsageControls(mark) else { return false }
        let evidence = try usageAuthorityLocalEvidence(roster: roster, mark: mark)
        return previous.local.sameContent(evidence)
    }
}

extension DeviceSyncEngine {
    func stillAuthorizes(_ view: AdoptedUsage, preferences: DeviceSyncPreferences,
                         currentInput: AdoptedUsage.SelectionInput? = nil, currentDigest: String? = nil) async throws -> Bool {
        guard readsSharedUsage, let current = context, let roster = current.pin?.latest,
              !isDisabled(), !usageAuthorityReadsPaused, current.pin?.forked == false,
              view.excludedCostDevices == preferences.excludedCostDevices,
              (view.selection?.excludingEarly ?? []) == preferences.excludedLegacyDevices else { return false }
        let proof = view.selection.map {
            AdoptedUsage.ReadAuthority(mark: $0.mark, devices: $0.local.devices, closed: $0.input.closedGrants)
        } ?? view.publishedAuthority
        guard let proof else { return false }
        let safe = try await store.withUsageEvidence { locked in
            let mark = try locked.usageSummaryReadMark(includeDevice: true)
            guard let accepted = try locked.acceptedUsageSummary(workspace: current.workspace),
                  accepted.manifest.digest == (currentDigest ?? view.digest) else { return false }
            let evidence = try locked.usageAuthorityLocalEvidence(roster: roster, mark: mark)
            let live = try AdoptedUsage.ReadAuthority(mark: mark, devices: evidence.devices,
                closed: locked.closedUsageGrants(workspace: current.workspace))
            if let prior = view.selection {
                // A refreshed descriptor has already classified the latest
                // heads. The legacy index generation advances even for a
                // numeric-only change on a full Mac.
                let checked = currentInput ?? prior
                guard checked.sameReplayAuthority(as: prior), checked.mark.matchesUsageAuthority(live.mark),
                      checked.local.legacyGeneration == evidence.legacyGeneration,
                      checked.mark.usageStates == mark.usageStates,
                      checked.mark.pendingUsageOwners == mark.pendingUsageOwners else { return false }
                if accepted.manifest.digest != view.digest {
                    // The old descriptor, not the new manifest, owns the numbers.
                    return view.localProjection && prior.claim == accepted.manifest.claim &&
                        prior.publisher == accepted.owner && proof.devices == live.devices && proof.closed == live.closed
                }
            }
            return proof == live
        }
        return safe && readsSharedUsage && context?.pin?.latest?.hash == roster.hash &&
            context?.device == current.device && view.selection?.cache.retired != true
    }

    func readAdoptedUsage(_ read: SyncUsageSummary.ReadResult?, now: Date, preferences: DeviceSyncPreferences,
                          reusing priorView: AdoptedUsage? = nil, replay: UsageFallbackReplay? = nil,
                          onReplay: @escaping @MainActor @Sendable () -> Void = {}, demand: Bool = true, force: Bool = false,
                          computing: @escaping @MainActor @Sendable (Bool) -> Void = { _ in },
                          invalidate: @Sendable () async throws -> Void = {}) async throws -> AdoptedUsage? {
        guard readsSharedUsage, let workspace = context?.workspace else { return nil }
        let localProjection = replay != nil
        let previous = priorView?.localProjection == localProjection ? priorView : nil
        let cached = try await store.acceptedUsageSummary(workspace: workspace)
        guard read?.accepted?.manifest.digest == cached?.manifest.digest || read == nil else {
            throw UsageAuthoritySnapshotError.changing
        }
        guard let accepted = read?.accepted ?? cached else {
            if try await store.usageAdoptionRecoveryRequired(workspace: workspace, result: nil) {
                return AdoptedUsage(digest: "", days: [], states: [], status: .recoveryRequired)
            }
            return nil
        }
        let loss = accepted.manifest.payload["unrecoverable_through"]?.text
        if read?.status == .recoveryRequired {
            return AdoptedUsage(digest: accepted.manifest.digest, days: [], states: [], status: .recoveryRequired, unrecoverableThrough: loss)
        }
        let states = try accepted.states.map(SyncUsageSummary.state)
        let closed = try await store.closedUsageGrants(workspace: workspace)
        let days = try accepted.days.map(SyncUsageSummary.day)
        var hidden = Set<String>()
        for state in states where state.subject.hasPrefix("s-") {
            let grant = read?.subjects?.grants[state.subject]
            let withdrawn = state.history == "withdrawn"
            let importer = read?.subjects?.selected[state.subject]?.importer
            let removed = importer.flatMap { context?.pin?.latest?.devices[$0]?.active } == false
            if removed && withdrawn { continue }
            let blocked = removed || state.grant.map(closed.contains) == true ||
                read?.subjects?.paused.contains(state.subject) == true ||
                read?.subjects?.selected[state.subject]?.sharing == false ||
                grant.map { $0.status != .open || $0.generation != state.grant } == true
            // A closed grant is expected after withdrawal has been published.
            // While offline, wait for a verified view of the grant.
            if withdrawn ? (grant == nil || grant?.status == .open) : (blocked || (state.grant != nil && grant == nil)) {
                hidden.insert(state.subject)
            }
        }
        let authorizationHidden = hidden
        let selection: AdoptedUsage.SelectionInput?
        do {
            let prior = previous.flatMap { old in
                old.authorizationHidden == hidden && old.unrecoverableThrough == loss && old.excludedCostDevices == preferences.excludedCostDevices && old.selection?.cache.retired == false
                    ? old.selection : nil
            }
            selection = try await selectionInput(excludingEarly: preferences.excludedLegacyDevices,
                now: now, manifest: accepted.manifest.digest, acceptedDays: days, closed: closed,
                previous: prior, sameManifest: previous?.digest == accepted.manifest.digest)
        } catch {
            try Task.checkCancellation()
            if localProjection { throw error }
            // The published group needs no projection descriptor. A peer
            // may have advanced its head before the local index catches up.
            if preferences.excludedCostDevices.isEmpty, preferences.excludedLegacyDevices.isEmpty,
               (error as? UsageAuthoritySnapshotError)?.allowsPublishedFallback != false,
               readsSharedUsage, context?.workspace == workspace,
               let current = context, current.configuration.phase == .member,
               let pin = current.pin, !pin.forked, pin.latest?.devices[current.device]?.active == true,
               try await store.acceptedUsageSummary(workspace: workspace)?.manifest.digest == accepted.manifest.digest,
               try await store.closedUsageGrants(workspace: workspace) == closed {
                guard let roster = pin.latest else { throw UsageAuthoritySnapshotError.changing }
                let proof = try await store.withUsageEvidence { locked -> AdoptedUsage.ReadAuthority? in
                    let mark = try locked.usageSummaryReadMark(includeDevice: true)
                    let currentGrants = try locked.closedUsageGrants(workspace: workspace)
                    guard let scan = read?.authorization, scan.matches(mark, grants: currentGrants),
                          closed == currentGrants,
                          try locked.acceptedUsageSummary(workspace: workspace)?.manifest.digest == accepted.manifest.digest
                    else { return nil }
                    let evidence = try locked.usageAuthorityLocalEvidence(roster: roster, mark: mark)
                    return AdoptedUsage.ReadAuthority(mark: scan.mark, devices: evidence.devices, closed: scan.closed)
                }
                if proof == nil && states.contains(where: { $0.subject.hasPrefix("s-") }) {
                    // An unstable scan cannot mint a new proof. Reuse the
                    // existing one only after checking its live authority.
                    if let priorView, priorView.digest == accepted.manifest.digest,
                       DeviceSyncUsageService.canKeepAfterRace(priorView),
                       (try? await stillAuthorizes(priorView, preferences: preferences)) == true {
                        return priorView
                    }
                    priorView?.selection?.cache.cancel()
                    try await invalidate()
                    throw UsageAuthoritySnapshotError.changing
                }
                var fallback = AdoptedUsage(digest: accepted.manifest.digest, days: days, states: states,
                    hidden: hidden, status: read?.status ?? .updating, unrecoverableThrough: loss)
                fallback.publishedAuthority = proof
                return fallback
            }
            // Numeric reuse is mode-specific. Authorization invalidation
            // must reach the attached view even across a mode change.
            if let priorView {
                let authorized = priorView.localProjection && priorView.authorizationHidden == authorizationHidden &&
                    DeviceSyncUsageService.canKeepAfterRace(priorView)
                let keep = authorized ? (try? await stillAuthorizes(priorView, preferences: preferences)) == true : false
                if !keep {
                    priorView.selection?.cache.cancel()
                    try await invalidate()
                }
            }
            throw error
        }
        try Task.checkCancellation()
        let status = read?.status ?? .updating
        if let previous, !previous.refreshing, let selection, previous.selection?.cache === selection.cache,
           previous.authorizationHidden == hidden, !previous.unavailable,
           previous.excludedCostDevices == preferences.excludedCostDevices {
            guard readsSharedUsage, context?.workspace == workspace,
                  try await store.acceptedUsageSummary(workspace: workspace)?.manifest.digest == accepted.manifest.digest,
                  try await store.closedUsageGrants(workspace: workspace) == closed else {
                throw UsageAuthoritySnapshotError.changing
            }
            if force { selection.cache.force() }
            var reused = previous
            reused.status = status
            return reused
        }
        var retained = priorView
        if let priorView, localProjection || priorView.localProjection {
            let valid: Bool
            if let old = priorView.selection {
                valid = priorView.authorizationHidden == authorizationHidden && priorView.excludedCostDevices == preferences.excludedCostDevices &&
                    selection?.sameReplayAuthority(as: old) == true && priorView.unrecoverableThrough == loss
            } else {
                valid = (try? await stillAuthorizes(priorView, preferences: preferences)) == true
            }
            if !valid {
                retained = nil
                priorView.selection?.cache.cancel()
                try await invalidate()
            }
        }
        if let replay {
            guard let selection, let roster = context?.pin?.latest else { throw UsageAuthoritySnapshotError.changing }
            let digest = accepted.manifest.digest
            let members = Set(states.map(\.subject)).union(roster.devices.keys)
            // A stale publisher may resume an old plan before catching up.
            // Keep a verified local view until the follower actually recovers.
            if retained?.digest != digest && retained?.localProjection != true { retained = nil }
            if retained == nil, preferences.excludedCostDevices.isEmpty, preferences.excludedLegacyDevices.isEmpty,
               hidden.isEmpty {
                var published = AdoptedUsage(digest: digest, days: days, states: states, status: status, unrecoverableThrough: loss)
                published.selection = selection
                retained = published
            }
            if retained == nil {
                // There is no authorized aggregate for this scope yet.
                // Keep independent cards, never substitute unfiltered totals.
                var deferred = AdoptedUsage.deferred(digest: digest, days: days, states: states, hidden: hidden,
                    loss: loss, preferences: preferences, selection: selection)
                deferred.localProjection = true
                deferred.pendingFallbackGroup = true
                retained = deferred
            }
            let view = await replay.request(source: selection, digest: digest, hidden: authorizationHidden,
                excluded: preferences.excludedCostDevices, previous: retained, demand: demand, force: force,
                notify: onReplay) {
                    try await UsageSelectionWorker.shared.adopt(selection, members: members, digest: digest,
                        states: states, days: days, hidden: authorizationHidden, status: status, loss: loss,
                        preferences: preferences, replay: true, computing: computing)
                }
            try Task.checkCancellation()
            // A newer numeric head is fine. Authorization, attribution and
            // device exclusions must still match the snapshot being served.
            if let view {
                guard try await stillAuthorizes(view, preferences: preferences, currentInput: selection, currentDigest: digest) else {
                    try await invalidate()
                    throw UsageAuthoritySnapshotError.changing
                }
            }
            return view
        }
        let custom = !preferences.excludedCostDevices.isEmpty || !preferences.excludedLegacyDevices.isEmpty
        let compatible = previous.flatMap { old in
            old.selection.map { prior in
                hidden.isEmpty && old.hidden.isEmpty && !old.unavailable && !old.awaitingFirstProjection && UsageRefreshPolicy.sameAuthority(old.states, states) &&
                old.unrecoverableThrough == loss && old.excludedCostDevices == preferences.excludedCostDevices &&
                selection?.canCarry(prior) == true
            }
        } ?? false
        if !localProjection, let previous, !previous.unavailable, !compatible,
           hidden != previous.hidden || !UsageRefreshPolicy.sameAuthority(previous.states, states) || previous.unrecoverableThrough != loss ||
           previous.selection.map({ selection?.sameAuthority(as: $0) == true }) != true {
            previous.selection?.cache.cancel()
            try await invalidate()
        }
        if !localProjection, compatible, let previous, let source = selection, let old = previous.selection {
            if source.cache !== old.cache { source.cache.inherit(old.cache) }
            if custom && !force && (!previous.refreshing || !demand || (previous.refreshAt ?? .now) > .now) {
                guard readsSharedUsage, context?.workspace == workspace,
                      try await store.acceptedUsageSummary(workspace: workspace)?.manifest.digest == accepted.manifest.digest,
                      try await store.closedUsageGrants(workspace: workspace) == closed else {
                    try await invalidate()
                    throw UsageAuthoritySnapshotError.changing
                }
                var waiting = previous
                waiting.selection = source
                waiting.status = status
                waiting.refreshing = true
                return waiting
            }
        } else if !localProjection && custom && !demand && !force {
            return AdoptedUsage.deferred(digest: accepted.manifest.digest, days: days, states: states,
                hidden: hidden, loss: loss, preferences: preferences, selection: selection)
        }
        let start = ContinuousClock.now
        let members = Set(states.map(\.subject)).union(context?.pin?.latest?.devices.keys.map { $0 } ?? [])
        let digest = accepted.manifest.digest
        var adopted = try await UsageSelectionWorker.shared.adopt(selection, members: members, digest: digest,
            states: states, days: days, hidden: hidden, status: status, loss: loss, preferences: preferences, computing: computing)
        try Task.checkCancellation()
        guard readsSharedUsage, context?.workspace == workspace,
              try await store.acceptedUsageSummary(workspace: workspace)?.manifest.digest == accepted.manifest.digest,
              try await store.closedUsageGrants(workspace: workspace) == closed else {
            throw UsageAuthoritySnapshotError.changing
        }
        // The Workbench may have signalled the old cache before
        // numeric adoption inherited its rows.
        if force { adopted.selection?.cache.force() }
        if custom { adopted.refreshAt = .now + UsageRefreshPolicy.rest(after: start.duration(to: .now)) }
        return adopted
    }

    private func selectionInput(excludingEarly: Set<String>, now: Date,
                                manifest: String, acceptedDays: [UsageSummaryDay], closed: Set<String>,
                                previous: AdoptedUsage.SelectionInput?, sameManifest: Bool) async throws -> AdoptedUsage.SelectionInput {
        guard readsSharedUsage else { throw UsageAuthoritySnapshotError.notMember }
        let timestamp = Int64(now.timeIntervalSince1970)
        if sameManifest, let previous, previous.excludingEarly == excludingEarly,
           previous.input.closedGrants == closed, previous.input.pricing.revision == PricingResolver.activeRevision,
           let current = context, let pin = current.pin, !pin.forked, let roster = pin.latest,
           !isDisabled(), !usageAuthorityReadsPaused, current.configuration.phase == .member,
           roster.devices[current.device]?.active == true, roster.devices[current.device]?.kind == .full {
            if try await store.selectionUnchanged(previous, roster: roster),
               previous.advance(to: timestamp) { return previous }
        }
        let snapshot = try await usageAuthoritySnapshot(now: timestamp,
            pricing: .init(revision: PricingResolver.activeRevision, digest: ""), scope: .custom([]))
        var input = snapshot.metadata.input(controls: snapshot.controls)
        await snapshot.close()
        guard snapshot.lastAccepted?.manifest.digest == manifest else { throw UsageAuthoritySnapshotError.changing }
        input.reference.days = acceptedDays
        for owner in excludingEarly {
            input.full[owner]?.costDays.removeAll { $0.early }
            input.full[owner]?.tokenDays.removeAll { $0.early }
        }
        let mark = snapshot.mark
        let local = snapshot.localEvidence
        var value = AdoptedUsage.SelectionInput(input: input, mark: mark, local: local, excludingEarly: excludingEarly)
        value.publisher = snapshot.controls.authority.current?.publisher
        value.claim = snapshot.controls.authority.current?.digest
        if sameManifest, let previous {
            value.timeKey = previous.timeKey
            if previous == value {
                if previous.advance(to: timestamp) { return previous }
                value.timeKey &+= 1
            }
        }
        if let prior = previous?.cache.prefix.withLock({ $0 }), snapshot.delta?["from"]?.text == prior.generation,
           snapshot.delta?["to"]?.text == local.usageGeneration, let first = snapshot.delta?["first"]?.number,
           first >= timestamp - 7 * 86400 {
            value.cache.prefix.withLock { $0 = prior }
            value.cut = UsageProjectionContext.utcLabel(first)
        }
        let pricing = input.pricing
        value.reopen = { [weak self] in
            guard let self else { throw UsageAuthoritySnapshotError.closed }
            let fresh = try await self.usageAuthoritySnapshot(now: timestamp, pricing: pricing, scope: .custom([]))
            guard mark.matchesUsageControls(fresh.mark), local.sameContent(fresh.localEvidence),
                  fresh.lastAccepted?.manifest.digest == manifest else {
                await fresh.close()
                throw UsageAuthoritySnapshotError.changing
            }
            return fresh
        }
        return value
    }
}

/// A full Mac publishes a civil date, and a writer uses its subject's
/// fixed zone. Match these labels against the reader's Gregorian dates.
/// No instant or sub-day distribution can be recovered from a daily row.
enum UsageAccountingDay {
    static func calendar(_ reader: Calendar) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = reader.timeZone
        return calendar
    }
}

extension UsageAuthoritySnapshotError {
    var allowsPublishedFallback: Bool {
        switch self {
        case .notMember: false
        default: true
        }
    }
}

import Foundation
import Synchronization

/// One immutable adoption shared by the cost service and ledger. Never
/// synthesize a group by summing device views (different winner sets).
struct AdoptedUsage: Equatable, Sendable {
    // Custom queries need raw contenders to elect winners again. Retain
    // only the in-memory snapshot belonging to this attachment generation.
    final class ProjectionCache: Sendable {
        struct Rows: Sendable {
            let subjects: Set<String>
            let days: [UsageSummaryDay]
            let expired: [String]
            let expiredTools: [String: Set<ToolType>]
        }
        let value = Mutex<Rows?>(nil)
        #if DEBUG
        let calculations = Mutex(0)
        let runs = Mutex(0)
        #endif
    }

    struct SelectionInput: Equatable, Sendable {
        let cache = ProjectionCache()
        let input: UsageSummaryInput
        let mark: SyncStore.UsageSummaryReadMark
        let local: UsageAuthorityLocalEvidence
        var excludingEarly: Set<String> = []
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.mark == rhs.mark && lhs.local == rhs.local && lhs.input.pricing == rhs.input.pricing
                && lhs.excludingEarly == rhs.excludingEarly && lhs.input.closedGrants == rhs.input.closedGrants
                && lhs.input.now / 3600 == rhs.input.now / 3600
        }

        // The ledger requests several date ranges from one immutable
        // generation. Cache only a single successful scope, never failures.
        func projectedRows(_ subjects: Set<String>) throws -> ProjectionCache.Rows {
            try cache.value.withLock { entry in
                if let entry, entry.subjects == subjects { return entry }
                #if DEBUG
                cache.calculations.withLock { $0 += 1 }
                #endif
                let projection = try project(subjects)
                let rows = ProjectionCache.Rows(subjects: subjects, days: projection.days, expired: projection.expiredDays, expiredTools: projection.expiredTools)
                entry = rows
                return rows
            }
        }

        func project(_ subjects: Set<String>) throws -> UsageProjectionResult {
            dispatchPrecondition(condition: .notOnQueue(.main))
            #if DEBUG
            cache.runs.withLock { $0 += 1 }
            #endif
            var copy = input
            copy.scope = .custom(subjects)
            var result = try UsageProjection.run(copy).get()
            // A writer's last hourly contender can age out entirely. The
            // accepted device day proves coverage, but its aggregate cannot
            // be deduplicated against an arbitrary subset of other writers.
            let aliases = AdoptedUsage.writerAliases(input.reference.states)
            // Match finalise() on the reader. A publisher with a later
            // clock may already have frozen a day we can still recompute.
            let retention = UsageProjection.retention(input.now)
            for row in input.reference.days {
                guard let owner = row.subject, subjects.contains(aliases[owner] ?? owner),
                      row.sources.contains("writer_hour") || row.sources.contains("legacy_hour"),
                      UsageProjection.isFinal(row.day, retention: retention) else { continue }
                result.expiredTools[row.day, default: []].insert(row.tool)
            }
            result.expiredDays = Set(result.expiredDays).union(result.expiredTools.keys).sorted()
            return result
        }
    }
    var selection: SelectionInput?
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

    let status: SyncUsageSummary.ReadResult.Status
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
    mutating func attachSelection(_ input: SelectionInput?, excludingEarly: Set<String>) throws {
        selection = input
        for owner in normalized(excludingEarly, local: UsageDeviceSelection.localIdentifier) where !hidden.contains(owner) {
            // Only full Mac cost/token snapshots carry the early bit. A
            // bound writer supplies hourly facts, never early daily rows.
            guard !owner.hasPrefix("s-") else { continue }
            guard let input else { devices[owner] = nil; continue }
            let projected = try input.project([owner])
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
        let available = !unavailable && unrecoverableThrough == nil && (expired.isEmpty || !availableGroup.isEmpty)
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
        if unrecoverableThrough != nil && !unavailable && hidden.isEmpty {
            contribution.recentGroup = snapshots(availableGroup)
            contribution.recentLedger = tokens.filter { !blocked.contains($0.key) }
        }
        contribution.retainedTools = retainedTools
        contribution.adopted = self
        return contribution
    }
}

extension DeviceSyncEngine {
    func readAdoptedUsage(_ read: SyncUsageSummary.ReadResult?, now: Date, preferences: DeviceSyncPreferences,
                          reusing previous: AdoptedUsage? = nil) async throws -> AdoptedUsage? {
        guard legacyUsageEnabled, let workspace = context?.workspace else { return nil }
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
            let blocked = state.grant.map(closed.contains) == true ||
                read?.subjects?.paused.contains(state.subject) == true ||
                read?.subjects?.selected[state.subject]?.sharing == false ||
                grant.map { $0.status != .open || $0.generation != state.grant } == true
            // A closed grant is expected after withdrawal has been published.
            // While offline, wait for a verified view of the grant.
            if withdrawn ? (grant == nil || grant?.status == .open) : (blocked || (state.grant != nil && grant == nil)) {
                hidden.insert(state.subject)
            }
        }
        var custom: UsageProjectionResult?
        let selection = try? await selectionInput(excludingEarly: preferences.excludedLegacyDevices,
            now: now, manifest: accepted.manifest.digest, acceptedDays: days, closed: closed,
            previous: previous?.digest == accepted.manifest.digest ? previous?.selection : nil)
        let status = read?.status ?? .updating
        if let previous, let selection, previous.selection?.cache === selection.cache,
           previous.hidden == hidden, previous.status == status,
           previous.excludedCostDevices == preferences.excludedCostDevices {
            guard legacyUsageEnabled, context?.workspace == workspace,
                  try await store.acceptedUsageSummary(workspace: workspace)?.manifest.digest == accepted.manifest.digest,
                  try await store.closedUsageGrants(workspace: workspace) == closed else {
                throw UsageAuthoritySnapshotError.changing
            }
            return previous
        }
        if hidden.isEmpty && (!preferences.excludedCostDevices.isEmpty || !preferences.excludedLegacyDevices.isEmpty) {
            let members = Set(states.map(\.subject)).union(context?.pin?.latest?.devices.keys.map { $0 } ?? [])
            if let selection {
                let aliases = AdoptedUsage.writerAliases(states)
                let included = Set(members.map { aliases[$0] ?? $0 })
                let excluded = Set(preferences.excludedCostDevices.map { aliases[$0] ?? $0 })
                custom = try selection.project(included.subtracting(excluded))
            } else {
                // Never substitute an unfiltered group for a custom scope.
                return AdoptedUsage(digest: accepted.manifest.digest, days: [], states: states, status: .waitingForEvidence, unrecoverableThrough: loss)
            }
        }
        guard legacyUsageEnabled, context?.workspace == workspace,
              try await store.acceptedUsageSummary(workspace: workspace)?.manifest.digest == accepted.manifest.digest,
              try await store.closedUsageGrants(workspace: workspace) == closed else {
            throw UsageAuthoritySnapshotError.changing
        }
        var adopted = AdoptedUsage(digest: accepted.manifest.digest, days: days,
                                states: states, hidden: hidden, custom: custom, status: read?.status ?? .updating, unrecoverableThrough: loss)
        adopted.excludedCostDevices = preferences.excludedCostDevices
        try adopted.attachSelection(selection, excludingEarly: preferences.excludedLegacyDevices)
        return adopted
    }

    private func selectionInput(excludingEarly: Set<String>, now: Date,
                                manifest: String, acceptedDays: [UsageSummaryDay], closed: Set<String>,
                                previous: AdoptedUsage.SelectionInput?) async throws -> AdoptedUsage.SelectionInput {
        guard legacyUsageEnabled else { throw UsageAuthoritySnapshotError.notMember }
        let timestamp = Int64(now.timeIntervalSince1970)
        let snapshot = try await usageAuthoritySnapshot(now: timestamp,
            pricing: .init(revision: PricingResolver.activeRevision, digest: ""), scope: .custom([]))
        // Validate the new pinned snapshot before reusing any materialized
        // events. Local retention and grant changes can occur at equal heads.
        if let previous, snapshot.lastAccepted?.manifest.digest == manifest,
           previous.mark == snapshot.mark, previous.local == snapshot.localEvidence,
           previous.excludingEarly == excludingEarly, previous.input.closedGrants == closed,
           previous.input.pricing.revision == PricingResolver.activeRevision,
           previous.input.now / 3600 == timestamp / 3600 {
            await snapshot.close()
            return previous
        }
        var input: UsageSummaryInput
        do { input = try await snapshot.materialize() }
        catch { await snapshot.close(); throw error }
        await snapshot.close()
        guard snapshot.lastAccepted?.manifest.digest == manifest else { throw UsageAuthoritySnapshotError.changing }
        input.reference.days = acceptedDays
        for owner in excludingEarly {
            input.full[owner]?.costDays.removeAll { $0.early }
            input.full[owner]?.tokenDays.removeAll { $0.early }
        }
        return .init(input: input, mark: snapshot.mark, local: snapshot.localEvidence, excludingEarly: excludingEarly)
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

import Foundation

/// One immutable adoption shared by the cost service and ledger. Never
/// synthesize a group by summing device views (different winner sets).
struct AdoptedUsage: Equatable, Sendable {
    // Custom queries need raw contenders to elect winners again. Retain
    // only the in-memory snapshot belonging to this attachment generation.
    struct SelectionInput: Equatable, Sendable {
        let input: UsageSummaryInput
        let mark: SyncStore.UsageSummaryReadMark
        let local: UsageAuthorityLocalEvidence
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.mark == rhs.mark && lhs.local == rhs.local && lhs.input.pricing == rhs.input.pricing
                && lhs.input.now / 3600 == rhs.input.now / 3600
        }

        func project(_ subjects: Set<String>) throws -> UsageProjectionResult {
            var copy = input
            copy.scope = .custom(subjects)
            return try UsageProjection.run(copy).get()
        }
    }
    var selection: SelectionInput?
    let digest: String
    let group: [UsageSummaryDay]
    let devices: [String: [UsageSummaryDay]]
    let states: [UsageSummaryState]
    let hidden: Set<String>
    let expired: [String]
    let status: SyncUsageSummary.ReadResult.Status

    init(digest: String, days: [UsageSummaryDay], states: [UsageSummaryState],
         hidden: Set<String> = [], custom: UsageProjectionResult? = nil,
         status: SyncUsageSummary.ReadResult.Status = .current) {
        self.digest = digest
        self.states = states
        self.status = status
        self.hidden = hidden
        expired = custom?.expiredDays ?? []
        group = hidden.isEmpty ? (custom?.days ?? days.filter { $0.subject == nil }) : []
        var cards: [String: [UsageSummaryDay]] = [:]
        for day in days {
            if let subject = day.subject { cards[subject, default: []].append(day) }
        }
        for state in states where state.link == "bound" && state.subject.hasPrefix("s-") {
            for writer in state.writers {
                if let earlier = cards.removeValue(forKey: writer) { cards[state.subject, default: []] += earlier }
            }
        }
        for subject in hidden { cards[subject] = nil }
        devices = cards
    }

    func rows(_ selection: UsageDeviceSelection, local: String) throws -> [UsageSummaryDay] {
        switch selection {
        case .all: return group
        case .local: return []
        case .devices(let ids):
            let selected = Set(ids.map { $0 == UsageDeviceSelection.localIdentifier ? local : $0 })
            if selected.count > 1 {
                guard hidden.isDisjoint(with: selected), let selection = self.selection else {
                    throw SyncProtocolError("usage_custom_projection_required")
                }
                return try selection.project(selected).days
            }
            return selected.first.flatMap { devices[$0] } ?? []
        }
    }

    func contribution(now: Date, calendar: Calendar) -> DeviceSyncCostContribution {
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
        var contribution = DeviceSyncCostContribution(snapshots: devices.mapValues(snapshots), replacements: replacements,
            publishedTotal: snapshots(group), publishedTokenDays: tokens)
        contribution.adopted = self
        return contribution
    }
}

extension DeviceSyncEngine {
    func readAdoptedUsage(_ read: SyncUsageSummary.ReadResult?, now: Date, preferences: DeviceSyncPreferences) async throws -> AdoptedUsage? {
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
        let states = try accepted.states.map(SyncUsageSummary.state)
        let closed = try await store.closedUsageGrants(workspace: workspace)
        var hidden = Set<String>()
        for state in states where state.subject.hasPrefix("s-") {
            let grant = read?.subjects?.grants[state.subject]
            let withdrawn = state.history == "withdrawn"
            let blocked = state.grant.map(closed.contains) == true ||
                read?.subjects?.paused.contains(state.subject) == true ||
                read?.subjects?.selected[state.subject]?.sharing == false ||
                grant.map { $0.status != .open || $0.generation != state.grant } == true
            if (!withdrawn && blocked) || (withdrawn && grant?.status == .open) { hidden.insert(state.subject) }
        }
        var custom: UsageProjectionResult?
        let selection = hidden.isEmpty ? (try? await selectionInput(excludingEarly: preferences.excludedLegacyDevices,
            now: now, manifest: accepted.manifest.digest)) : nil
        if hidden.isEmpty && (!preferences.excludedCostDevices.isEmpty || !preferences.excludedLegacyDevices.isEmpty) {
            let members = Set(states.map(\.subject)).union(context?.pin?.latest?.devices.keys.map { $0 } ?? [])
            if let selection {
                custom = try selection.project(members.subtracting(preferences.excludedCostDevices))
            } else {
                // Never substitute an unfiltered group for a custom scope.
                return AdoptedUsage(digest: accepted.manifest.digest, days: [], states: states, status: .waitingForEvidence)
            }
        }
        guard legacyUsageEnabled, context?.workspace == workspace,
              try await store.acceptedUsageSummary(workspace: workspace)?.manifest.digest == accepted.manifest.digest,
              try await store.closedUsageGrants(workspace: workspace) == closed else {
            throw UsageAuthoritySnapshotError.changing
        }
        var adopted = try AdoptedUsage(digest: accepted.manifest.digest, days: accepted.days.map(SyncUsageSummary.day),
                                states: states, hidden: hidden, custom: custom, status: read?.status ?? .updating)
        adopted.selection = selection
        return adopted
    }

    private func selectionInput(excludingEarly: Set<String>, now: Date,
                                manifest: String) async throws -> AdoptedUsage.SelectionInput {
        guard legacyUsageEnabled else { throw UsageAuthoritySnapshotError.notMember }
        let timestamp = Int64(now.timeIntervalSince1970)
        let snapshot = try await usageAuthoritySnapshot(now: timestamp,
            pricing: .init(revision: PricingResolver.activeRevision, digest: ""), scope: .custom([]))
        var input: UsageSummaryInput
        do { input = try await snapshot.materialize() }
        catch { await snapshot.close(); throw error }
        await snapshot.close()
        guard snapshot.lastAccepted?.manifest.digest == manifest else { throw UsageAuthoritySnapshotError.changing }
        for owner in excludingEarly {
            input.full[owner]?.costDays.removeAll { $0.early }
            input.full[owner]?.tokenDays.removeAll { $0.early }
        }
        return .init(input: input, mark: snapshot.mark, local: snapshot.localEvidence)
    }
}

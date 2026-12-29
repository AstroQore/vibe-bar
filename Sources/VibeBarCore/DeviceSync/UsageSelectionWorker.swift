import Foundation

/// One lane across engine, ledger and cost readers. Keep the permit
/// through suspension while opening a verified SQLite generation.
actor UsageSelectionWorker {
    static let shared = UsageSelectionWorker()
    #if DEBUG
    @TaskLocal static var afterPin: (@Sendable () async throws -> Void)?
    #endif
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    private func acquire() async {
        if busy { await withCheckedContinuation { waiting.append($0) } }
        else { busy = true }
    }

    private func release() {
        if waiting.isEmpty { busy = false }
        else { waiting.removeFirst().resume() }
    }

    private func withInput<T: Sendable>(_ source: AdoptedUsage.SelectionInput,
        computing: (@MainActor @Sendable (Bool) -> Void)? = nil,
        _ work: (AdoptedUsage.SelectionInput) throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        await computing?(true)
        do {
            let result = try await runInput(source, work)
            await computing?(false)
            return result
        } catch {
            await computing?(false)
            throw error
        }
    }

    private func runInput<T: Sendable>(_ source: AdoptedUsage.SelectionInput,
        _ work: (AdoptedUsage.SelectionInput) throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard let reopen = source.reopen else { return try work(source) }
        let snapshot = try await reopen()
        do {
            #if DEBUG
            try await Self.afterPin?()
            #endif
            var loaded = source
            loaded.input = try await snapshot.facts.materialize(source.input, heads: snapshot.inputs, streaming: true)
            loaded.stream = snapshot.facts.selectionStream()
            if let day = source.cut, let cut = UsageSummaryInput.dayValue(day),
               try await snapshot.facts.independentSuffix(cut) {
                loaded.suffix = snapshot.facts.selectionStream(from: cut)
            }
            try Task.checkCancellation()
            let result = try work(loaded)
            await snapshot.close()
            return result
        } catch {
            await snapshot.close()
            throw error
        }
    }

    nonisolated func rows(_ source: AdoptedUsage.SelectionInput, subjects: Set<String>) async throws -> AdoptedUsage.ProjectionCache.Rows {
        try Task.checkCancellation()
        if let hit = source.cache.lookup(subjects) {
            if hit.stale && hit.refreshAt <= .now {
                source.cache.launch(subjects) { [self] in
                    _ = try? await withInput(source) { try $0.projectedRows(subjects) }
                }
            }
            return hit
        }
        return try await withInput(source) { try $0.projectedRows(subjects) }
    }

    /// Re-elect from verified records instead of adding positive device deltas.
    /// This shares the normal bounded SQLite lane with custom selections.
    func localGroup(_ source: AdoptedUsage.SelectionInput) async throws -> UsageProjectionResult {
        try await withInput(source) { try Self.localGroupLoaded($0) }
    }

    private static func localGroupLoaded(_ loaded: AdoptedUsage.SelectionInput) throws -> UsageProjectionResult {
        var input = loaded.input
        input.now = loaded.cache.clock.withLock { $0.asOf } ?? input.now
        input.scope = .group
        // Group finalise carries accepted frozen records. Only a
        // custom subset lacks proof after its hourly inputs expire.
        let result = try UsageProjection.calculate(input, stream: loaded.stream ?? .arrays(input))
        loaded.cache.clock.withLock {
            $0.nextChange = min($0.nextChange, result.nextPartialChange, input.now - input.now % 3600 + 3600)
        }
        return result
    }

    func adopt(_ selection: AdoptedUsage.SelectionInput?, members: Set<String>, digest: String,
               states publishedStates: [UsageSummaryState], days publishedDays: [UsageSummaryDay], hidden publishedHidden: Set<String>,
               status: SyncUsageSummary.ReadResult.Status, loss: String?,
               preferences: DeviceSyncPreferences, replay: Bool = false, computing: (@MainActor @Sendable (Bool) -> Void)? = nil) async throws -> AdoptedUsage {
        let filtered = !preferences.excludedCostDevices.isEmpty || !preferences.excludedLegacyDevices.isEmpty
        func build(_ loaded: AdoptedUsage.SelectionInput?) throws -> AdoptedUsage {
            // Replay and any filtered subsets use the same pinned connection.
            var states = publishedStates, days = publishedDays, hidden = publishedHidden
            if replay {
                guard let loaded else { throw UsageAuthoritySnapshotError.changing }
                let full = try Self.localGroupLoaded(loaded)
                days = full.days
                states = full.states
                hidden.formIntersection(Set(days.filter { $0.final != "unavailable" }.compactMap(\.subject)))
            }
            let custom = hidden.isEmpty && filtered
            var projection: UsageProjectionResult?
            var results: [Set<String>: UsageProjectionResult] = [:]
            if custom {
                guard let loaded else {
                    return AdoptedUsage(digest: digest, days: [], states: states, status: .waitingForEvidence, unrecoverableThrough: loss)
                }
                let aliases = AdoptedUsage.writerAliases(states)
                let subjects = replay ? members.union(states.map(\.subject)) : members
                let included = Set(subjects.map { aliases[$0] ?? $0 })
                let excluded = Set(preferences.excludedCostDevices.map { aliases[$0] ?? $0 })
                let scope = included.subtracting(excluded)
                let cards = Set(preferences.excludedLegacyDevices.map { aliases[$0] ?? $0 }.filter { !$0.hasPrefix("s-") })
                results = try loaded.projections(group: scope, cards: cards)
                projection = results[scope]
            }
            if !custom, let loaded, !preferences.excludedLegacyDevices.isEmpty {
                let aliases = AdoptedUsage.writerAliases(states)
                let cards = Set(preferences.excludedLegacyDevices.map { aliases[$0] ?? $0 }
                    .filter { !$0.hasPrefix("s-") && !hidden.contains($0) })
                if let first = cards.first {
                    results = try loaded.projections(group: [first], cards: cards)
                }
            }
            var adopted = AdoptedUsage(digest: digest, days: days, states: states, hidden: hidden,
                custom: projection, status: status, unrecoverableThrough: loss)
            adopted.excludedCostDevices = preferences.excludedCostDevices
            try adopted.attachSelection(loaded, excludingEarly: preferences.excludedLegacyDevices, projections: results)
            adopted.selection = selection
            if replay {
                adopted.localProjection = true
                adopted.projectedAt = loaded.map { Date(timeIntervalSince1970: Double($0.input.now)) }
                adopted.sourceHidden = publishedHidden
            }
            return adopted
        }
        if let selection, replay || (publishedHidden.isEmpty && filtered) || !preferences.excludedLegacyDevices.isEmpty {
            return try await withInput(selection, computing: computing) { try build($0) }
        }
        return try build(selection)
    }
}

extension AdoptedUsage {
    func preparing(_ devices: UsageDeviceSelection, local: String) async throws -> Self {
        guard case .devices(let ids) = devices, var selection else { return self }
        let subjects = normalized(Set(ids), local: local)
        guard subjects.count > 1, !unavailable, hidden.isDisjoint(with: subjects) else { return self }
        selection.prepared = try await UsageSelectionWorker.shared.rows(selection, subjects: subjects)
        var copy = self
        copy.selection = selection
        return copy
    }
}

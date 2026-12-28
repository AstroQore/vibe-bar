import Foundation

/// One lane across engine, ledger and cost readers. Keep the permit
/// through suspension while opening a verified SQLite generation.
actor UsageSelectionWorker {
    static let shared = UsageSelectionWorker()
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
        _ work: (AdoptedUsage.SelectionInput) throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        guard let reopen = source.reopen else { return try work(source) }
        let snapshot = try await reopen()
        do {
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

    func rows(_ source: AdoptedUsage.SelectionInput, subjects: Set<String>) async throws -> AdoptedUsage.ProjectionCache.Rows {
        try Task.checkCancellation()
        if let hit = source.cache.value.withLock({ $0 }), hit.subjects == subjects { return hit }
        return try await withInput(source) { try $0.projectedRows(subjects) }
    }

    func adopt(_ selection: AdoptedUsage.SelectionInput?, members: Set<String>, digest: String,
               states: [UsageSummaryState], days: [UsageSummaryDay], hidden: Set<String>,
               status: SyncUsageSummary.ReadResult.Status, loss: String?,
               preferences: DeviceSyncPreferences) async throws -> AdoptedUsage {
        let custom = hidden.isEmpty && (!preferences.excludedCostDevices.isEmpty || !preferences.excludedLegacyDevices.isEmpty)
        func build(_ loaded: AdoptedUsage.SelectionInput?) throws -> AdoptedUsage {
            var projection: UsageProjectionResult?
            if custom {
                guard let loaded else {
                    return AdoptedUsage(digest: digest, days: [], states: states, status: .waitingForEvidence, unrecoverableThrough: loss)
                }
                let aliases = AdoptedUsage.writerAliases(states)
                let included = Set(members.map { aliases[$0] ?? $0 })
                let excluded = Set(preferences.excludedCostDevices.map { aliases[$0] ?? $0 })
                projection = try loaded.project(included.subtracting(excluded))
            }
            var adopted = AdoptedUsage(digest: digest, days: days, states: states, hidden: hidden,
                custom: projection, status: status, unrecoverableThrough: loss)
            adopted.excludedCostDevices = preferences.excludedCostDevices
            try adopted.attachSelection(loaded, excludingEarly: preferences.excludedLegacyDevices)
            adopted.selection = selection
            return adopted
        }
        if let selection, custom || !preferences.excludedLegacyDevices.isEmpty {
            return try await withInput(selection) { try build($0) }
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

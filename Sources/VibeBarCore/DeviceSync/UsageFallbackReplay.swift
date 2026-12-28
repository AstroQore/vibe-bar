import Foundation

/// One flight per reader. Only the next verified merge may install its
/// result. No worker writes the ledger, presentation or publisher state.
actor UsageFallbackReplay {
    typealias Source = AdoptedUsage.SelectionInput
    private var job: Task<Void, Never>?
    private var generation = 0
    private var basis: Source?
    private var exclusions = Set<String>()
    private var authorizationHidden = Set<String>()
    private var ready: AdoptedUsage?
    private var deadline: ContinuousClock.Instant?
    private var stamp: String?
    private var runningDeadline: ContinuousClock.Instant?
    #if DEBUG
    private(set) var starts = 0
    func waitForCompletion() async { await job?.value }
    #endif

    func reset() {
        generation &+= 1
        job?.cancel()
        job = nil
        basis = nil
        ready = nil
        deadline = nil
        stamp = nil
    }

    func request(source: Source, digest: String, hidden: Set<String>, excluded: Set<String>,
                 previous: AdoptedUsage?, demand: Bool, force: Bool,
                 notify: @escaping @MainActor @Sendable () -> Void,
                 compute: @escaping @Sendable () async throws -> AdoptedUsage) -> AdoptedUsage? {
        if let basis, !source.mark.matchesUsageAuthority(basis.mark) || !source.sameAuthority(as: basis) || basis.excludingEarly != source.excludingEarly ||
            exclusions != excluded || hidden != authorizationHidden || stamp != digest {
            reset()
        }
        if var result = ready {
            ready = nil
            result.refreshing = result.selection != source
            result.refreshAt = deadline
            return result
        }
        if job == nil, demand || force, force || (deadline ?? .now) <= .now {
            runningDeadline = .now + UsageRefreshPolicy.maximumRest
            basis = source
            stamp = digest
            authorizationHidden = hidden
            exclusions = excluded
            let token = generation
            #if DEBUG
            starts += 1
            #endif
            job = Task(priority: .utility) { [weak self] in
                let start = ContinuousClock.now
                let result = try? await compute()
                guard !Task.isCancelled, let self else { return }
                await self.finish(token, result, elapsed: start.duration(to: .now), notify: notify)
            }
        }
        var waiting = previous
        waiting?.refreshing = true
        // Completion explicitly wakes the host. Avoid timer polling while
        // computing and keep a demanded retry possible after a failure.
        if job == nil {
            waiting?.refreshAt = deadline ?? previous?.refreshAt ?? .now
        } else {
            waiting?.refreshAt = runningDeadline
        }
        return waiting
    }

    private func finish(_ token: Int, _ result: AdoptedUsage?, elapsed: Duration,
                        notify: @MainActor @Sendable () -> Void) async {
        guard token == generation else { return }
        job = nil
        deadline = .now + UsageRefreshPolicy.rest(after: elapsed)
        ready = result
        await notify()
    }
}

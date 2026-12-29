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
    private struct Work: Sendable {
        let notify: @MainActor @Sendable () -> Void
        let compute: @Sendable () async throws -> AdoptedUsage
    }
    private var followUp: Work?
    #if DEBUG
    private(set) var starts = 0
    var retryAt: ContinuousClock.Instant? { deadline }
    func waitForCompletion() async { while let job { await job.value } }
    #endif

    func reset() {
        generation &+= 1
        job?.cancel()
        job = nil
        basis = nil
        ready = nil
        deadline = nil
        followUp = nil
    }

    func request(source: Source, digest: String, hidden: Set<String>, excluded: Set<String>,
                 previous: AdoptedUsage?, demand: Bool, force: Bool,
                 notify: @escaping @MainActor @Sendable () -> Void,
                 compute: @escaping @Sendable () async throws -> AdoptedUsage) -> AdoptedUsage? {
        if let basis, !source.sameReplayAuthority(as: basis) ||
            exclusions != excluded || hidden != authorizationHidden {
            reset()
        }
        // A manifest change alone neither authorizes an earlier retry nor
        // cancels an in-flight election. Its result retains its own proof.
        basis = source
        authorizationHidden = hidden
        exclusions = excluded
        let work = Work(notify: notify, compute: compute)
        if job != nil {
            if force || followUp != nil { followUp = work }
        } else if force || (ready == nil && demand && (deadline ?? .now) <= .now) {
            start(work)
        }
        var waiting = ready ?? previous
        let current = ready?.selection == source && ready?.digest == digest
        ready = nil
        waiting?.refreshing = job != nil || !current
        waiting?.replayRunning = job != nil
        waiting?.refreshAt = job != nil ? nil : (deadline ?? previous?.refreshAt ?? .now)
        return waiting
    }

    private func start(_ work: Work) {
        let token = generation
        #if DEBUG
        starts += 1
        #endif
        job = Task(priority: .utility) { [weak self] in
            let start = ContinuousClock.now
            let result = try? await work.compute()
            guard !Task.isCancelled, let self else { return }
            await self.finish(token, result, elapsed: start.duration(to: .now), notify: work.notify)
        }
    }

    private func finish(_ token: Int, _ result: AdoptedUsage?, elapsed: Duration,
                        notify: @MainActor @Sendable () -> Void) async {
        guard token == generation else { return }
        job = nil
        deadline = .now + UsageRefreshPolicy.rest(after: elapsed)
        if let result { ready = result }
        if let followUp {
            self.followUp = nil
            start(followUp)
        }
        await notify()
    }
}

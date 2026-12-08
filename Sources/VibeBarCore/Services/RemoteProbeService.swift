import Foundation
import Combine

@MainActor
public final class RemoteProbeService: ObservableObject {
    @Published public private(set) var machines: [RemoteMachineSummary] = []
    @Published public private(set) var configurationState: ConfigurationState = .unconfigured
    public enum ConfigurationState: Equatable, Sendable {
        case unconfigured, ready, credentialsUnavailable, configurationUnavailable, ledgerUnavailable

        public var isBlocked: Bool {
            switch self {
            case .credentialsUnavailable, .configurationUnavailable, .ledgerUnavailable: return true
            case .unconfigured, .ready: return false
            }
        }
    }
    @Published public private(set) var isRefreshing = false
    @Published public private(set) var lastUpdated: Date?
    @Published public private(set) var lastErrorCode: String?

    public var hasConfiguration: Bool { configurationState != .unconfigured }
    public var isConfigured: Bool { configurationState == .ready }

    private var config: RemoteCoreConfig?
    private var connection: Connection?
    private var ledger: RemoteUsageLedger?
    private var refreshLoop: Task<Void, Never>?
    private var needsConfigurationLoad = true
    private let configurationSource: ConfigurationSource?
    private let isDemo: Bool
    private let credentialRetryDelays: [Duration]

    /// Provisioning reads are injectable independently of Relay requests.
    struct ConfigurationSource: Sendable {
        var loadConfig: @Sendable () throws -> RemoteCoreConfig?
        var loadIdentity: @Sendable () throws -> RemoteCoreIdentity
        var makeClient: @Sendable (RemoteCoreConfig) throws -> RemoteRelayClient
        var openLedger: @Sendable (_ readOnly: Bool) throws -> RemoteUsageLedger
        var updateProbeRoster: @Sendable (RemoteCoreConfig) throws -> Void = { _ in }

        static let live = Self(
            loadConfig: { try RemoteCoreConfigStore.loadIfPresent() },
            loadIdentity: { try RemoteCoreIdentityStore.load() },
            makeClient: { config in
                let bearer = try RemoteCoreIdentityStore.relayBearerToken(workspaceID: config.workspaceID)
                return RemoteRelayClient(config: config, bearerToken: bearer)
            },
            openLedger: { try RemoteUsageLedger(readOnly: $0) },
            updateProbeRoster: { try RemoteCoreConfigStore.updateProbeRoster($0) }
        )
    }

    private struct Connection: Sendable {
        let identity: RemoteCoreIdentity
        let client: RemoteRelayClient
    }

    private struct ConfigurationRead: Sendable {
        let state: ConfigurationState
        var config: RemoteCoreConfig?
        var connection: Connection?
        var ledger: RemoteUsageLedger?
        var history: [RemoteMachineSummary]?
    }

    /// Identity wrapper for the one sync currently executing. Callers join the
    /// same run instead of queueing another pass, and identity comparison keeps
    /// a late completion from clearing a newer run.
    private final class RefreshRun {
        let task: Task<Void, Never>

        init(task: Task<Void, Never>) {
            self.task = task
        }
    }

    private var activeRefresh: RefreshRun?
    /// Bumped when a load starts or the service stops. A refresh captured the previous
    /// configuration; it must stop publishing (and acknowledging) the moment
    /// this no longer matches the generation it started under.
    private var configurationGeneration = 0
    /// Waits between retries of a Relay request the Relay asked us to repeat
    /// (429/503): 1s, then 2s, so three attempts in all. A stored property
    /// rather than a constant only so the test seam can collapse it to
    /// near-zero; it is deliberately not part of the public API.
    private var relayRetryDelays: [Duration] = [.seconds(1), .seconds(2)]

    /// Workspace this Core is bound to, for status display. Never a secret.
    public var workspaceID: UUID? { config?.workspaceID }
    public var coreDeviceID: UUID? { config?.coreDeviceID }
    public var relayURL: URL? { config?.relayURL }
    public var registeredProbeCount: Int { config?.probeSigningPublicKeys.count ?? 0 }

    /// Decrypted, local-only cost snapshots for the machines the user chose to
    /// merge into this Core. Returning an empty map on a transient ledger
    /// failure keeps the ordinary local snapshots usable.
    public func costSnapshots(
        includingMachineIDs machineIDs: Set<String>,
        now: Date = Date(),
        replacements: [String: Date] = [:]
    ) async -> [ToolType: CostSnapshot] {
        guard !needsConfigurationLoad, let config, let ledger, !machineIDs.isEmpty else { return [:] }
        do {
            return try await ledger.costSnapshots(
                workspaceID: config.workspaceID,
                selectedMachineIDs: machineIDs,
                now: now,
                replacements: replacements
            )
        } catch {
            SafeLog.warn("remote cost aggregation skipped: invalid local ledger state")
            return [:]
        }
    }

    public convenience init() {
        self.init(configurationSource: .live, isDemo: DemoMode.isEnabled)
    }

    init(
        configurationSource: ConfigurationSource,
        isDemo: Bool = false,
        credentialRetryDelays: [Duration] = [.seconds(5), .seconds(15), .seconds(60), .seconds(300)]
    ) {
        self.configurationSource = configurationSource
        self.isDemo = isDemo
        self.credentialRetryDelays = credentialRetryDelays
    }

    /// Test seam for a service already bound to a stubbed Relay and a
    /// temporary ledger.
    init(
        config: RemoteCoreConfig,
        identity: RemoteCoreIdentity,
        client: RemoteRelayClient,
        ledger: RemoteUsageLedger,
        relayRetryDelays: [Duration] = [.seconds(1), .seconds(2)]
    ) {
        configurationSource = nil
        isDemo = false
        credentialRetryDelays = []
        needsConfigurationLoad = false
        self.config = config
        self.connection = Connection(identity: identity, client: client)
        self.ledger = ledger
        self.relayRetryDelays = relayRetryDelays
        configurationState = .ready
    }

    private func loadConfiguration() async {
        guard let configurationSource else { return }
        configurationGeneration += 1
        let generation = configurationGeneration
        let demo = isDemo
        let result = await Task.detached(priority: .utility) {
            await Self.readConfiguration(configurationSource, isDemo: demo)
        }.value
        guard !Task.isCancelled, generation == configurationGeneration else { return }

        let sameBinding = config?.workspaceID == result.config?.workspaceID
            && config?.coreDeviceID == result.config?.coreDeviceID
            && result.state != .unconfigured
        let updatedMachines = result.history ?? (sameBinding ? machines : [])
        let blockedChanged = configurationState.isBlocked != result.state.isBlocked
        config = result.config
        connection = result.connection
        ledger = result.ledger
        needsConfigurationLoad = false
        configurationState = result.state
        lastErrorCode = nil
        if demo {
            lastUpdated = result.history?.map(\.lastSeenAt).max()
        } else if !sameBinding {
            lastUpdated = nil
        }
        if updatedMachines != machines || blockedChanged {
            machines = updatedMachines
        }
    }

    private nonisolated static func readConfiguration(
        _ source: ConfigurationSource, isDemo: Bool
    ) async -> ConfigurationRead {
        let config: RemoteCoreConfig
        do {
            guard let installed = try source.loadConfig() else {
                return ConfigurationRead(state: .unconfigured)
            }
            config = installed
        } catch {
            return await readHistory(source, state: .configurationUnavailable, config: nil)
        }

        if isDemo {
            return await readHistory(source, state: .ready, config: config)
        }
        let identity: RemoteCoreIdentity
        let client: RemoteRelayClient
        do {
            identity = try source.loadIdentity()
            client = try source.makeClient(config)
        } catch {
            return await readHistory(source, state: .credentialsUnavailable, config: config)
        }
        do {
            let ledger = try source.openLedger(false)
            return ConfigurationRead(
                state: .ready, config: config,
                connection: Connection(identity: identity, client: client), ledger: ledger
            )
        } catch {
            return await readHistory(source, state: .ledgerUnavailable, config: config)
        }
    }

    private nonisolated static func readHistory(
        _ source: ConfigurationSource, state: ConfigurationState, config: RemoteCoreConfig?
    ) async -> ConfigurationRead {
        do {
            let ledger = try source.openLedger(true)
            let history = try await ledger.historicalMachineSummaries(workspaceID: config?.workspaceID)
            return ConfigurationRead(
                state: state, config: config, ledger: state == .ready ? ledger : nil, history: history
            )
        } catch {
            return ConfigurationRead(state: state == .ready ? .ledgerUnavailable : state, config: config)
        }
    }

    /// Re-read provisioning after an explicit install or disconnect.
    /// Fence the old binding immediately and drain its work before loading.
    public func reconfigure() {
        let oldLoop = refreshLoop
        stop()
        needsConfigurationLoad = true
        start(after: oldLoop)
    }

    public func start() {
        start(after: nil)
    }

    private func start(after oldLoop: Task<Void, Never>?) {
        guard refreshLoop == nil else { return }
        refreshLoop = Task(priority: .utility) { [weak self] in
            await oldLoop?.value
            if let active = self?.activeRefresh {
                await active.task.value
                if self?.activeRefresh === active { self?.activeRefresh = nil }
            }
            guard !Task.isCancelled else { return }
            if self?.needsConfigurationLoad == true { await self?.loadConfiguration() }

            var attempt = 0
            while !Task.isCancelled, let state = self?.configurationState, self?.isDemo == false {
                do {
                    switch state {
                    case .credentialsUnavailable, .configurationUnavailable, .ledgerUnavailable:
                        guard let delays = self?.credentialRetryDelays, !delays.isEmpty else { return }
                        try await Task.sleep(for: delays[attempt])
                        attempt = min(attempt + 1, delays.count - 1)
                        await self?.loadConfiguration()
                    case .ready:
                        await self?.refresh()
                        try await Task.sleep(for: .seconds(60))
                    case .unconfigured:
                        return
                    }
                } catch {
                    return
                }
            }
        }
    }

    public func stop() {
        configurationGeneration += 1
        refreshLoop?.cancel()
        refreshLoop = nil
        activeRefresh?.task.cancel()
    }

    public func refresh() async {
        // Coalesce every overlapping caller onto the same pass. The previous
        // `while let` waited repeatedly on an already-completed task until its
        // owner cleared `activeRefresh`; when the waiter resumed first on the
        // MainActor, that became a tight loop which starved the owner and froze
        // the entire app at 100% CPU.
        if let existing = activeRefresh {
            await existing.task.value
            return
        }
        let run = RefreshRun(task: Task { await performRefresh() })
        activeRefresh = run
        await run.task.value
        if activeRefresh === run {
            activeRefresh = nil
        }
    }

    /// Learn the workspace's current probe roster from the Relay before any
    /// envelope is opened.
    ///
    /// A Core that joined with a one-time code authorizes nobody at all until
    /// this runs, and a Core provisioned from a file goes stale the moment its
    /// workspace enrolls or revokes a probe — so both paths repair themselves
    /// here, once per cycle. A roster fetch that fails keeps the installed
    /// map: an unreachable or older Relay must degrade to "no new probes",
    /// never to "reject everything".
    private func synchronizedProbeRoster(
        _ config: RemoteCoreConfig,
        client: RemoteRelayClient,
        generation: Int
    ) async -> RemoteCoreConfig {
        do {
            let devices = try await client.fetchDevices()
            guard generation == configurationGeneration else { return config }
            let resolution = RemoteProbeRoster.resolve(from: devices)
            if resolution.skipped > 0 {
                SafeLog.warn(
                    "remote roster: skipped \(resolution.skipped) active probe(s) with an unusable signing key"
                )
            }
            guard let configurationSource,
                  let updated = try RemoteProbeRoster.updatedConfiguration(
                for: config,
                resolution: resolution
            ) else { return config }
            try configurationSource.updateProbeRoster(updated)
            self.config = updated
            SafeLog.net("remote roster updated: \(updated.probeSigningPublicKeys.count) authorized probe(s)")
            return updated
        } catch {
            SafeLog.net(
                "remote roster refresh skipped: \((error as? RemoteSyncError)?.code ?? "unavailable")"
            )
            return config
        }
    }

    /// Thrown when `reconfigure()` replaced the configuration while a cycle was
    /// asleep between Relay retries. It travels to `performRefresh`'s outer
    /// catch, which already returns without publishing once the generation no
    /// longer matches — so the stale cycle unwinds quietly instead of resuming
    /// against a configuration it never validated.
    private struct RefreshSuperseded: Error {}

    /// Perform one Relay request, retrying a bounded number of times when the
    /// Relay or the network path reports a recoverable failure.
    ///
    /// The Relay sits behind an nginx rate limiter. A burst of requests is
    /// answered 429, and nginx (like most CDNs) also sheds load with 503.
    /// Neither says the request was malformed, yet both used to abort the whole
    /// cycle: the cursor stopped advancing and the UI reported
    /// `relay_http_error` / "Last sync: never" even though every batch before
    /// the burst had imported fine. Three attempts spread over 1s + 2s ride out
    /// a limiter window; if they are exhausted the error propagates exactly as
    /// before and the cycle records it.
    ///
    /// Transport failures (offline, DNS, timeout, connection, TLS) use the same
    /// bounded schedule. 400 (a cursor replayed against the wrong principal),
    /// 401, and 403 are real failures that will not fix themselves, and retrying
    /// them would just delay the error the user needs to see.
    ///
    /// `Retry-After` is **not** honored. `RemoteRelayClient.validate` collapses
    /// every non-200 into `RemoteSyncError.http(statusCode)`; widening that
    /// public, `Equatable` error case to carry a response header would ripple
    /// through the model, the client, and their tests for very little gain over
    /// a fixed schedule.
    private func withRelayRetry<T>(
        generation: Int,
        _ request: () async throws -> T
    ) async throws -> T {
        guard !Task.isCancelled, generation == configurationGeneration else { throw RefreshSuperseded() }
        for delay in relayRetryDelays {
            do {
                return try await request()
            } catch {
                let failure = RemoteSyncError.normalized(error)
                guard failure.isTransient else { throw failure }
                try await Task.sleep(for: delay)
                guard generation == configurationGeneration else { throw RefreshSuperseded() }
            }
        }
        // Retries exhausted: this attempt's failure is the cycle's failure.
        return try await request()
    }

    /// Commit one page's progress: a single ack for the last batch the page
    /// processed, then a single local cursor write at the same position.
    ///
    /// Both are watermarks, which is what makes the batching safe — the Relay
    /// stores `MAX(existing, through)` and the ledger's `relay_cursor` is simply
    /// where the next fetch resumes.
    private func commitPage(
        through cursor: String,
        config: RemoteCoreConfig,
        client: RemoteRelayClient,
        ledger: RemoteUsageLedger,
        generation: Int
    ) async throws {
        try await withRelayRetry(generation: generation) {
            try await client.acknowledge(cursor: cursor)
        }
        guard generation == configurationGeneration else { throw RefreshSuperseded() }
        try await ledger.recordSync(
            workspaceID: config.workspaceID,
            coreDeviceID: config.coreDeviceID,
            cursor: cursor,
            errorCode: nil
        )
    }

    private func performRefresh() async {
        guard !Task.isCancelled, !isRefreshing, !needsConfigurationLoad,
              var config = self.config, let connection, let ledger
        else { return }
        let (identity, client) = (connection.identity, connection.client)
        let generation = configurationGeneration
        isRefreshing = true
        defer { isRefreshing = false }
        config = await synchronizedProbeRoster(config, client: client, generation: generation)
        guard generation == configurationGeneration else { return }
        do {
            var cursor = try await ledger.relayCursor(
                workspaceID: config.workspaceID,
                coreDeviceID: config.coreDeviceID
            )
            var pageCount = 0
            var skippedSuperseded = 0
            while pageCount < 100 {
                pageCount += 1
                let page = try await withRelayRetry(generation: generation) {
                    try await client.fetch(after: cursor)
                }
                guard generation == configurationGeneration else { return }
                guard !page.batches.isEmpty else { break }
                // One ack per page, not one per batch. The Relay's ack is a
                // monotonic watermark (`last_batch_id = MAX(existing, through)`),
                // so acknowledging only the last batch a page actually processed
                // is exactly equivalent to acknowledging each of them — at a
                // tenth of the requests. Draining a backlog of a few hundred
                // queued batches used to fire that many POST /acks in a tight
                // burst, which tripped the Relay's nginx rate limit; the
                // resulting 429 is not the superseded case, so it escaped the
                // per-batch catch and aborted the whole cycle with the cursor
                // still parked at its starting position.
                //
                // Crash safety: if the app dies after a page is processed but
                // before its ack lands, the next fetch re-delivers those
                // batches. `importBatch` dedups on `remote_imported_batches` and
                // `noteSupersededBatch` inserts with ON CONFLICT DO NOTHING, so
                // a redelivery is a no-op — the work is repeated at worst, never
                // double-counted.
                var processed: String?
                do {
                    for batch in page.batches {
                        guard generation == configurationGeneration else { return }
                        do {
                            let opened = try RemoteProtocolCrypto.openIngestEnvelope(
                                batch.envelope,
                                config: config,
                                identity: identity,
                                acceptedAt: batch.receivedAt
                            )
                            let payload = try RemotePayloadDecoder.decode(opened.plaintext)
                            guard payload.workspaceID == config.workspaceID,
                                  payload.producerID == opened.producerID
                            else { throw RemoteSyncError.invalidPayload }
                            _ = try await ledger.importBatch(
                                payload,
                                sequence: opened.sequence,
                                receivedAt: batch.receivedAt
                            )
                        } catch RemoteSyncError.supersededEnvelope(let producerID, let sequence) {
                            // Authenticated backlog from a revoked Core
                            // generation: encrypted to a recipient key no current
                            // device holds, so it can never be imported. Count it
                            // as processed anyway so the page's ack lets the
                            // Relay's cursor-aware GC reclaim it, then keep going.
                            // Aborting here (the old behavior) would wedge the
                            // cursor and make every later sync repeat this
                            // failure. Every non-superseded error still propagates
                            // to the outer catch, unchanged.
                            //
                            // Skipping is not the same as ignoring: the sequence
                            // is recorded so the producer's watermark moves past
                            // it. Advancing only the Relay cursor (the dev.18
                            // behavior) left the ledger at 0 while the cursor
                            // walked over the whole superseded backlog, so the
                            // first current-epoch batch arrived as a
                            // `sequence_gap` and wedged the sync in a different
                            // place. The producer and sequence come from the error
                            // itself — both were signature-verified inside
                            // `openIngestEnvelope`, so the envelope is never
                            // parsed a second time here.
                            skippedSuperseded += 1
                            try await ledger.noteSupersededBatch(
                                workspaceID: config.workspaceID,
                                producerID: producerID,
                                sequence: sequence,
                                receivedAt: batch.receivedAt
                            )
                        }
                        processed = batch.cursor
                    }
                } catch {
                    // A non-superseded failure still aborts the cycle, exactly as
                    // before — but the batches this page already imported must not
                    // be replayed on every future cycle, so their watermark is
                    // committed before the error propagates. Both halves are
                    // best-effort on purpose: the batch failure is the one the
                    // cycle has to report, so neither a refused ack nor a ledger
                    // write may replace it.
                    if let processed {
                        try? await commitPage(
                            through: processed,
                            config: config,
                            client: client,
                            ledger: ledger,
                            generation: generation
                        )
                    }
                    throw error
                }
                guard let processed else { break }
                try await commitPage(
                    through: processed,
                    config: config,
                    client: client,
                    ledger: ledger,
                    generation: generation
                )
                cursor = processed
                if page.batches.count < 10 { break }
            }
            if skippedSuperseded > 0 {
                // Count only — never envelope contents or keys.
                SafeLog.warn(
                    "remote sync skipped \(skippedSuperseded) superseded-epoch batch(es)"
                )
            }
            let summaries = try await ledger.machineSummaries(workspaceID: config.workspaceID)
            guard generation == configurationGeneration else { return }
            machines = summaries
            lastUpdated = Date()
            lastErrorCode = nil
        } catch {
            guard generation == configurationGeneration else { return }
            let failure = RemoteSyncError.normalized(error)
            let code = failure.code
            lastErrorCode = code
            SafeLog.net("remote sync failed: \(code)")
            try? await ledger.recordSync(
                workspaceID: config.workspaceID,
                coreDeviceID: config.coreDeviceID,
                cursor: nil,
                errorCode: code
            )
            let summaries = try? await ledger.machineSummaries(workspaceID: config.workspaceID)
            guard generation == configurationGeneration else { return }
            machines = summaries ?? machines
        }
    }
}

import Foundation

public actor DeviceSyncTranscriptService {
    public typealias Loader = @Sendable (SessionSummary) async throws -> TranscriptWindow?

    public enum SynchronizationEvent: Sendable {
        case traffic, maintenance
    }

    private struct Target: Hashable, Sendable {
        let device: String
        let key: SyncTranscript.Key
    }

    struct Publication: Sendable {
        let active: Int64
        let bytes: Int
        let digest: String
        var pinnedUntil: Int64 = 0
    }

    private let engine: DeviceSyncEngine
    private let homeDirectory: String
    private let registry: SessionProviderRegistry
    private let sessionReader: SessionReviewIndex?
    private let byteBudget: Int
    private let clock: @Sendable () -> Date
    private let load: Loader
    private var attached = false
    private var working = false
    private struct Scan {
        let index: ObjectIdentifier
        let generation: UInt64
        var offset: Int?
        var hostExports: [SessionProvider: Set<String>] = [:]
    }

    private var lastValidatedRules: DeviceSyncPreferences.ProjectRules?
    private var pruneHour: Int64?
    private var prunedGeneration: UInt64?
    private var preferredHostActivity: [SyncTranscript.Key: Int64] = [:]
    private var bodyHeads: UInt64?
    private var expiryHour: Int64?
    private var bodyPeers: Set<String> = []
    private var requestHeads: UInt64?
    private var peerTraffic: [String: [SyncJSON]] = [:]
    private var bodies: [SyncTranscript.Key: Publication] = [:]
    private var requests: [Target: SyncTranscript.Request] = [:]
    // The session and transcript feeds advance independently. Do not treat a
    // response as complete merely because an earlier body is already on disk.
    private var requiredActivity: [Target: Int64] = [:]
    private var queued: Set<Target> = []
    private var responseExpiry: [String: Int64] = [:]
    private var completed: [Target: (SyncTranscript.Response.Status, Int64)] = [:]
    private var scan: Scan?
    private var preparation = DeviceSyncTranscriptPreparation()
    private var removedRequests: [String: Int64] = [:]
    private var synchronizationObservers: [UUID: AsyncStream<SynchronizationEvent>.Continuation] = [:]

    public init(engine: DeviceSyncEngine, homeDirectory: String = RealHomeDirectory.path, byteBudget: Int = DeviceSyncTranscriptService.defaultByteBudget,
                clock: @escaping @Sendable () -> Date = { Date() }, load: Loader? = nil,
                sessionReader: SessionReviewIndex? = nil) {
        self.engine = engine
        self.sessionReader = sessionReader
        self.homeDirectory = homeDirectory
        self.registry = SessionProviderRegistry.standard(homeDirectory: homeDirectory)
        self.byteBudget = max(0, byteBudget)
        self.clock = clock
        self.load = load ?? { summary in try await Self.localBody(summary, homeDirectory: homeDirectory) }
    }

    /// What one device may hold of conversation text for the others.
    public static let defaultByteBudget = 64 * 1024 * 1024

    public func hasPendingPublication() -> Bool {
        !queued.isEmpty || !removedRequests.isEmpty || scan?.offset != nil
    }

    /// Coalesce arrivals while a pass is running. Periodic maintenance also
    /// covers index changes and retries after a failed publication.
    public func synchronizationEvents(idleInterval: Duration = .seconds(2)) async -> AsyncStream<SynchronizationEvent> {
        let changes = await engine.collectionChanges(in: [SyncTranscript.requestCollection, SyncTranscript.collection])
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: SynchronizationEvent.self, bufferingPolicy: .bufferingNewest(1))
        synchronizationObservers[id] = continuation
        continuation.yield(.maintenance)
        let traffic = Task {
            for await _ in changes { continuation.yield(.traffic) }
        }
        let timer = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: max(.seconds(2), idleInterval)) }
                catch { return }
                continuation.yield(.maintenance)
            }
        }
        continuation.onTermination = { [weak self] _ in
            traffic.cancel()
            timer.cancel()
            Task { await self?.removeSynchronizationObserver(id) }
        }
        return stream
    }

    private func removeSynchronizationObserver(_ id: UUID) { synchronizationObservers[id] = nil }

    public func detach() {
        attached = false
        pruneHour = nil
        prunedGeneration = nil
        preferredHostActivity = [:]
        lastValidatedRules = nil
        bodyHeads = nil
        expiryHour = nil
        bodyPeers = []
        requestHeads = nil
        peerTraffic = [:]
        bodies = [:]
        requests = [:]
        requiredActivity = [:]
        queued = []
        responseExpiry = [:]
        completed = [:]
        scan = nil
        preparation = .init()
        removedRequests = [:]
    }

    public func remoteTranscript(sessionID: String, device: String, waitUpTo: Duration,
                                 provider: SessionProvider = .codex, summary: SessionSummary? = nil) async -> DeviceSyncTranscriptResult {
        guard let id = SyncSession.sessionID(sessionID), let deviceID = UUID(uuidString: device)?.uuidString.lowercased(),
              let now = SyncQuota.seconds(clock()),
              await engine.collectionKey(SyncTranscript.collection) != nil else { return .unavailable }
        let peers = await engine.devices()
        guard let peer = peers.first(where: { $0.id == deviceID && !$0.isLocal && $0.state != .revoked }) else { return .notFound }
        let target = Target(device: deviceID, key: .init(provider: provider, id: id))
        let activity = (summary?.lastActiveAt ?? summary?.createdAt).flatMap(SyncQuota.seconds) ?? 0
        let timer = ContinuousClock()
        let deadline = timer.now.advanced(by: min(.seconds(20), max(.zero, waitUpTo)))
        var observedHead: UInt64?
        repeat {
            if Task.isCancelled { return .unavailable }
            let revision = await engine.collectionRevision(SyncTranscript.collection)
            if observedHead != revision || bodyHeads != revision {
                do {
                    try await indexBodies(peers: Set(peers.filter { !$0.isLocal && $0.state != .revoked }.map(\.id)))
                    if let body = try await engine.store.transcript(owner: target.device, key: target.key, now: now),
                       body.active >= activity {
                        return .available(Self.transcript(body, peer: peer, summary: summary))
                    }
                } catch { return .unavailable }
                observedHead = revision
            }
            if let result = completed[target], result.1 > now {
                switch result.0 {
                case .sharingDisabled: return .sharingDisabled
                case .notFound: return .notFound
                case .available: observedHead = nil
                }
            }
            if requests[target]?.expires ?? 0 <= now {
                guard requests.count < 128 else { return .unavailable }
                completed[target] = nil
                requiredActivity[target] = activity
                requests[target] = .init(key: target.key, device: target.device, now: now)
                queued.insert(target)
                for observer in synchronizationObservers.values { observer.yield(.traffic) }
            }
            let remaining = timer.now.duration(to: deadline)
            guard remaining > .zero else { break }
            do { try await Task.sleep(for: min(.milliseconds(100), remaining)) }
            catch { return .unavailable }
        } while timer.now < deadline
        let live = await engine.devices().first { $0.id == peer.id }?.state
        return .requested(peerOffline: live != .current)
    }

    /// Run alongside the engine's feed loop. Requests get priority over a
    /// small, cancellable prepush slice.
    public func synchronize(index: SessionIndexStore?, generation: UInt64, preferences: DeviceSyncPreferences,
                            event: SynchronizationEvent = .maintenance) async throws {
        guard !working, let now = SyncQuota.seconds(clock()),
              await engine.collectionKey(SyncTranscript.collection) != nil else { return }
        guard !working else { return }
        working = true
        defer { working = false }
        let devices = await engine.devices()
        guard let local = devices.first(where: \.isLocal), local.state != .revoked else { return }
        let peers = Set(devices.filter { !$0.isLocal && $0.state != .revoked }.map(\.id))
        try await indexBodies(peers: peers)
        if !attached { try await restore(now: now) }
        try Task.checkCancellation()

        let rules = DeviceSyncPreferences.ProjectRules(preferences.excludedDirectories, homeDirectory: homeDirectory)
        let rulesChanged = lastValidatedRules != rules
        if !preferences.shareTranscripts {
            if !bodies.isEmpty {
                try await engine.submit(collection: SyncTranscript.collection, changes: [], reset: true)
                bodies = [:]
            }
            scan = nil
            preparation = .init()
            lastValidatedRules = nil
        } else {
            if rulesChanged {
                scan = nil
                preparation = .init()
            }
            if !preferences.prepushTranscripts { scan = nil }
        }

        try await refreshTraffic(peers: peers)
        try await reconcileRequests(local: local.id, now: now)
        try await answerRequests(local: local.id, index: index, generation: generation, rules: rules,
                                 sharing: preferences.shareTranscripts, now: now)
        if expiryHour != now / 3600 {
            try await engine.store.expireTranscriptPayloads(before: now - SyncSession.retainedSeconds)
            expiryHour = now / 3600
        }
        if preferences.shareTranscripts, rulesChanged || pruneHour != now / 3600 || prunedGeneration != generation {
            try await prune(index: index, rules: rules, now: now, rulesChanged: rulesChanged)
            preparation.expire(before: now - SyncSession.retainedSeconds)
            pruneHour = now / 3600
            if index != nil { prunedGeneration = generation }
            preferredHostActivity = preferredHostActivity.filter { $0.value >= now - SyncSession.retainedSeconds }
            if index != nil { lastValidatedRules = rules }
        }
        // Feed changes should never accelerate speculative file reads,
        // including when this Mac is seeing its own prepush arrive.
        guard case .maintenance = event else { return }
        if preferences.shareTranscripts, preferences.prepushTranscripts, let index {
            try await prepush(index: index, generation: generation, rules: rules, now: now)
        }
    }

    private func indexBodies(peers: Set<String>) async throws {
        let revision = await engine.collectionRevision(SyncTranscript.collection)
        guard bodyHeads != revision || bodyPeers != peers else { return }
        try await engine.store.indexTranscripts(peers: peers)
        bodyHeads = revision
        bodyPeers = peers
    }

    private func restore(now: Int64) async throws {
        bodies = try await engine.transcriptPublications()
        let traffic = try await engine.publishedRecords(collection: SyncTranscript.requestCollection)
        for row in traffic {
            if let request = SyncTranscript.Request(row, now: now) {
                let target = Target(device: request.device, key: request.key)
                if let existing = requests[target], queued.remove(target) != nil {
                    removedRequests[existing.identifier] = existing.expires
                }
                requests[target] = request
            } else if let response = SyncTranscript.Response(row, now: now) {
                responseExpiry[response.identifier] = response.expires
            } else if let expires = row["expires"]?.number, expires <= now {
                if let nonce = try? row["nonce"]?.uuid(), row["kind"] == .string("transcript_request") {
                    removedRequests["request/\(nonce)"] = expires
                } else if let response = SyncTranscript.Response(row, now: expires - 1) {
                    responseExpiry[response.identifier] = expires
                }
            }
        }
        attached = true
    }

    private func refreshTraffic(peers: Set<String>) async throws {
        let revision = await engine.collectionRevision(SyncTranscript.requestCollection)
        guard requestHeads != revision || !Set(peerTraffic.keys).isSubset(of: peers) else { return }
        let heads = try await engine.store.visibleHeads(collection: SyncTranscript.requestCollection)
        var refreshed: [String: [SyncJSON]] = [:]
        for owner in peers where heads[owner] != nil {
            try Task.checkCancellation()
            refreshed[owner] = try await engine.store.visibleRequestPayloads(owner: owner)
        }
        peerTraffic = refreshed
        requestHeads = revision
    }

    private func reconcileRequests(local: String, now: Int64) async throws {
        completed = completed.filter { $0.value.1 > now }
        for (target, request) in requests {
            if request.expires <= now {
                queued.remove(target)
                requests.removeValue(forKey: target)
                requiredActivity[target] = nil
                removedRequests[request.identifier] = request.expires
                continue
            }
            let responses = (peerTraffic[target.device] ?? []).prefix(1_024).compactMap { SyncTranscript.Response($0, now: now) }
            guard let response = responses.first(where: {
                $0.recipient == local && $0.nonce == request.nonce && $0.expires == request.expires
            }) else { continue }
            if response.status == .available {
                guard let body = try await engine.store.transcript(owner: target.device, key: target.key, now: now),
                      body.active >= (requiredActivity[target] ?? 0) else { continue }
            }
            requiredActivity[target] = nil
            completed[target] = (response.status, request.expires)
            queued.remove(target)
            requests.removeValue(forKey: target)
            removedRequests[request.identifier] = request.expires
        }
        let expired = responseExpiry.filter { $0.value <= now }
        let submitted = queued.compactMap { requests[$0] }
        let deletes = Set(removedRequests.keys).union(expired.keys)
        let changes = deletes.sorted().map { SyncMutation(identifier: $0, payload: nil) }
            + submitted.map { SyncMutation(identifier: $0.identifier, payload: $0.wire) }
        guard !changes.isEmpty else { return }
        for start in stride(from: 0, to: changes.count, by: 128) {
            try await engine.submit(collection: SyncTranscript.requestCollection,
                                    changes: Array(changes[start..<min(start + 128, changes.count)]))
        }
        for request in submitted { queued.remove(Target(device: request.device, key: request.key)) }
        for key in deletes {
            responseExpiry.removeValue(forKey: key)
            removedRequests.removeValue(forKey: key)
        }
    }

    private func answerRequests(local: String, index: SessionIndexStore?, generation: UInt64,
                                rules: DeviceSyncPreferences.ProjectRules,
                                sharing: Bool, now: Int64) async throws {
        guard responseExpiry.count < 256 else { return }
        var answered = 0
        for (owner, records) in peerTraffic.sorted(by: { $0.key < $1.key }) {
            for row in records.prefix(1_024) {
                try Task.checkCancellation()
                guard let request = SyncTranscript.Request(row, now: now), request.device == local else { continue }
                var response = SyncTranscript.Response(request: request, recipient: owner, status: .sharingDisabled)
                guard responseExpiry[response.identifier] == nil else { continue }
                if sharing {
                    guard let index else { continue }
                    let summary = try await preferredSummary(index: index, key: request.key)
                    let available: Bool
                    if let summary {
                        available = try await publish(summary, generation: generation, rules: rules, now: now,
                                                      requestedUntil: request.expires)
                    } else {
                        available = false
                    }
                    response = SyncTranscript.Response(request: request, recipient: owner, status: available ? .available : .notFound)
                }
                try Task.checkCancellation()
                try await engine.submit(collection: SyncTranscript.requestCollection, changes: [
                    .init(identifier: response.identifier, payload: response.wire)
                ])
                responseExpiry[response.identifier] = response.expires
                answered += 1
                if answered >= 4 { return }
            }
        }
    }

    private func prune(index: SessionIndexStore?, rules: DeviceSyncPreferences.ProjectRules,
                       now: Int64, rulesChanged: Bool) async throws {
        let archived = if let sessionReader, index != nil {
            try await sessionReader.archivedTranscriptKeys()
        } else { Set<SyncTranscript.Key>() }
        var expired: Set<SyncTranscript.Key> = []
        for (key, body) in bodies {
            if body.active < now - SyncSession.retainedSeconds || archived.contains(key) {
                expired.insert(key)
            } else if rulesChanged || (sessionReader == nil && (key.provider == .grok || key.provider == .cursor)) {
                let summary = if let index { try await preferredSummary(index: index, key: key) } else { nil as SessionSummary? }
                if let summary, summary.isArchived == true {
                    expired.insert(key)
                } else if rulesChanged, index != nil {
                    if let summary,
                       rules.allowsSession(summary, home: homeDirectory),
                       registry.transcriptFileURL(for: summary).map({ rules.allowsSessionPath($0.path) }) ?? true {
                        continue
                    }
                    expired.insert(key)
                } else if rulesChanged, rules.hasExclusions {
                    expired.insert(key)
                }
            }
        }
        try await deleteBodies(expired)
    }

    private func deleteBodies(_ keys: Set<SyncTranscript.Key>) async throws {
        let ids = keys.sorted { $0.identifier < $1.identifier }
        for start in stride(from: 0, to: ids.count, by: 128) {
            let part = ids[start..<min(start + 128, ids.count)]
            try await engine.submit(collection: SyncTranscript.collection, changes: part.map {
                .init(identifier: $0.identifier, payload: nil)
            })
            for key in part { bodies.removeValue(forKey: key) }
        }
    }

    private func prepush(index: SessionIndexStore, generation: UInt64,
                         rules: DeviceSyncPreferences.ProjectRules, now: Int64) async throws {
        guard byteBudget > 0 else { return }
        let identity = ObjectIdentifier(index)
        if scan?.index != identity || (scan?.offset == nil && scan?.generation != generation) {
            scan = Scan(index: identity, generation: generation, offset: 0)
        }
        guard let offset = scan?.offset else { return }
        let floor = Date(timeIntervalSince1970: Double(now - SyncSession.retainedSeconds))
        let page = try await index.summaryPage(since: floor, excludingProviderVariantPrefix: "auto-review:", offset: offset, limit: 500)
        guard !page.summaries.isEmpty else {
            scan?.offset = nil
            return
        }
        let deadline = ContinuousClock.now + .milliseconds(250)
        var attempts = 0
        var visited = 0
        for row in page.summaries where row.isArchived == false {
            if let target = target(row, rules: rules, now: now), preparation.canTrack(target.key) {
                preferredHostActivity[target.key] = max(preferredHostActivity[target.key] ?? 0, target.active)
            }
        }
        for summary in page.summaries {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { break }
            if let target = target(summary, rules: rules, now: now), preparation.canTrack(target.key),
               !prefersHost(over: summary, key: target.key, active: target.active) {
                let check = preparation.checked[target.key]
                if check?.revision.matchesIndexedHostRow(summary) == true {
                    visited += 1
                    continue
                }
                if summary.isArchived == nil, summary.provider == .grok || summary.provider == .cursor,
                   let sessionReader,
                   let preferred = try await sessionReader.preferredSyncSummary(provider: target.key.provider, id: target.key.id),
                   preferred.sourcePath != summary.sourcePath {
                    visited += 1
                    continue
                }
                if summary.isArchived == false, let check, check.revision.transcriptPath == nil,
                   check.revision.matchesIndexedHostRow(summary, allowingMissingBody: true),
                   knownMissingHostExport(summary, deadline: deadline) {
                    visited += 1
                    continue
                }
                let revision = DeviceSyncTranscriptPreparation.Revision(summary, generation: generation, registry: registry)
                if revision.transcriptPath.map(rules.allowsSessionPath) ?? true,
                   check?.revision != revision, check.map({ $0.active <= target.active }) ?? true {
                    // Leave the first unprocessed row for the next tick.
                    guard attempts < 8 else { break }
                    let requestRevision = await engine.collectionRevision(SyncTranscript.requestCollection)
                    guard queued.isEmpty, requestHeads == requestRevision else { break }
                    attempts += 1
                    _ = try await publish(summary, target: target, revision: revision, now: now)
                    await Task.yield()
                }
            }
            visited += 1
        }
        let end = offset + visited
        scan?.offset = end < page.totalCount ? end : nil
    }

    private func preferredSummary(index: SessionIndexStore, key: SyncTranscript.Key) async throws -> SessionSummary? {
        if (key.provider == .grok || key.provider == .cursor), let sessionReader {
            return try await sessionReader.preferredSyncSummary(provider: key.provider, id: key.id)
        }
        return try await index.summary(provider: key.provider, sessionID: key.id)
    }

    /// Negative hints only suppress checks for previously unreadable host
    /// rows with unchanged index metadata. Positive reads always use the kit
    /// for path validation, duplicate detection, and desktop legacy fallback.
    private func knownMissingHostExport(_ row: SessionSummary, deadline: ContinuousClock.Instant) -> Bool {
        if let ids = scan?.hostExports[row.provider] { return !ids.contains(row.sessionID) }
        let store = row.provider == .cursor ? "agent-host-daemon" : "agent-host"
        let root = URL(fileURLWithPath: homeDirectory).appendingPathComponent(".grok/\(store)/projects")
        let projects: [URL]
        do {
            projects = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        } catch let error as NSError {
            guard error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoSuchFileError else { return false }
            projects = []
        }
        guard projects.count <= 10_000 else { return false }
        var ids: Set<String> = []
        for project in projects {
            guard ContinuousClock.now < deadline else { return false }
            let transcripts = project.appendingPathComponent("agent-transcripts")
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: transcripts.path) else { continue }
            ids.formUnion(entries)
            guard ids.count <= DeviceSyncTranscriptPreparation.maximumTracked else { return false }
        }
        scan?.hostExports[row.provider] = ids
        return !ids.contains(row.sessionID)
    }

    private func prefersHost(over row: SessionSummary, key: SyncTranscript.Key, active: Int64) -> Bool {
        row.isArchived == nil && preferredHostActivity[key] == active
    }

    private func target(_ row: SessionSummary, rules: DeviceSyncPreferences.ProjectRules,
                        now: Int64) -> (key: SyncTranscript.Key, active: Int64)? {
        guard row.isArchived != true, let id = SyncSession.sessionID(row.sessionID),
              rules.allowsSession(row, home: homeDirectory),
              let active = (row.lastActiveAt ?? row.createdAt).flatMap(SyncQuota.seconds),
              (now - SyncSession.retainedSeconds...now + 300).contains(active) else { return nil }
        return (.init(provider: row.provider, id: id), active)
    }

    private func publish(_ row: SessionSummary, generation: UInt64, rules: DeviceSyncPreferences.ProjectRules,
                         now: Int64, requestedUntil: Int64) async throws -> Bool {
        guard let target = target(row, rules: rules, now: now),
              !prefersHost(over: row, key: target.key, active: target.active) else { return false }
        let revision = DeviceSyncTranscriptPreparation.Revision(row, generation: generation, registry: registry)
        guard revision.transcriptPath.map(rules.allowsSessionPath) ?? true else { return false }
        return try await publish(row, target: target, revision: revision, now: now, requestedUntil: requestedUntil)
    }

    private func publish(_ row: SessionSummary, target: (key: SyncTranscript.Key, active: Int64),
                         revision: DeviceSyncTranscriptPreparation.Revision,
                         now: Int64, requestedUntil: Int64 = 0) async throws -> Bool {
        let (key, active) = target
        if let previous = bodies[key], previous.active > active {
            bodies[key]?.pinnedUntil = max(previous.pinnedUntil, requestedUntil)
            return true
        }
        if let check = preparation.checked[key], check.revision == revision, check.active == active {
            if let previous = bodies[key], previous.digest == check.digest {
                bodies[key]?.pinnedUntil = max(previous.pinnedUntil, requestedUntil)
                return true
            }
            if check.digest == nil, requestedUntil == 0 { return false }
        }
        let used = bodies.values.reduce(0) { $0 + $1.bytes } - (bodies[key]?.bytes ?? 0)
        let availableForEviction = bodies.filter { $0.key != key && $0.value.pinnedUntil <= now }
            .sorted { ($0.value.active, $0.key.identifier) < ($1.value.active, $1.key.identifier) }
        if used >= byteBudget, requestedUntil == 0,
           availableForEviction.first.map({ $0.value.active >= active }) ?? true { return false }

        let excerpt: DeviceSyncTranscriptPreparation.Excerpt?
        if let cached = preparation.excerpt(for: key, revision: revision), cached.wire["active_at"]?.number == active {
            excerpt = cached
        } else {
            let window: TranscriptWindow?
            do { window = try await load(row) }
            catch is CancellationError { throw CancellationError() }
            catch { window = nil }
            try Task.checkCancellation()
            let verified = DeviceSyncTranscriptPreparation.Revision(row, generation: revision.indexFallback, registry: registry)
            guard verified == revision else { return false }
            excerpt = try window.flatMap {
                try DeviceSyncTranscriptPreparation.Excerpt(SyncTranscript.Body(key: key, active: active, window: $0).wire)
            }
            if let excerpt { preparation.remember(excerpt, for: key, revision: revision) }
        }
        let check = DeviceSyncTranscriptPreparation.Check(revision: revision, active: active, digest: excerpt?.digest)
        guard let excerpt, excerpt.bytes <= byteBudget else {
            preparation.record(check, for: key)
            return false
        }
        if let previous = bodies[key], previous.digest == excerpt.digest {
            bodies[key]?.pinnedUntil = max(previous.pinnedUntil, requestedUntil)
            preparation.record(check, for: key)
            return true
        }
        var projected = used + excerpt.bytes
        var evictions: Set<SyncTranscript.Key> = []
        for (candidate, old) in availableForEviction where projected > byteBudget {
            if requestedUntil == 0, old.active >= active { break }
            evictions.insert(candidate)
            projected -= old.bytes
        }
        guard projected <= byteBudget else {
            preparation.record(check, for: key)
            return false
        }
        try await deleteBodies(evictions)
        try await engine.submit(collection: SyncTranscript.collection, changes: [.init(identifier: key.identifier, payload: excerpt.wire)])
        bodies[key] = .init(active: active, bytes: excerpt.bytes, digest: excerpt.digest, pinnedUntil: requestedUntil)
        preparation.record(check, for: key)
        return true
    }

    private static func transcript(_ body: SyncTranscript.Body, peer: SyncDeviceInfo,
                                   summary: SessionSummary?) -> DeviceSyncTranscript {
        let source = DeviceSyncOrigin(peer)
        let row = summary ?? SessionSummary(provider: body.key.provider, sessionID: body.key.id,
            lastActiveAt: Date(timeIntervalSince1970: Double(body.active)), sourcePath: "remote/\(peer.id)")
        return .init(session: .init(summary: row, source: source, hasTranscript: true),
                     messages: body.messages, isExcerpt: body.excerpt, coverage: body.coverage)
    }

    /// How far the check that a log still belongs to the session reads into
    /// a plain Codex rollout. The adapter defers a read whose ten-line header
    /// does not fit its budget, and that header opens with a `session_meta`
    /// carrying the base instructions: hundreds of kilobytes, sometimes
    /// megabytes. At 64 KiB nearly every current rollout was deferred, which
    /// the caller reads as no log, so the phone was told `not_found`. The
    /// reader stops at the tenth line, or at the fortieth when the header
    /// holds no prompt, so the budget is a ceiling on both reads together.
    static let codexIdentityHeadByteLimit = 4 << 20

    static func localBody(_ summary: SessionSummary, homeDirectory: String) async throws -> TranscriptWindow? {
        let task = Task.detached(priority: .utility) {
            let registry = SessionProviderRegistry.standard(homeDirectory: homeDirectory)
            guard let adapter = registry.adapter(for: summary.provider) else { return nil as TranscriptWindow? }
            let roots = adapter.roots(homeDirectory: homeDirectory).map {
                $0.resolvingSymlinksInPath().standardizedFileURL.path
            }
            guard !SessionPathFence.isSymbolicLink(summary.sourcePath),
                  SessionPathFence.isContained(summary.sourcePath, in: roots) else { return nil }
            let url = URL(fileURLWithPath: summary.sourcePath)
            let scratch = VibeBarLocalStore.sessionIndexScratchDirectoryURL(homeDirectory: homeDirectory)
            let limit = TranscriptWindowRequest.findScanByteLimit
            guard let transcript = adapter.transcriptFileURL(for: summary) else { return nil }
            let isSeparate = transcript.path != url.path
            if isSeparate {
                // Export roots authorize reading only. The metadata locator
                // above and deletion targets keep their own containment checks.
                let home = URL(fileURLWithPath: homeDirectory).resolvingSymlinksInPath().standardizedFileURL
                let exports: [String]
                switch summary.provider {
                case .grok: exports = [home.appendingPathComponent(".grok/agent-host/projects").path]
                case .cursor: exports = [home.appendingPathComponent(".grok/agent-host-daemon/projects").path]
                default: exports = []
                }
                guard SessionPathFence.isContained(transcript.path, in: roots + exports),
                      DeviceSyncTranscriptPreparation.FileStamp(transcript.path) != nil else { return nil }
            }
            guard SessionParsing.fileSize(transcript) <= limit
                    || (!isSeparate && SessionIndexingBounds.headTruncatableProviders.contains(summary.provider))
            else { return nil }
            let metadata: SessionSummary
            switch adapter {
            case let codex as CodexSessionAdapter:
                metadata = try codex.extractMetadata(fileURL: url, headByteLimit: codexIdentityHeadByteLimit)
            case let claude as ClaudeSessionAdapter: metadata = try claude.extractMetadata(fileURL: url, headByteLimit: 64 << 10)
            case let cowork as ClaudeCoworkSessionAdapter: metadata = try cowork.extractMetadata(fileURL: url, headByteLimit: 64 << 10)
            default: metadata = try adapter.extractMetadata(fileURL: url)
            }
            guard metadata.sessionID == summary.sessionID else { return nil }
            let read: SessionIndexingBounds.BoundedTranscript
            if summary.provider == .codex, CodexRolloutFile.isCompressed(url) {
                // The compressed file can be small while the decoded log is
                // much larger than the excerpt ceiling.
                read = try SessionIndexingBounds.readHead(adapter: adapter, fileURL: url,
                                                          limit: limit, scratchDirectory: scratch)
            } else {
                read = try SessionIndexingBounds.readTranscript(adapter: adapter, fileURL: url,
                                                                headByteLimit: limit, scratchDirectory: scratch)
            }
            let messages = read.document.messages
            let truncated = read.isHeadTruncated || read.document.truncated
            return TranscriptWindow(messages: messages, textTruncated: Array(repeating: false, count: messages.count),
                textBytes: messages.map { $0.text.utf8.count }, totalMessageCount: truncated ? nil : messages.count,
                nextFrom: nil, reasons: truncated ? [.readCeiling] : [], bytesRead: min(read.fileByteSize, limit), fileBytes: read.fileByteSize)
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}

import Foundation

public actor DeviceSyncTranscriptService {
    public typealias Loader = @Sendable (SessionSummary) async throws -> TranscriptWindow?

    private struct Target: Hashable, Sendable {
        let device: String
        let key: SyncTranscript.Key
    }

    private struct Publication {
        let active: Int64
        let bytes: Int
        var pinnedUntil: Int64 = 0
    }

    private let engine: DeviceSyncEngine
    private let homeDirectory: String
    private let byteBudget: Int
    private let clock: @Sendable () -> Date
    private let load: Loader
    private var attached = false
    private var working = false
    private var previousPreferences: DeviceSyncPreferences?
    private var lastValidatedRules: DeviceSyncPreferences.ProjectRules?
    private var bodyHeads: UInt64?
    private var expiryHour: Int64?
    private var bodyPeers: Set<String> = []
    private var requestHeads: UInt64?
    private var peerTraffic: [String: [SyncJSON]] = [:]
    private var bodies: [SyncTranscript.Key: Publication] = [:]
    private var requests: [Target: SyncTranscript.Request] = [:]
    private var queued: Set<Target> = []
    private var responseExpiry: [String: Int64] = [:]
    private var completed: [Target: (SyncTranscript.Response.Status, Int64)] = [:]
    private var prepushCursor: (generation: UInt64, offset: Int)?
    private var removedRequests: [String: Int64] = [:]

    public init(engine: DeviceSyncEngine, homeDirectory: String = RealHomeDirectory.path, byteBudget: Int = DeviceSyncTranscriptService.defaultByteBudget,
                clock: @escaping @Sendable () -> Date = Date.init, load: Loader? = nil) {
        self.engine = engine
        self.homeDirectory = homeDirectory
        self.byteBudget = max(0, byteBudget)
        self.clock = clock
        self.load = load ?? { summary in try await Self.localBody(summary, homeDirectory: homeDirectory) }
    }

    /// What one device may hold of conversation text for the others.
    public static let defaultByteBudget = 64 * 1024 * 1024

    public func hasPendingPublication() -> Bool {
        !queued.isEmpty || !removedRequests.isEmpty || (prepushCursor?.offset ?? -1) >= 0
    }

    public func detach() {
        attached = false
        previousPreferences = nil
        lastValidatedRules = nil
        bodyHeads = nil
        expiryHour = nil
        bodyPeers = []
        requestHeads = nil
        peerTraffic = [:]
        bodies = [:]
        requests = [:]
        queued = []
        responseExpiry = [:]
        completed = [:]
        prepushCursor = nil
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
        let timer = ContinuousClock()
        let deadline = timer.now.advanced(by: min(.seconds(20), max(.zero, waitUpTo)))
        var observedHead: UInt64?
        repeat {
            if Task.isCancelled { return .unavailable }
            let revision = await engine.collectionRevision(SyncTranscript.collection)
            if observedHead != revision || bodyHeads != revision {
                do {
                    try await indexBodies(peers: Set(peers.filter { !$0.isLocal && $0.state != .revoked }.map(\.id)))
                    if let body = try await engine.store.transcript(owner: target.device, key: target.key, now: now) {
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
                requests[target] = .init(key: target.key, device: target.device, now: now)
                queued.insert(target)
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
    public func synchronize(index: SessionIndexStore?, generation: UInt64, preferences: DeviceSyncPreferences) async throws {
        guard !working, let now = SyncQuota.seconds(clock()),
              await engine.collectionKey(SyncTranscript.collection) != nil else { return }
        guard !working else { return }
        working = true
        defer { working = false }
        let devices = await engine.devices()
        guard let local = devices.first(where: \.isLocal), local.state != .revoked else { return }
        let peers = Set(devices.filter { !$0.isLocal && $0.state != .revoked }.map(\.id))
        try await indexBodies(peers: peers)
        if expiryHour != now / 3600 {
            try await engine.store.expireTranscriptPayloads(before: now - SyncSession.retainedSeconds)
            expiryHour = now / 3600
        }
        if !attached { try await restore(local: local.id, now: now) }
        try Task.checkCancellation()

        let rules = DeviceSyncPreferences.ProjectRules(preferences.excludedDirectories, homeDirectory: homeDirectory)
        if !preferences.shareTranscripts {
            if !bodies.isEmpty {
                try await engine.submit(collection: SyncTranscript.collection, changes: [], reset: true)
                bodies = [:]
            }
            prepushCursor = nil
        } else {
            try await prune(index: index, rules: rules, now: now, rulesChanged: lastValidatedRules != rules)
            if index != nil { lastValidatedRules = rules }
        }
        if previousPreferences != preferences { prepushCursor = nil }
        previousPreferences = preferences

        try await refreshTraffic(peers: peers)
        try await reconcileRequests(local: local.id, now: now)
        try await answerRequests(local: local.id, index: index, rules: rules, sharing: preferences.shareTranscripts, now: now)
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

    private func restore(local: String, now: Int64) async throws {
        let bodyRows = try await engine.publishedRecords(collection: SyncTranscript.collection)
        for row in bodyRows {
            guard let key = SyncTranscript.key(row), let active = row["active_at"]?.number,
                  let size = try? row.encoded().count else { continue }
            bodies[key] = Publication(active: active, bytes: size)
        }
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
                removedRequests[request.identifier] = request.expires
                continue
            }
            let responses = (peerTraffic[target.device] ?? []).prefix(1_024).compactMap { SyncTranscript.Response($0, now: now) }
            guard let response = responses.first(where: {
                $0.recipient == local && $0.nonce == request.nonce && $0.expires == request.expires
            }) else { continue }
            if response.status == .available,
               try await engine.store.transcript(owner: target.device, key: target.key, now: now) == nil { continue }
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

    private func answerRequests(local: String, index: SessionIndexStore?, rules: DeviceSyncPreferences.ProjectRules,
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
                    let summary = try await index.summary(provider: request.key.provider, sessionID: request.key.id)
                    let available: Bool
                    if let summary {
                        available = try await publish(summary, rules: rules, now: now, requestedUntil: request.expires)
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
        var expired: Set<SyncTranscript.Key> = []
        for (key, body) in bodies {
            if body.active < now - SyncSession.retainedSeconds {
                expired.insert(key)
            } else if rulesChanged {
                if let index {
                    if let summary = try await index.summary(provider: key.provider, sessionID: key.id),
                       rules.allowsSession(summary, home: homeDirectory) { continue }
                    expired.insert(key)
                } else if rules.hasExclusions {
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
        let offset = prepushCursor?.generation == generation ? prepushCursor?.offset ?? 0 : 0
        guard offset >= 0, byteBudget > 0 else { return }
        let floor = Date(timeIntervalSince1970: Double(now - SyncSession.retainedSeconds))
        let page = try await index.summaryPage(since: floor, excludingProviderVariantPrefix: "auto-review:", offset: offset, limit: 8)
        for summary in page.summaries {
            try Task.checkCancellation()
            _ = try await publish(summary, rules: rules, now: now)
        }
        let end = offset + page.summaries.count
        prepushCursor = (generation, end < page.totalCount && end > offset ? end : -1)
    }

    private func publish(_ row: SessionSummary, rules: DeviceSyncPreferences.ProjectRules,
                         now: Int64, requestedUntil: Int64 = 0) async throws -> Bool {
        guard let id = SyncSession.sessionID(row.sessionID), rules.allowsSession(row, home: homeDirectory),
              let active = (row.lastActiveAt ?? row.createdAt).flatMap(SyncQuota.seconds),
              (now - SyncSession.retainedSeconds...now + 300).contains(active) else { return false }
        let key = SyncTranscript.Key(provider: row.provider, id: id)
        if let previous = bodies[key], previous.active >= active {
            bodies[key]?.pinnedUntil = max(previous.pinnedUntil, requestedUntil)
            return true
        }
        let used = bodies.values.reduce(0) { $0 + $1.bytes } - (bodies[key]?.bytes ?? 0)
        let availableForEviction = bodies.filter { $0.key != key && $0.value.pinnedUntil <= now }
            .sorted { ($0.value.active, $0.key.identifier) < ($1.value.active, $1.key.identifier) }
        if used >= byteBudget, requestedUntil == 0,
           availableForEviction.first.map({ $0.value.active >= active }) ?? true { return false }

        let window: TranscriptWindow?
        do { window = try await load(row) }
        catch is CancellationError { throw CancellationError() }
        catch { return false }
        guard let window else { return false }
        try Task.checkCancellation()
        let body = SyncTranscript.Body(key: key, active: active, window: window)
        let payload = body.wire
        let bytes = try payload.encoded().count
        guard bytes <= byteBudget, bytes <= SyncTranscript.maxPayloadBytes else { return false }
        var projected = used + bytes
        var evictions: Set<SyncTranscript.Key> = []
        for (candidate, old) in availableForEviction where projected > byteBudget {
            if requestedUntil == 0, old.active >= active { return false }
            evictions.insert(candidate)
            projected -= old.bytes
        }
        guard projected <= byteBudget else { return false }
        try await deleteBodies(evictions)
        try await engine.submit(collection: SyncTranscript.collection, changes: [.init(identifier: key.identifier, payload: payload)])
        bodies[key] = .init(active: active, bytes: bytes, pinnedUntil: requestedUntil)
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

    private static func localBody(_ summary: SessionSummary, homeDirectory: String) async throws -> TranscriptWindow? {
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
            let metadata = try SessionIndexingBounds.boundedRegistry(registry, scratchDirectory: scratch)
                .adapter(for: summary.provider)?.extractMetadata(fileURL: url)
            guard metadata?.sessionID == summary.sessionID else { return nil }
            let limit = TranscriptWindowRequest.findScanByteLimit
            if SessionParsing.fileSize(url) > limit {
                return try SessionIndexingBounds.readTranscriptWindow(adapter: adapter, fileURL: url,
                    request: .init(limit: SyncTranscript.maxMessages, full: true),
                    byteCeiling: limit, scratchDirectory: scratch)
            }
            let read = try SessionIndexingBounds.readTranscript(adapter: adapter, fileURL: url,
                                                                headByteLimit: limit, scratchDirectory: scratch)
            let messages = read.document.messages
            let truncated = read.isHeadTruncated || read.document.truncated
            return TranscriptWindow(messages: messages, textTruncated: Array(repeating: false, count: messages.count),
                textBytes: messages.map { $0.text.utf8.count }, totalMessageCount: truncated ? nil : messages.count,
                nextFrom: nil, reasons: [], bytesRead: min(read.fileByteSize, limit), fileBytes: read.fileByteSize)
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}

import Foundation
import VibeBarCore

extension MCPController {
    private func syncSessionInputs() async -> (DeviceSyncSessionService, AppEnvironment, DeviceSyncOrigin)? {
        guard let environment, environment.deviceSync.canReadSyncedSessions,
              let service = environment.deviceSync.sessions else { return nil }
        let origins = await service.origins()
        guard environment.deviceSync.canReadSyncedSessions, let local = origins.values.first(where: { !$0.isRemote }) else {
            return nil
        }
        return (service, environment, local)
    }

    private func includesLocal(_ devices: UsageDeviceSelection, local: DeviceSyncOrigin?) -> Bool {
        switch devices {
        case .all, .local: return true
        case let .devices(ids): return ids.contains(UsageDeviceSelection.localIdentifier) || local.map { ids.contains($0.deviceID) } == true
        }
    }

    func searchSessions(query: String, filter: SessionQueryFilter, limit: Int) async throws -> MCPSessionSearchOutcome {
        guard let (service, environment, origin) = await syncSessionInputs() else {
            return includesLocal(filter.devices, local: nil)
                ? try await searchLocalSessions(query: query, filter: filter, limit: limit) : .init(hits: [])
        }
        let includeLocal = includesLocal(filter.devices, local: origin)
        let shared = environment.sessionIndex
        let generation = shared.refreshes?.state.generation ?? 0
        let local = includeLocal ? try await searchLocalSessions(query: query, filter: filter, limit: limit) : .init(hits: [])
        let remote = try await service.remoteRows(index: shared.store, generation: generation,
            query: query, filter: filter, devices: filter.devices)
        guard environment.deviceSync.canReadSyncedSessions else { return local }
        var merged = local
        if !remote.isEmpty {
            // Keep the order of native FTS results. Give matching remote
            // metadata an interleaved slot without inventing an FTS rank.
            var hits: [SessionSearchHit] = []
            for i in 0..<max(local.hits.count, min(remote.count, limit)) {
                if i < local.hits.count { hits.append(local.hits[i]) }
                if i < remote.count {
                    hits.append(.init(summary: remote[i].summary, snippet: nil, matchedSeq: nil))
                }
                if hits.count >= limit { break }
            }
            merged.hits = Array(hits.prefix(limit))
        }
        let sourceRows = Dictionary(remote.prefix(limit).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for hit in merged.hits {
            merged.synchronizedRows[hit.summary.id] = sourceRows[hit.summary.id]
                ?? .init(summary: hit.summary, source: origin, hasTranscript: true)
        }
        return merged
    }

    func listSessions(filter: SessionQueryFilter, offset: Int, limit: Int) async throws -> MCPSessionListing {
        guard let (service, environment, origin) = await syncSessionInputs() else {
            return includesLocal(filter.devices, local: nil)
                ? try await listLocalSessions(filter: filter, offset: offset, limit: limit)
                : .init(summaries: [], totalCount: 0, offset: offset, limit: limit, hasMore: false)
        }
        let includeLocal = includesLocal(filter.devices, local: origin)
        let shared = environment.sessionIndex
        let generation = shared.refreshes?.state.generation ?? 0
        let remote = try await service.remoteRows(index: shared.store, generation: generation,
            filter: filter, devices: filter.devices)
        if remote.isEmpty || !environment.deviceSync.canReadSyncedSessions {
            guard includeLocal else { return .init(summaries: [], totalCount: 0, offset: offset, limit: limit, hasMore: false) }
            var local = try await listLocalSessions(filter: filter, offset: offset, limit: limit)
            if environment.deviceSync.canReadSyncedSessions {
                local.synchronizedRows = Dictionary(local.summaries.map { row in
                    (row.id, .init(summary: row, source: origin, hasTranscript: true))
                }, uniquingKeysWith: { first, _ in first })
            }
            return local
        }
        return try await mergeSessionPages(filter: filter, origin: origin, includeLocal: includeLocal, remote: remote,
                                           offset: offset, limit: limit)
    }

    private func mergeSessionPages(filter: SessionQueryFilter, origin: DeviceSyncOrigin, includeLocal: Bool,
                                   remote: [DeviceSyncSessionRow], offset: Int, limit: Int) async throws -> MCPSessionListing {
        var remoteIndex = 0
        var localIndex = 0
        var localOffset = 0
        var localRows: [DeviceSyncSessionRow] = []
        var hasMoreLocal = includeLocal
        var localCount: Int? = includeLocal ? nil : 0
        var notice: String?
        var consumed = 0
        var output: [DeviceSyncSessionRow] = []
        while output.count <= limit {
            try Task.checkCancellation()
            if localIndex == localRows.count, hasMoreLocal {
                let page = try await listLocalSessions(filter: filter, offset: localOffset, limit: 500)
                localRows = page.summaries.map { .init(summary: $0, source: origin, hasTranscript: true) }
                localIndex = 0
                localOffset += localRows.count
                localCount = page.totalCount
                hasMoreLocal = page.hasMore && !localRows.isEmpty
                notice = page.notice
            }
            let lhs = localIndex < localRows.count ? localRows[localIndex] : nil
            let rhs = remoteIndex < remote.count ? remote[remoteIndex] : nil
            let row: DeviceSyncSessionRow
            if let lhs, rhs.map({ DeviceSyncSessionService.recentFirst(lhs, $0) }) ?? true {
                row = lhs
                localIndex += 1
            } else if let rhs {
                row = rhs
                remoteIndex += 1
            } else { break }
            if consumed >= offset { output.append(row) }
            consumed += 1
        }
        guard environment?.deviceSync.canReadSyncedSessions == true else {
            return includeLocal ? try await listLocalSessions(filter: filter, offset: offset, limit: limit)
                : .init(summaries: [], totalCount: 0, offset: offset, limit: limit, hasMore: false)
        }
        let page = output.prefix(limit)
        return .init(summaries: page.map(\.summary), totalCount: localCount.map { $0 + remote.count }, offset: offset,
                     limit: limit, hasMore: output.count > limit || (notice != nil && localCount == nil), notice: notice,
                     synchronizedRows: Dictionary(page.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))
    }
}

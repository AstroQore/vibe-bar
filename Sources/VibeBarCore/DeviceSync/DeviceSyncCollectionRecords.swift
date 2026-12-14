import Foundation

extension SyncStore {
    func visibleHeads(collection: String) throws -> [String: Data] {
        let rows = try db().all("""
            SELECT owner,visible FROM streams WHERE collection=? AND visible IS NOT NULL
            """, [.text(collection)])
        return Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            guard let owner = row[0].text, let head = row[1].bytes else { return nil }
            return (owner, head)
        })
    }

    func writerRecords(collection: String, owner: String) throws -> [SyncRecord] {
        try db().all("""
            SELECT body FROM records WHERE phase=? AND collection=? AND owner=?
            """, [.int(Phase.writer.rawValue), .text(collection), .text(owner)]).compactMap {
            guard let bytes = $0[0].bytes else { return nil }
            return try SyncRecord(SyncJSON.parse(bytes))
        }
    }
    func transcriptPublications(owner: String, identity: SyncIdentity) throws -> [SyncTranscript.Key: DeviceSyncTranscriptService.Publication] {
        var publications: [SyncTranscript.Key: DeviceSyncTranscriptService.Publication] = [:]
        try db().rows("""
            SELECT body FROM records WHERE phase=? AND collection=? AND owner=?
            """, [.int(Phase.writer.rawValue), .text(SyncTranscript.collection), .text(owner)]) { row in
            try Task.checkCancellation()
            try autoreleasepool {
                guard let bytes = row[0].bytes,
                      let payload = try identity.decrypt(SyncRecord(SyncJSON.parse(bytes))),
                      let key = SyncTranscript.key(payload), let active = payload["active_at"]?.number,
                      let excerpt = try DeviceSyncTranscriptPreparation.Excerpt(payload) else { return }
                publications[key] = .init(active: active, bytes: excerpt.bytes, digest: excerpt.digest)
            }
        }
        return publications
    }

}

extension DeviceSyncEngine {
    func collectionKey(_ collection: String) -> Data? {
        guard let current = context, current.configuration.phase == .member,
              current.pin?.latest?.devices[current.device]?.reads(collection) == true else { return nil }
        return current.identity.keys[.generation(collection, 1)]
    }

    func transcriptPublications() async throws -> [SyncTranscript.Key: DeviceSyncTranscriptService.Publication] {
        try await exclusive {
            try await flush(SyncTranscript.collection)
            let current = try await member(writing: true)
            return try await store.transcriptPublications(owner: current.device, identity: current.identity)
        }
    }

    func publishedRecords(collection: String) async throws -> [SyncJSON] {
        try await exclusive {
            try await flush(collection)
            let current = try await member(writing: true)
            let records = try await store.writerRecords(collection: collection, owner: current.device)
            return try records.compactMap { try current.identity.decrypt($0) }
        }
    }
}

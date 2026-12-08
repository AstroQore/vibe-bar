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
}

extension DeviceSyncEngine {
    func collectionKey(_ collection: String) -> Data? {
        guard let current = context, current.configuration.phase == .member,
              current.pin?.latest?.devices[current.device]?.reads(collection) == true else { return nil }
        return current.identity.keys[.generation(collection, 1)]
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

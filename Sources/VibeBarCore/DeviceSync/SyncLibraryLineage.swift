import Foundation

/// Edges come from content-verified versions we have actually observed.
/// Repeated values can have more than one parent. A cycle never proves that
/// either side is ahead, and ambiguous merge bases require a decision.
struct SyncLibraryLineage: Codable, Equatable, Sendable {
    static let limit = 96

    private(set) var versions: [SyncLibraryVersion] = []

    mutating func observe(_ version: SyncLibraryVersion) {
        guard !versions.contains(version) else { return }
        versions.append(version)
        if versions.count > Self.limit { versions.removeFirst() }
    }

    func ancestors(of hash: String) -> [String: Int] {
        let edges = Dictionary(grouping: versions, by: \.hash)
        var distances = [hash: 0]
        var queue = [hash]
        var cursor = 0
        while cursor < queue.count {
            let current = queue[cursor]
            cursor += 1
            for parent in (edges[current] ?? []).compactMap(\.base) where distances[parent] == nil {
                distances[parent] = distances[current, default: 0] + 1
                queue.append(parent)
            }
        }
        return distances
    }

    func relation(local: String?, remote: String?) -> DeviceSyncLibraryRelation {
        guard let local else { return remote == nil ? .same : .remoteOnly }
        guard let remote else { return .localOnly }
        guard local != remote else { return .same }
        switch (ancestors(of: remote)[local] != nil, ancestors(of: local)[remote] != nil) {
        case (true, false): return .remoteAhead
        case (false, true): return .localAhead
        default: return .conflict
        }
    }

    func leaders(_ hashes: Set<String>) -> Set<String> {
        hashes.filter { candidate in
            !hashes.contains { $0 != candidate && relation(local: candidate, remote: $0) == .remoteAhead }
        }
    }

    func commonBase(local: String, remote: String) -> String? {
        let shared = Set(ancestors(of: local).keys).intersection(ancestors(of: remote).keys)
        let candidates = leaders(shared)
        return candidates.count == 1 ? candidates.first : nil
    }

    func prefersRemoteSetting(local: String, remote: String) -> Bool {
        guard let base = commonBase(local: local, remote: remote),
              let ours = ancestors(of: local)[base], let theirs = ancestors(of: remote)[base] else { return false }
        return theirs > ours
    }
}

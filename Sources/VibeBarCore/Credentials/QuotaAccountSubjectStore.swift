import Foundation

/// The vault side of a binding. The cache independently records which raw
/// reading it holds, so either side can fail to persist without granting trust.
struct QuotaAccountSubject: Codable, Equatable, Sendable {
    var version = 1
    let email: String
    let subjectID: UUID

    static func normalizedEmail(_ value: String?) -> String? {
        guard let email = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              email.contains("@") else { return nil }
        return email
    }

}

struct QuotaAccountReadingState: Codable, Equatable, Sendable {
    var subjectID: UUID?
    var boundReadingID: UUID?
    var latestReadingID: UUID?
    var vaultUnavailableReadingID: UUID?
    var requiresLoginEvidenceBinding: Bool?
    var pendingDeletion: Bool?
    var intervals: [ClosedRange<Date>] = []
    // Present only for the first subject, until the writer checks its old lanes.
    var migrationSample: Date?
    var migrationDecided = false
    var legacyBoundary: Date?

    mutating func prune(retentionDays: Int, now: Date) {
        if !CostDataSettings.isUnlimitedRetention(retentionDays) {
            let cutoff = now.addingTimeInterval(-TimeInterval(retentionDays) * 86_400)
            intervals = intervals.compactMap { range in
                guard range.upperBound >= cutoff else { return nil }
                return max(range.lowerBound, cutoff)...range.upperBound
            }
        }
        intervals = Array(intervals.suffix(64))

    }
}

/// Dedicated serial I/O keeps load, write and delete ordered without any
/// Keychain calls on the main actor. QuotaService holds the live bindings.
struct QuotaAccountSubjectStore: Sendable {
    static let service = "com.astroqore.VibeBar.quota-account-subject"
    private let queue = DispatchQueue(label: service, qos: .utility)

    let read: @Sendable () throws -> [VibeBarCredentialVault.Entry]
    let write: @Sendable (String, Data) throws -> Void
    let delete: @Sendable (String) throws -> Void

    static let vault = Self(
        read: { try VibeBarCredentialVault.entries(service: service) },
        write: { try VibeBarCredentialVault.writeData(service: service, account: $0, data: $1) },
        delete: { try VibeBarCredentialVault.delete(service: service, account: $0) }
    )

    func load(accounts: Set<String>, deletionKeys: Set<String> = []) async -> [String: QuotaAccountSubject]? {
        guard !accounts.isEmpty || !deletionKeys.isEmpty else { return [:] }
        return await withCheckedContinuation { continuation in
            queue.async {
                guard let entries = try? read() else { continuation.resume(returning: nil); return }
                let decoder = JSONDecoder()
                var subjects: [String: QuotaAccountSubject] = [:]
                for entry in entries where accounts.contains(entry.account)
                    || deletionKeys.contains(QuotaAccountReadingStore.key(entry.account)) {
                    guard let subject = try? decoder.decode(QuotaAccountSubject.self, from: entry.data),
                          subject.version == 1, QuotaAccountSubject.normalizedEmail(subject.email) == subject.email
                    else { continue }
                    subjects[entry.account] = subject
                }
                continuation.resume(returning: subjects)
            }
        }
    }

    func save(_ subject: QuotaAccountSubject?, for id: String) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                do {
                    if let subject {
                        try write(id, JSONEncoder().encode(subject))
                    } else {
                        try delete(id)
                    }
                    continuation.resume(returning: true)
                } catch KeychainStore.KeychainError.itemNotFound where subject == nil {
                    continuation.resume(returning: true)
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
    }
}

/// Only opaque account keys and sampling state are written to the ordinary store.
actor QuotaAccountReadingStore {
    typealias States = [String: QuotaAccountReadingState]
    private let paths: VibeBarLocalStore.QuotaPaths
    private let write: @Sendable (States, URL, URL) throws -> Void
    private enum WriteError: Error { case unreadableState }

    init(paths: VibeBarLocalStore.QuotaPaths,
         write: @escaping @Sendable (States, URL, URL) throws -> Void) {
        self.paths = paths
        self.write = write
    }

    private func load() -> StateFileRead<States> {
        do {
            return .loaded(try VibeBarLocalStore.readJSON(States.self, from: paths.quotaAccountReadingStateURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .missing
        } catch {
            return .unreadable
        }
    }

    /// Nil means the file exists but its contents could not be established.
    func snapshot() -> States? {
        let state = load()
        guard !state.isUnreadable else { return nil }
        return state.value ?? [:]
    }

    func save(_ state: QuotaAccountReadingState, for key: String) throws {
        guard var next = snapshot() else { throw WriteError.unreadableState }
        next[key] = state
        try write(next, paths.quotaAccountReadingStateURL, paths.base)
    }

    nonisolated static func key(_ accountID: String) -> String {
        PrivacyPreservingHash.fileComponent(prefix: "quota-subject-v1", rawValue: accountID)
    }
}

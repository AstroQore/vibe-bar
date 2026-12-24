import Foundation

/// The vault side of a binding. The cache independently records which raw
/// reading it holds, so either side can fail to persist without granting trust.
struct QuotaAccountSubject: Codable, Equatable, Sendable {
    var version = 1
    let email: String
    let readingID: UUID
    var latestReadingID: UUID
    var intervals: [ClosedRange<Date>]

    static func normalizedEmail(_ value: String?) -> String? {
        guard let email = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              email.contains("@") else { return nil }
        return email
    }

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

    func load() async -> [String: QuotaAccountSubject] {
        await withCheckedContinuation { continuation in
            queue.async {
                let entries = (try? read()) ?? []
                let decoder = JSONDecoder()
                var subjects: [String: QuotaAccountSubject] = [:]
                for entry in entries {
                    guard let subject = try? decoder.decode(QuotaAccountSubject.self, from: entry.data),
                          subject.version == 1, QuotaAccountSubject.normalizedEmail(subject.email) == subject.email,
                          subject.intervals.count <= 64 else { continue }
                    subjects[entry.account] = subject
                }
                continuation.resume(returning: subjects)
            }
        }
    }

    func save(_ subject: QuotaAccountSubject?, for id: String) {
        queue.async {
            if let subject {
                guard let data = try? JSONEncoder().encode(subject) else { return }
                try? write(id, data)
            } else {
                try? delete(id)
            }
        }
    }

    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }
}

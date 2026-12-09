import Darwin
import Foundation

/// One local preparation of a redacted wire body. Only a few encoded bodies
/// stay in memory. The writer store holds bodies that have been published.
struct DeviceSyncTranscriptPreparation {
    struct Revision: Equatable {
        let path: String
        let file: FileStamp?
        let transcriptFile: FileStamp?
        let indexedSize: Int64
        let indexedActivity: Date?
        let indexFallback: UInt64

        init(_ row: SessionSummary, generation: UInt64) {
            path = row.sourcePath
            file = FileStamp(path)
            transcriptFile = Self.separateLog(for: row).flatMap { FileStamp($0.path) }
            // Summary details are the fallback for non-file locators.
            // A metadata-only index update cannot invalidate a real log.
            indexedSize = file == nil ? row.sizeBytes : 0
            indexedActivity = file == nil ? row.lastActiveAt ?? row.createdAt : nil
            indexFallback = file == nil ? generation : 0
        }

        static func separateLog(for row: SessionSummary) -> URL? {
            guard row.provider == .grok else { return nil }
            return URL(fileURLWithPath: row.sourcePath).deletingLastPathComponent().appendingPathComponent("chat_history.jsonl")
        }
    }

    struct FileStamp: Equatable {
        let device: Int32
        let inode: UInt64
        let bytes: Int64
        let seconds: Int
        let nanos: Int
        let changedSeconds: Int
        let changedNanos: Int

        init?(_ path: String) {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            device = info.st_dev
            inode = info.st_ino
            bytes = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
        }
    }

    struct Excerpt {
        let wire: SyncJSON
        let bytes: Int
        let digest: String

        init?(_ wire: SyncJSON) throws {
            let bytes = try wire.encoded()
            guard bytes.count <= SyncTranscript.maxPayloadBytes else { return nil }
            self.wire = wire
            self.bytes = bytes.count
            digest = SyncLibraryArchive.digest(bytes)
        }
    }

    struct Check {
        let revision: Revision
        let active: Int64
        let digest: String?
    }

    static let maximumTracked = 32_768
    static let maximumPrepared = 6
    var checked: [SyncTranscript.Key: Check] = [:]
    private var prepared: [(SyncTranscript.Key, Revision, Excerpt)] = []

    mutating func remember(_ excerpt: Excerpt, for key: SyncTranscript.Key, revision: Revision) {
        prepared.removeAll { $0.0 == key }
        prepared.append((key, revision, excerpt))
        if prepared.count > Self.maximumPrepared { prepared.removeFirst() }
    }

    func excerpt(for key: SyncTranscript.Key, revision: Revision) -> Excerpt? {
        prepared.first { $0.0 == key && $0.1 == revision }?.2
    }

    func canTrack(_ key: SyncTranscript.Key) -> Bool {
        checked[key] != nil || checked.count < Self.maximumTracked
    }

    mutating func record(_ check: Check, for key: SyncTranscript.Key) {
        guard canTrack(key) else { return }
        checked[key] = check
    }

    mutating func expire(before floor: Int64) {
        checked = checked.filter { $0.value.active >= floor }
    }
}

import Darwin
import Foundation

/// The only schema crossing the hook boundary. Never serialize the original object.
struct GrokDesktopTurn: Codable {
    let input_tokens, output_tokens, cache_read_tokens, cache_write_tokens: Int
    var model, model_id: String?
    let cursor_version: String

    private static func safeModel(_ value: String?) -> String? {
        guard let value, (1...96).contains(value.utf8.count),
              value.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._:-]*\z"#, options: .regularExpression) != nil
        else { return nil }
        return value
    }

    var sanitized: Self {
        var copy = self
        copy.model = Self.safeModel(model)
        copy.model_id = Self.safeModel(model_id)
        return copy
    }

    static func source(_ session: String, _ generation: String) -> String {
        PrivacyPreservingHash.fileComponent(prefix: "grok-desktop-v1", rawValue: session + "\0" + generation)
    }

    var source: String { Self.source(conversation_id, generation_id) }
    let conversation_id, generation_id, status, hook_event_name: String
    let loop_count: Int?

    var valid: Bool {
        func identifier(_ s: String) -> Bool {
            (1...160).contains(s.utf8.count) && s.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || [45, 46, 95, 58].contains($0)
            }
        }
        return cursor_version == "headless" && ![".", ".."].contains(conversation_id)
            && identifier(conversation_id) && identifier(generation_id)
            && hook_event_name == "stop"
            && status == "completed"
            && [input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, loop_count ?? 0]
                .allSatisfy { (0...1_000_000_000).contains($0) }
    }

    func event(at date: Date, inputIncludesCacheRead: Bool = true) -> CostUsageScanCache.ParsedEvent {
        // Writes follow the unified Grok parser. Keep reported cache counts
        // even if a future producer reports more cached tokens than input.
        let fresh = max(0, input_tokens - cache_write_tokens - (inputIncludesCacheRead ? cache_read_tokens : 0))
        let name = Self.safeModel(model_id) ?? Self.safeModel(model)
        return .init(date: date, model: name ?? "unknown", input: fresh, output: output_tokens,
                     cache: cache_read_tokens + cache_write_tokens, cacheCreation: cache_write_tokens,
                     sessionId: conversation_id, messageId: generation_id,
                     sourceKey: source,
                     harness: .grokBuild, requestStatus: .succeeded,
                     nativeIdentity: name.flatMap { UsageNativeIdentity("event-model", generation_id, $0) })
    }
}

public enum GrokDesktopHook {
    static let limit = 1024 * 1024
    static let file = "grok_desktop.jsonl"
    static let previous = file + ".1"

    struct Record: Codable {
        let date: Date
        let turn: GrokDesktopTurn
    }

    public static func run(home: String = RealHomeDirectory.path, input: Int32 = STDIN_FILENO,
                           output: Int32 = STDOUT_FILENO) -> Int32 {
        // A full pipe must not turn even an error reply into a hung hook.
        defer {
            let flags = fcntl(output, F_GETFL)
            if flags >= 0, fcntl(output, F_SETFL, flags | O_NONBLOCK) == 0 {
                _ = Darwin.write(output, "{}\n", 3)
                _ = fcntl(output, F_SETFL, flags)
            }
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + 200_000_000
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while bytes.count <= limit {
            var descriptor = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline, poll(&descriptor, 1, Int32((deadline - now) / 1_000_000)) > 0 else { return 0 }
            let count = Darwin.read(input, &buffer, buffer.count)
            if count == 0 { break }
            guard count > 0 else { return 0 }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        guard bytes.count <= limit,
              let turn = try? JSONDecoder().decode(GrokDesktopTurn.self, from: bytes), turn.valid else { return 0 }
        append(turn, home: home)
        return 0
    }

    private struct Consent: Decodable {
        let grokDesktopHookEnabled: Bool
        let costData: CostDataSettings
    }

    private static func allowed(_ directory: Int32) -> Bool {
        let data = readFile(directory, "settings.json", maximum: 8 * limit)
        guard let settings = try? JSONDecoder().decode(Consent.self, from: data) else { return false }
        return settings.grokDesktopHookEnabled && !settings.costData.privacyModeEnabled
    }

    private static func readFile(_ directory: Int32, _ name: String, maximum: Int = limit) -> Data {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return Data() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= maximum, info.st_size > 0 else { return Data() }
        var data = Data(count: Int(info.st_size))
        let n = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
        return n == data.count ? data : Data()
    }

    private static func locked(home: String, writer: Bool = false, _ body: (Int32) -> Void) {
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home)
        guard VibeBarLocalStore.allowsStoreAccess(base) else { return }
        let directory = open(base.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW)
        guard directory >= 0 else { return }
        defer { close(directory) }
        if writer && !allowed(directory) { return }
        let lock = openat(directory, file + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard lock >= 0 else { return }
        defer { close(lock) }
        if writer {
            let deadline = DispatchTime.now().uptimeNanoseconds + 600_000_000
            while flock(lock, LOCK_EX | LOCK_NB) != 0 {
                guard DispatchTime.now().uptimeNanoseconds < deadline else { return }
                usleep(2000)
            }
            // Privacy may have changed while waiting for a drain.
            guard allowed(directory) else { return }
        } else {
            guard flock(lock, LOCK_EX) == 0 else { return }
        }
        body(directory)
    }

    static func append(_ turn: GrokDesktopTurn, home: String, date: Date = Date()) {
        guard turn.valid, var line = try? JSONEncoder().encode(Record(date: date, turn: turn.sanitized)) else { return }
        line.append(10)
        locked(home: home, writer: true) { directory in
            let fd = openat(directory, file, O_CREAT | O_WRONLY | O_APPEND | O_NOFOLLOW | O_NONBLOCK, 0o600)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  fchmod(fd, 0o600) == 0 else { return }
            let written = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
            if written > 0 && written != line.count { _ = ftruncate(fd, info.st_size) }
        }
    }

    struct Segment {
        let name: String
        let bytes: Data
    }

    // Snapshot both names together. Decode and commit outside the producer lock.
    static func pending(home: String) -> [Segment] {
        var result: [Segment] = []
        locked(home: home) { directory in
            for name in [previous, file] {
                let bytes = readFile(directory, name, maximum: Int.max)
                if !bytes.isEmpty { result.append(.init(name: name, bytes: bytes)) }
            }
        }
        return result
    }

    // A concurrent append leaves the entire segment for idempotent replay.
    static func acknowledge(_ segments: [Segment], home: String) {
        locked(home: home) { directory in
            for segment in segments where readFile(directory, segment.name, maximum: segment.bytes.count) == segment.bytes {
                unlinkat(directory, segment.name, 0)
            }
        }
    }

    static func erase(home: String) {
        locked(home: home) { directory in
            for name in [previous, file] { unlinkat(directory, name, 0) }
        }
    }

    static func records(_ segments: [Segment]) -> [Record] {
        var latest: [String: Record] = [:]
        let decoder = JSONDecoder()
        for segment in segments {
            for line in segment.bytes.split(separator: 10) {
                guard let row = try? decoder.decode(Record.self, from: Data(line)), row.turn.valid else { continue }
                // Follow-up stops replace counts, never sum them. Check whether
                // loop_count reports cumulative usage with a controlled live run.
                let key = row.turn.source
                latest[key] = Record(date: latest[key]?.date ?? row.date, turn: row.turn.sanitized)
            }
        }
        return Array(latest.values)
    }
}

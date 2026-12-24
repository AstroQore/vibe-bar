import Darwin
import Foundation

/// The only schema crossing the hook boundary. Never serialize the original object.
struct GrokDesktopTurn: Codable {
    let input_tokens, output_tokens, cache_read_tokens, cache_write_tokens: Int
    let model, model_id: String?
    let conversation_id, generation_id, status, hook_event_name: String
    let loop_count: Int?

    var valid: Bool {
        func identifier(_ s: String) -> Bool {
            (1...160).contains(s.utf8.count) && s.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || [45, 46, 95, 58].contains($0)
            }
        }
        return identifier(conversation_id) && identifier(generation_id)
            && ["afterAgentResponse", "stop"].contains(hook_event_name)
            && status == "completed"
            && [input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, loop_count ?? 0]
                .allSatisfy { (0...1_000_000_000).contains($0) }
            && [model, model_id].compactMap { $0 }.allSatisfy { $0.utf8.count <= 200 && !$0.contains("\n") }
            && !(model_id ?? model ?? "").isEmpty
    }

    func event(at date: Date, inputIncludesCacheRead: Bool = true) -> CostUsageScanCache.ParsedEvent {
        // Writes follow the unified Grok parser. Keep reported cache counts
        // even if a future producer reports more cached tokens than input.
        let fresh = max(0, input_tokens - cache_write_tokens - (inputIncludesCacheRead ? cache_read_tokens : 0))
        return .init(date: date, model: model_id ?? model ?? "", input: fresh, output: output_tokens,
                     cache: cache_read_tokens + cache_write_tokens, cacheCreation: cache_write_tokens,
                     sessionId: conversation_id, messageId: generation_id,
                     sourceKey: PrivacyPreservingHash.fileComponent(prefix: "grok-desktop-v1", rawValue: generation_id),
                     harness: .grokBuild, requestStatus: .succeeded,
                     nativeIdentity: UsageNativeIdentity("desktop-generation", generation_id))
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
        defer { _ = Darwin.write(output, "{}\n", 3) }
        let deadline = DispatchTime.now().uptimeNanoseconds + 100_000_000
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
        struct Consent: Decodable { let grokDesktopHookEnabled: Bool }
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home)
        guard bytes.count <= limit, VibeBarLocalStore.allowsStoreAccess(base),
              let turn = try? JSONDecoder().decode(GrokDesktopTurn.self, from: bytes), turn.valid else { return 0 }
        let directory = open(base.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW)
        guard directory >= 0 else { return 0 }
        defer { close(directory) }
        let data = readFile(directory, "settings.json", maximum: 8 * limit)
        guard (try? JSONDecoder().decode(Consent.self, from: data))?.grokDesktopHookEnabled == true else { return 0 }
        append(turn, home: home)
        return 0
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

    static func append(_ turn: GrokDesktopTurn, home: String, capacity: Int = limit) {
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home)
        guard turn.valid, VibeBarLocalStore.allowsStoreAccess(base),
              var line = try? JSONEncoder().encode(Record(date: Date(), turn: turn)) else { return }
        line.append(10)
        guard line.count <= capacity else { return }
        let directory = open(base.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW)
        guard directory >= 0 else { return }
        defer { close(directory) }
        // Stable across rename. Never wait indefinitely for a concurrent hook.
        let lock = openat(directory, file + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard lock >= 0 else { return }
        defer { close(lock) }
        for attempt in 0...10 {
            if flock(lock, LOCK_EX | LOCK_NB) == 0 { break }
            guard attempt < 10 else { return }
            usleep(1000)
        }
        let active = readFile(directory, file)
        // IDs are ASCII without JSON escapes. Search encoded bytes instead of
        // decoding thousands of prior turns on the producer's critical path.
        let needle = Data("\"generation_id\":\"\(turn.generation_id)\"".utf8)
        guard active.range(of: needle) == nil, readFile(directory, previous).range(of: needle) == nil else { return }
        if active.count + line.count > capacity {
            guard renameat(directory, file, directory, previous) == 0 else { return }
        }
        let fd = openat(directory, file, O_CREAT | O_WRONLY | O_APPEND | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size + Int64(line.count) <= capacity, fchmod(fd, 0o600) == 0 else { return }
        let written = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
        if written > 0 && written != line.count { _ = ftruncate(fd, info.st_size) }
    }

    static func records(home: String) -> [Record] {
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home)
        guard VibeBarLocalStore.allowsStoreAccess(base) else { return [] }
        let directory = open(base.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW)
        guard directory >= 0 else { return [] }
        defer { close(directory) }
        let decoder = JSONDecoder()
        var seen = Set<String>()
        return [previous, file].flatMap { name in
            readFile(directory, name).split(separator: 10).compactMap { line -> Record? in
                guard let row = try? decoder.decode(Record.self, from: Data(line)), row.turn.valid,
                      seen.insert(row.turn.generation_id).inserted else { return nil }
                return row
            }
        }
    }
}

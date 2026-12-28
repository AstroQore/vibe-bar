import Darwin
import Foundation

/// Exact UTF-8 model totals. Compact equal keys before spilling, then merge
/// binary runs with one lookahead per level. The store-local mode-0600
/// file is unlinked immediately after creation, before writing any data.
final class LegacyModelMerge {
    struct Item: Codable {
        let day: String
        let model: String
        var tokens: Int64
        var micros: Int64
        var key: Data { Data((day + "\0" + model).utf8) }

        mutating func add(_ other: Item) throws {
            guard let t = UsageProjectionContext.checked(tokens, other.tokens),
                  let m = UsageProjectionContext.checked(micros, other.micros) else {
                throw UsageProjectionFailure.amountOverflow(day)
            }
            tokens = t
            micros = m
        }
    }

    private final class Run {
        let file: UnsafeMutablePointer<FILE>
        init(directory: URL) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            var path = directory.appendingPathComponent("usage-merge-XXXXXX").path.utf8CString
            let fd = path.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            guard path.withUnsafeBufferPointer({ unlink($0.baseAddress!) }) == 0,
                  fchmod(fd, 0o600) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                  let handle = fdopen(fd, "w+b") else {
                close(fd)
                throw CocoaError(.fileWriteUnknown)
            }
            file = handle
        }
        deinit { fclose(file) }
        func append(_ row: Item) throws {
            let data = try JSONEncoder().encode(row)
            var length = UInt32(data.count)
            guard fwrite(&length, 4, 1, file) == 1,
                  data.withUnsafeBytes({ fwrite($0.baseAddress, 1, $0.count, file) }) == data.count
            else { throw CocoaError(.fileWriteUnknown) }
        }
        func start() throws {
            guard fflush(file) == 0, fseek(file, 0, SEEK_SET) == 0 else { throw CocoaError(.fileReadUnknown) }
        }
        func next() throws -> Item? {
            try Task.checkCancellation()
            var length: UInt32 = 0
            let n = fread(&length, 1, 4, file)
            if n == 0 && feof(file) != 0 { return nil }
            guard n == 4, length <= 1048576 else { throw CocoaError(.fileReadCorruptFile) }
            var data = Data(count: Int(length))
            guard data.withUnsafeMutableBytes({ fread($0.baseAddress, 1, $0.count, file) }) == Int(length)
            else { throw CocoaError(.fileReadUnknown) }
            return try JSONDecoder().decode(Item.self, from: data)
        }
    }

    #if DEBUG
    var privateUnlinkedRuns: Bool {
        !levels.isEmpty && levels.values.allSatisfy { run in
            var info = stat()
            return fstat(fileno(run.file), &info) == 0 && info.st_nlink == 0 && (info.st_mode & 0o777) == 0o600
        }
    }
    #endif

    private var rows: [Data: Item] = [:]
    private var levels: [Int: Run] = [:]
    private var bytes = 0
    private let limit: Int
    private let directory: URL
    init(limit: Int = 4096, directory: URL = VibeBarLocalStore.baseDirectory) {
        self.limit = limit
        self.directory = directory
    }

    func add(_ item: Item) throws {
        let key = item.key
        if rows[key] != nil { try rows[key]?.add(item); return }
        rows[key] = item
        bytes += key.count
        if rows.count >= limit || bytes >= 2_000_000 { try spill() }
    }

    private func merge(_ a: Run, _ b: Run) throws -> Run {
        try a.start()
        try b.start()
        let result = try Run(directory: directory)
        var x = try a.next(), y = try b.next()
        while x != nil || y != nil {
            if var left = x, let right = y, left.key == right.key {
                try left.add(right)
                try result.append(left)
                x = try a.next()
                y = try b.next()
            } else if let left = x, y.map({ left.key.lexicographicallyPrecedes($0.key) }) ?? true {
                try result.append(left)
                x = try a.next()
            } else if let right = y {
                try result.append(right)
                y = try b.next()
            }
        }
        return result
    }

    private func spill() throws {
        var run = try Run(directory: directory)
        for key in rows.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            try Task.checkCancellation()
            if let item = rows[key] { try run.append(item) }
        }
        rows.removeAll()
        bytes = 0
        var level = 0
        while let old = levels.removeValue(forKey: level) {
            run = try merge(old, run)
            level += 1
        }
        levels[level] = run
    }

    func finish(_ emit: (Item) -> Void) throws {
        if levels.isEmpty {
            for item in rows.values { emit(item) }
            return
        }
        if !rows.isEmpty { try spill() }
        guard var run = levels.popFirst()?.value else { return }
        while let next = levels.popFirst()?.value { run = try merge(run, next) }
        try run.start()
        while let item = try run.next() { emit(item) }
    }
}

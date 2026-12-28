import Darwin
import Foundation

/// Exact UTF-8 model totals. Compact equal keys before spilling, then merge
/// binary runs with one lookahead per level. tmpfile unlinks on close.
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
        init() throws {
            guard let handle = tmpfile() else { throw CocoaError(.fileWriteUnknown) }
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

    private var rows: [Data: Item] = [:]
    private var levels: [Int: Run] = [:]
    private var bytes = 0
    private let limit: Int
    init(limit: Int = 4096) { self.limit = limit }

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
        let result = try Run()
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
        var run = try Run()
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

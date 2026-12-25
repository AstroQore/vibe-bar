import Foundation

/// Reads the legacy top-level object and its "entries" object incrementally.
/// Foundation validates each JSON key, value and FileEntry with its original
/// Codable schema. Only the current entry and the small tool header are kept.
final class LegacyScanCacheJSON {
    struct Invalid: Error {}

    private let file: FileHandle
    private let decoder = JSONDecoder()
    private var buffer: [UInt8] = []
    private var offset = 0
    private let whiteSpace: Set<UInt8> = [9, 10, 13, 32]

    init(url: URL) throws {
        file = try FileHandle(forReadingFrom: url)
    }

    deinit { try? file.close() }

    func read(
        consume: (String, Data) throws -> Void
    ) throws -> CostUsageScanCache.Header {
        var metadata = Data([123]) // {
        var sawEntries = false
        try object { key, encodedKey in
            if key == "entries" {
                guard !sawEntries else { throw Invalid() }
                sawEntries = true
                try object { entryKey, _ in
                    let payload = try value(limit: 128 * 1024 * 1024)
                    try consume(entryKey, payload)
                }
            } else {
                if metadata.count > 1 { metadata.append(44) }
                metadata.append(encodedKey)
                metadata.append(58)
                metadata.append(try value(limit: 16 * 1024 * 1024))
                guard metadata.count <= 16 * 1024 * 1024 else { throw Invalid() }
            }
        }
        guard sawEntries, try nextToken() == nil else { throw Invalid() }
        metadata.append(125)
        return try decoder.decode(CostUsageScanCache.Header.self, from: metadata)
    }

    private func object(_ member: (String, Data) throws -> Void) throws {
        guard try nextToken() == 123 else { throw Invalid() } // {
        offset += 1
        if try nextToken() == 125 { offset += 1; return }
        while true {
            guard try nextToken() == 34 else { throw Invalid() } // "
            let encodedKey = try value(limit: 128 * 1024)
            let key = try decoder.decode(String.self, from: encodedKey)
            guard try nextToken() == 58 else { throw Invalid() } // :
            offset += 1
            try member(key, encodedKey)
            let separator = try nextToken()
            guard separator == 125 || separator == 44 else { throw Invalid() } // } or ,
            offset += 1
            if separator == 125 { return }
        }
    }

    private func value(limit: Int) throws -> Data {
        guard let first = try nextToken() else { throw Invalid() }
        let container = first == 123 || first == 91 // { or [
        let string = first == 34
        var nesting = 0
        var quoted = false
        var escaped = false
        var result = Data()
        while try peek() != nil {
            let start = offset
            while offset < buffer.count {
                let byte = buffer[offset]
                if !container && !string && (whiteSpace.contains(byte) || byte == 44 || byte == 125) {
                    result.append(contentsOf: buffer[start..<offset])
                    return result
                }
                offset += 1
                if escaped {
                    escaped = false
                } else if quoted {
                    if byte == 92 { escaped = true }
                    if byte == 34 { quoted = false }
                } else {
                    if byte == 34 { quoted = true }
                    if byte == 123 || byte == 91 { nesting += 1 }
                    if byte == 125 || byte == 93 { nesting -= 1 }
                }
                if (container && nesting == 0) || (string && !quoted) {
                    result.append(contentsOf: buffer[start..<offset])
                    guard result.count <= limit else { throw Invalid() }
                    return result
                }
            }
            result.append(contentsOf: buffer[start..<offset])
            guard result.count <= limit else { throw Invalid() }
        }
        throw Invalid()
    }

    private func nextToken() throws -> UInt8? {
        while let byte = try peek() {
            if !whiteSpace.contains(byte) { return byte }
            offset += 1
        }
        return nil
    }

    private func peek() throws -> UInt8? {
        if offset == buffer.count {
            buffer = try autoreleasepool {
                Array(try file.read(upToCount: 64 * 1024) ?? Data())
            }
            offset = 0
        }
        return buffer.isEmpty ? nil : buffer[offset]
    }
}

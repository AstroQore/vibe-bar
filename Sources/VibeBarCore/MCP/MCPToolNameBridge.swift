import Darwin
import Foundation

/// Tags a strict client's requests with the tool-name spelling it needs.
///
/// Fed the client → server direction of one `--mcp-stdio` bridge, one framed
/// line at a time. For a dotted client every other line passes through byte
/// for byte except tools/call, which gains the bridge's session ID and,
/// if known, its client name. A strict client's requests keep their existing
/// vibebar/toolNames stamp.
/// Lines that are not JSON-RPC requests are forwarded untouched, so the
/// server's own errors still reach the client exactly as before.
public struct MCPToolNameTagger: Sendable {
    public private(set) var style: MCPToolNameStyle?
    /// This bridge's own client, from its `initialize`. Every `tools/call`
    /// carries it as `params._meta["vibebar/client"]`, because the socket
    /// server sees all connections' lines without knowing which one a line
    /// came from — a memory note's `author` needs to know.
    public private(set) var clientName: String?
    private let sessionID = UUID().uuidString

    /// `forced` comes from `--tool-names`; `nil` decides from `initialize`.
    public init(forced: MCPToolNameStyle? = nil) {
        self.style = forced
    }

    private static let initializeMarker = Data("\"initialize\"".utf8)

    /// One line without its newline in, the line to forward out.
    public mutating func process(line: Data) -> Data {
        if clientName == nil, line.range(of: Self.initializeMarker) != nil,
           let request = Self.decodeObject(line), request["method"]?.stringValue == "initialize" {
            let name = request["params"]?["clientInfo"]?["name"]?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            clientName = (name?.isEmpty ?? true) ? nil : name.map { String($0.prefix(80)) }
            if style == nil { style = MCPToolNaming.style(clientName: clientName) ?? .dotted }
        }
        if style != .underscore {
            // Every other line of an ordinary client passes byte for byte.
            guard line.range(of: Self.toolCallMarker) != nil
                || line.range(of: Self.escapedToolCallMarker) != nil
                || line.range(of: Self.unicodeEscapeMarker) != nil else { return line }
            return tagged(line, style: nil) ?? line
        }
        return tagged(line, style: .underscore) ?? line
    }

    private static let toolCallMarker = Data("\"tools/call\"".utf8)
    /// The same method from a serializer that escapes slashes (`tools\/call`).
    private static let escapedToolCallMarker = Data("\"tools\\/call\"".utf8)
    private static let unicodeEscapeMarker = Data("\\u".utf8)
    /// The `_meta` key carrying the bridge's client name on a `tools/call`.
    public static let clientMetaKey = "vibebar/client"
    static let sessionMetaKey = "vibebar/session"

    private static func decodeObject(_ line: Data) -> MCPJSON? {
        guard let value = try? JSONDecoder().decode(MCPJSON.self, from: line), value.objectValue != nil else {
            return nil
        }
        return value
    }

    private func tagged(_ line: Data, style: MCPToolNameStyle?) -> Data? {
        guard var fields = Self.decodeObject(line)?.objectValue,
              let method = fields["method"]?.stringValue,
              fields["id"] != nil,
              style != nil || method == "tools/call"
        else { return nil }
        var params = fields["params"]?.objectValue ?? [:]
        if fields["params"] != nil, fields["params"]?.objectValue == nil { return nil }
        let rawMeta = params["_meta"]
        if let rawMeta, !rawMeta.isNull, rawMeta.objectValue == nil { return nil }
        var meta = rawMeta?.objectValue ?? [:]
        if let style { meta[MCPToolNaming.metaKey] = .string(style.rawValue) }
        if method == "tools/call" {
            meta[Self.sessionMetaKey] = .string(sessionID)
            if let clientName { meta[Self.clientMetaKey] = .string(clientName) }
        }
        params["_meta"] = .object(meta)
        fields["params"] = .object(params)
        return try? MCPJSON.object(fields).serialized()
    }
}

/// `--mcp-stdio` with the tool-name tagger in front of the package's bridge.
///
/// The package's `MCPStdioBridge` stays the transport — connecting, the
/// "not running" message, the connection-limit frame and the server → client
/// pump are all its own. This only interposes a pipe on the client → server
/// side, where one tagger sees initialize and keeps the same session ID
/// until the bridge process exits.
public enum MCPToolNameBridge {
    public static func run(
        arguments: [String] = CommandLine.arguments,
        socketPath path: String,
        input: Int32 = STDIN_FILENO,
        output: Int32 = STDOUT_FILENO,
        standardError: FileHandle = .standardError
    ) -> Int32 {
        var forced: MCPToolNameStyle?
        do {
            forced = try MCPToolNaming.style(arguments: arguments)
        } catch {
            standardError.write(Data("\(error)\n".utf8))
        }
        // Even a forced-dotted bridge interposes the tagger: it still stamps
        // each tool call with session metadata and the client's name.
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else {
            return MCPStdioBridge.run(socketPath: path, input: input, output: output, standardError: standardError)
        }
        let readEnd = fds[0]
        let writeEnd = fds[1]
        // A pipe has no SO_NOSIGPIPE; `main.swift` ignores SIGPIPE for the
        // whole process before this runs, so a vanished reader is an EPIPE
        // on the write, which ends the tag loop.

        let tagger = Thread {
            tag(from: input, to: writeEnd, forced: forced)
            close(writeEnd)
        }
        tagger.name = "com.astroqore.VibeBar.mcp.tool-names"
        tagger.start()

        // `readEnd` stays open: the package's stdin thread may still be
        // parked on it when this returns, and the process exits right after.
        return MCPStdioBridge.run(socketPath: path, input: readEnd, output: output, standardError: standardError)
    }

    /// Split `source` into lines, tag each, write them on. A partial last
    /// line is forwarded as it is when the client closes.
    static func tag(from source: Int32, to destination: Int32, forced: MCPToolNameStyle?) {
        var tagger = MCPToolNameTagger(forced: forced)
        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(source, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            pending.append(contentsOf: chunk[0..<count])
            while let newline = pending.firstIndex(of: 0x0A) {
                var line = tagger.process(line: Data(pending[pending.startIndex..<newline]))
                pending.removeSubrange(pending.startIndex...newline)
                line.append(0x0A)
                guard writeAll(line, to: destination) else { return }
            }
        }
        if !pending.isEmpty { _ = writeAll(pending, to: destination) }
    }

    private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard var base = raw.baseAddress else { return true }
            var remaining = raw.count
            while remaining > 0 {
                let written = write(fd, base, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                remaining -= written
                base = base.advanced(by: written)
            }
            return true
        }
    }
}

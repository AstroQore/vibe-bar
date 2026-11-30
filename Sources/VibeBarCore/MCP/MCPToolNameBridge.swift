import Darwin
import Foundation

/// Tags a strict client's requests with the tool-name spelling it needs.
///
/// Fed the client → server direction of one `--mcp-stdio` bridge, one framed
/// line at a time. Until the spelling is known, a line is only parsed if it
/// could be `initialize`; once it is known to be dotted, every line passes
/// through byte for byte. Only for a strict client is each request decoded,
/// given `params._meta["vibebar/toolNames"] = "underscore"`, and re-encoded.
/// Lines that are not JSON-RPC requests are forwarded untouched, so the
/// server's own errors still reach the client exactly as before.
public struct MCPToolNameTagger: Sendable {
    public private(set) var style: MCPToolNameStyle?

    /// `forced` comes from `--tool-names`; `nil` decides from `initialize`.
    public init(forced: MCPToolNameStyle? = nil) {
        self.style = forced
    }

    private static let initializeMarker = Data("\"initialize\"".utf8)

    /// One line without its newline in, the line to forward out.
    public mutating func process(line: Data) -> Data {
        if style == .dotted { return line }
        if style == nil {
            guard line.range(of: Self.initializeMarker) != nil,
                  let request = Self.decodeObject(line),
                  request["method"]?.stringValue == "initialize"
            else { return line }
            let clientName = request["params"]?["clientInfo"]?["name"]?.stringValue
            style = MCPToolNaming.style(clientName: clientName) ?? .dotted
            if style == .dotted { return line }
        }
        return Self.tagged(line) ?? line
    }

    private static func decodeObject(_ line: Data) -> MCPJSON? {
        guard let value = try? JSONDecoder().decode(MCPJSON.self, from: line), value.objectValue != nil else {
            return nil
        }
        return value
    }

    private static func tagged(_ line: Data) -> Data? {
        guard var fields = decodeObject(line)?.objectValue,
              fields["method"]?.stringValue != nil,
              fields["id"] != nil
        else { return nil }
        var params = fields["params"]?.objectValue ?? [:]
        if fields["params"] != nil, fields["params"]?.objectValue == nil { return nil }
        var meta = params["_meta"]?.objectValue ?? [:]
        meta[MCPToolNaming.metaKey] = .string(MCPToolNameStyle.underscore.rawValue)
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
/// side, where `MCPToolNameTagger` can see `initialize`. A bridge forced to
/// `dotted` skips the pipe and is the plain byte pump it always was.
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
        if forced == .dotted {
            return MCPStdioBridge.run(socketPath: path, input: input, output: output, standardError: standardError)
        }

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

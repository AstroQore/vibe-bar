import Foundation

/// The harness a session is being converted *for*. Only the two directions
/// whose target format Vibe Bar can write so the target CLI resumes it.
public enum SessionConversionTarget: String, Sendable, Hashable, CaseIterable {
    case codex
    case claudeCode

    public var provider: SessionProvider {
        switch self {
        case .codex: .codex
        case .claudeCode: .claude
        }
    }

    /// The direction a session of `provider` can be converted, if any.
    /// Only plain Claude Code and Codex logs qualify; their siblings
    /// (Cowork, Grok, …) have no counterpart to convert into.
    public static func target(for provider: SessionProvider) -> SessionConversionTarget? {
        switch provider {
        case .claude: .codex
        case .codex: .claudeCode
        default: nil
        }
    }
}

/// What a conversion carried over, so the UI can say so.
public struct SessionConversionStats: Sendable, Hashable {
    /// User and assistant text messages written to the new session.
    public var messages: Int = 0
    /// Tool calls written as the target's own tool call with their result.
    public var toolCallsKept: Int = 0
    /// Tool calls the target has no tool for, written as a text summary.
    public var toolCallsSummarized: Int = 0
    /// Reasoning / thinking blocks, encrypted or signed content, harness
    /// metadata and injected context — not migrated at all.
    public var omitted: Int = 0

    public init(messages: Int = 0, toolCallsKept: Int = 0, toolCallsSummarized: Int = 0, omitted: Int = 0) {
        self.messages = messages
        self.toolCallsKept = toolCallsKept
        self.toolCallsSummarized = toolCallsSummarized
        self.omitted = omitted
    }
}

/// One thing said in a conversation, in neither harness's form.
///
/// Internal on purpose: the readers produce it, the writers consume it, and
/// the only public surface is `SessionConverter`.
struct ConversationItem: Equatable {
    enum Kind: Equatable {
        case user(text: String, images: [ConversationImage])
        case assistant(text: String)
        /// A shell command, the one tool both harnesses share.
        case shell(command: String, workdir: String?)
        /// Any other tool: carried as a text summary.
        case otherTool(name: String, input: String)
    }

    var kind: Kind
    var timestamp: Date?
    /// Pairing key for a call's result, in the source's own id space.
    var callID: String?
    var result: String?
    var resultIsError = false
}

struct ConversationImage: Equatable {
    let mediaType: String
    let base64: String

    var dataURL: String { "data:\(mediaType);base64,\(base64)" }

    init(mediaType: String, base64: String) {
        self.mediaType = mediaType
        self.base64 = base64
    }

    init?(dataURL: String) {
        guard dataURL.hasPrefix("data:"),
              let comma = dataURL.firstIndex(of: ","),
              dataURL[..<comma].hasSuffix(";base64")
        else { return nil }
        let header = dataURL[dataURL.index(dataURL.startIndex, offsetBy: 5)..<comma]
        let mediaType = String(header.dropLast(";base64".count))
        guard mediaType.hasPrefix("image/") else { return nil }
        self.mediaType = mediaType
        self.base64 = String(dataURL[dataURL.index(after: comma)...])
    }
}

/// A parsed source session: its items plus the counts of what was dropped.
struct ConversationTranscript {
    var items: [ConversationItem] = []
    var cwd: String?
    var omitted = 0
    /// `!` shell escapes seen so far, for pairing each with its output.
    var userShellCount = 0

    /// Puts each result on its call; a result whose call is not in the log
    /// is dropped (it has nothing to answer in the target either).
    mutating func attachResult(callID: String?, output: String, isError: Bool) {
        guard let callID else { omitted += 1; return }
        guard let index = items.lastIndex(where: { $0.callID == callID && $0.result == nil }) else {
            omitted += 1
            return
        }
        // Cut here rather than at write time, so a log of huge outputs is
        // never held in memory whole.
        items[index].result = SessionConversionLimits.cut(output, to: SessionConversionLimits.resultCharacters)
        items[index].resultIsError = isError
    }

    /// Something the person did: a message, or a shell command they ran
    /// themselves with `!`. A session made only of `!` commands is still
    /// theirs to carry over.
    var hasUserContent: Bool {
        items.contains {
            switch $0.kind {
            case let .user(text, images): return !text.isEmpty || !images.isEmpty
            case let .otherTool(name, _): return name == SessionConversionLimits.userShellName
            case .assistant, .shell: return false
            }
        }
    }

    // MARK: Claude rewinds

    /// Where each Claude turn's items start, and the turn each line's
    /// `uuid` belongs to. A prompt whose `parentUuid` sits in an earlier turn
    /// is a rewind: the turns after that one are off the conversation's
    /// branch and are not carried over — the same rule
    /// `ClaudeSessionStructureParser` marks them `abandoned` by.
    var turnStarts: [Int] = []
    var uuidToTurn: [String: Int] = [:]

    mutating func beginTurn(parent: String?) {
        if let parent, let anchor = uuidToTurn[parent], anchor < turnStarts.count - 1 {
            let cut = turnStarts[anchor + 1]
            omitted += items.count - cut
            items.removeSubrange(cut...)
            turnStarts.removeSubrange((anchor + 1)...)
            uuidToTurn = uuidToTurn.filter { $0.value <= anchor }
        }
        turnStarts.append(items.count)
    }

    mutating func note(uuid: String?) {
        guard let uuid, !turnStarts.isEmpty else { return }
        uuidToTurn[uuid] = turnStarts.count - 1
    }
}

enum SessionConversionLimits {
    /// The most of one tool's output carried over; the rest is cut, the way
    /// a model's context would have cut it.
    static let resultCharacters = 64 * 1024
    /// The most of a summarized tool call's input.
    static let summaryInputCharacters = 4 * 1024
    /// Tool summaries start with this, so a reader (and the tests) can tell
    /// a converted call from something the assistant said.
    static let summaryMarker = "[Converted tool call: "
    static let missingOutput = "[no output was recorded]"

    static let cutSuffix = "\n[… cut during conversion]"

    /// Idempotent: text it already cut comes back unchanged.
    static func cut(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        if text.hasSuffix(cutSuffix), text.count <= limit + cutSuffix.count { return text }
        return String(text.prefix(limit)) + cutSuffix
    }

    /// The tool name a user's own `!` shell command is summarized under.
    static let userShellName = "user shell command (!)"

    static func summary(name: String, input: String, output: String?, isError: Bool = false) -> String {
        var text = summaryMarker + name + "]"
        let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedInput.isEmpty {
            text += "\nInput:\n" + cut(trimmedInput, to: summaryInputCharacters)
        }
        if let output {
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            text += (isError ? "\nOutput (failed):\n" : "\nOutput:\n")
                + (trimmed.isEmpty ? "(empty)" : cut(trimmed, to: resultCharacters))
        }
        return text
    }

    /// A failed shell result in Codex's own shell-output form, which its
    /// readers (and `CodexToolOutput`) classify as an error: the exit code
    /// when Claude Code's text names one (`Exit code 2`), otherwise a
    /// `Command failed` header.
    static func codexFailedOutput(_ output: String) -> String {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = trimmed.prefix { $0 != "\n" }
        if firstLine.hasPrefix("Exit code"),
           let code = Int(firstLine.dropFirst("Exit code".count).trimmingCharacters(in: CharacterSet(charactersIn: ": "))) {
            let rest = trimmed.dropFirst(firstLine.count).trimmingCharacters(in: .whitespacesAndNewlines)
            return "Exit code: \(code)\nOutput:\n" + rest
        }
        return "Command failed\nOutput:\n" + trimmed
    }
}

// MARK: - JSON helpers

enum ConversionJSON {
    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func compact(_ value: Any?) -> String {
        guard let value else { return "" }
        if let string = value as? String { return string }
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8)
        else { return "" }
        return text
    }

    /// One JSONL line. Keys sorted so the output is deterministic.
    static func line(_ object: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        return data
    }

    private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let plain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func date(_ value: Any?) -> Date? {
        guard let string = value as? String else { return nil }
        return fractional.date(from: string) ?? plain.date(from: string)
    }

    static func stamp(_ date: Date) -> String { fractional.string(from: date) }

    /// Text of a content value that is a string or an array of text blocks.
    static func text(_ value: Any?) -> String {
        if let string = value as? String { return string }
        guard let blocks = value as? [Any] else { return "" }
        return blocks.compactMap { block -> String? in
            if let string = block as? String { return string }
            guard let dict = block as? [String: Any] else { return nil }
            return (dict["text"] as? String) ?? (dict["output_text"] as? String) ?? (dict["input_text"] as? String)
        }
        .joined(separator: "\n")
    }
}

// MARK: - Claude Code reader

/// Reads a Claude Code transcript (`~/.claude/projects/<slug>/<id>.jsonl`)
/// in file order — the order the kit's adapter lists it in — skipping
/// sidechains (subagent turns), harness metadata and envelope lines.
enum ClaudeConversationReader {
    static func read(_ lines: [Data]) -> ConversationTranscript {
        var transcript = ConversationTranscript()
        for data in lines { add(data, to: &transcript) }
        return transcript
    }

    /// One JSONL line, so the converter can stream a large log.
    static func add(_ data: Data, to transcript: inout ConversationTranscript) {
        guard let line = ConversionJSON.object(data) else { return }
        let type = line["type"] as? String
        let uuid = line["uuid"] as? String
        let isSidechain = line["isSidechain"] as? Bool == true
        guard type == "user" || type == "assistant" else {
            // System and attachment lines are links in the chain a later
            // prompt can hang off.
            if !isSidechain { transcript.note(uuid: uuid) }
            return
        }
        if transcript.cwd == nil, let cwd = line["cwd"] as? String, !cwd.isEmpty { transcript.cwd = cwd }
        if isSidechain { return }
        if line["isMeta"] as? Bool == true || line["isCompactSummary"] as? Bool == true {
            transcript.omitted += 1
            transcript.note(uuid: uuid)
            return
        }
        guard let message = line["message"] as? [String: Any] else { return }
        let timestamp = ConversionJSON.date(line["timestamp"])
        if type == "user" {
            if opensTurn(message["content"]) { transcript.beginTurn(parent: line["parentUuid"] as? String) }
            readUser(message["content"], timestamp: timestamp, into: &transcript)
        } else {
            readAssistant(message["content"], timestamp: timestamp, into: &transcript)
        }
        transcript.note(uuid: uuid)
    }

    /// A user line that says something (text or an image), as opposed to
    /// one that only carries tool results back.
    private static func opensTurn(_ content: Any?) -> Bool {
        if content is String { return true }
        guard let blocks = content as? [[String: Any]] else { return false }
        return blocks.contains { ["text", "image"].contains($0["type"] as? String ?? "") }
    }

    private static func readUser(_ content: Any?, timestamp: Date?, into transcript: inout ConversationTranscript) {
        if let text = content as? String {
            readUserText(text, images: [], timestamp: timestamp, into: &transcript)
            return
        }
        guard let blocks = content as? [[String: Any]] else { return }
        var texts: [String] = []
        var images: [ConversationImage] = []
        for block in blocks {
            switch block["type"] as? String {
            case "text":
                if let text = block["text"] as? String, !text.isEmpty { texts.append(text) }
            case "image":
                let source = block["source"] as? [String: Any]
                if source?["type"] as? String == "base64",
                   let mediaType = source?["media_type"] as? String,
                   let data = source?["data"] as? String {
                    images.append(ConversationImage(mediaType: mediaType, base64: data))
                } else {
                    transcript.omitted += 1
                }
            case "tool_result":
                transcript.attachResult(
                    callID: block["tool_use_id"] as? String,
                    output: ConversionJSON.text(block["content"]),
                    isError: block["is_error"] as? Bool ?? false
                )
            default:
                transcript.omitted += 1
            }
        }
        let text = texts.joined(separator: "\n")
        guard !text.isEmpty || !images.isEmpty else { return }
        readUserText(text, images: images, timestamp: timestamp, into: &transcript)
    }

    /// What the person typed, by structure rather than by substring: a
    /// message that *is* an envelope (a slash command, local-command output,
    /// a `!` shell escape) is handled as one; known injected blocks
    /// (`<system-reminder>`, `<task-notification>`, …) standing on their
    /// own lines are cut out; everything else — including a tag name the
    /// user merely mentions — is their words and is kept.
    private static func readUserText(
        _ text: String, images: [ConversationImage], timestamp: Date?,
        into transcript: inout ConversationTranscript
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if images.isEmpty {
            if let command = slashCommand(trimmed) {
                // `/review the parser change` is a request; a bare `/model`
                // is a local command, as the structure parser counts it.
                if command.arguments.isEmpty {
                    transcript.omitted += 1
                } else {
                    transcript.items.append(.init(
                        kind: .user(text: command.name + " " + command.arguments, images: []), timestamp: timestamp
                    ))
                }
                return
            }
            if let command = TaggedBlocks.wholeContent(of: trimmed, tag: "bash-input") {
                // The user ran this with `!`: their action, not a question.
                transcript.userShellCount += 1
                transcript.items.append(.init(
                    kind: .otherTool(name: SessionConversionLimits.userShellName, input: command),
                    timestamp: timestamp,
                    callID: "user-shell-\(transcript.userShellCount)"
                ))
                return
            }
            if TaggedBlocks.startsWithWhole(trimmed, tags: ["bash-stdout", "bash-stderr"]) {
                let stdout = TaggedBlocks.content(of: trimmed, tag: "bash-stdout") ?? ""
                let stderr = TaggedBlocks.content(of: trimmed, tag: "bash-stderr") ?? ""
                let output = [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
                transcript.attachResult(
                    callID: transcript.userShellCount > 0 ? "user-shell-\(transcript.userShellCount)" : nil,
                    output: output, isError: !stderr.isEmpty
                )
                return
            }
            if isEnvelope(trimmed) { transcript.omitted += 1; return }
        }
        let (body, removed) = TaggedBlocks.strip(text, tags: injectedTags)
        transcript.omitted += removed
        let kept = removed > 0 ? body.trimmingCharacters(in: .whitespacesAndNewlines) : text
        guard !kept.isEmpty || !images.isEmpty else { return }
        transcript.items.append(.init(kind: .user(text: kept, images: images), timestamp: timestamp))
    }

    /// Claude Code's slash-command envelope, read the way the structure
    /// parser reads it: the message must *be* the envelope.
    static func slashCommand(_ trimmed: String) -> (name: String, arguments: String)? {
        guard TaggedBlocks.startsWithWhole(trimmed, tags: ["command-name", "command-message"]),
              TaggedBlocks.strip(trimmed, tags: commandTags).body
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return ClaudeSessionStructureParser.slashCommand(in: trimmed)
    }

    static let commandTags = ["command-name", "command-message", "command-args", "command-contents"]

    /// Blocks Claude Code injects into a user turn. Read off local
    /// transcripts (tag names only: `task-notification`, `system-reminder`)
    /// plus the two the kit's `HumanPromptText` also names as machine-written.
    static let injectedTags = ["system-reminder", "task-notification", "user-prompt-submit-hook", "cross-session-message"]

    private static func readAssistant(_ content: Any?, timestamp: Date?, into transcript: inout ConversationTranscript) {
        if let text = content as? String {
            if !text.isEmpty { transcript.items.append(.init(kind: .assistant(text: text), timestamp: timestamp)) }
            return
        }
        guard let blocks = content as? [[String: Any]] else { return }
        for block in blocks {
            switch block["type"] as? String {
            case "text":
                if let text = block["text"] as? String, !text.isEmpty {
                    transcript.items.append(.init(kind: .assistant(text: text), timestamp: timestamp))
                }
            case "tool_use", "server_tool_use":
                let name = block["name"] as? String ?? "tool"
                let input = block["input"] as? [String: Any]
                let kind: ConversationItem.Kind
                if name == "Bash", let command = input?["command"] as? String, !command.isEmpty {
                    kind = .shell(command: command, workdir: nil)
                } else {
                    kind = .otherTool(name: name, input: ConversionJSON.compact(input))
                }
                transcript.items.append(.init(kind: kind, timestamp: timestamp, callID: block["id"] as? String))
            default:
                // thinking / redacted_thinking carry signatures only Anthropic
                // can verify; anything else has no counterpart.
                transcript.omitted += 1
            }
        }
    }

    /// A whole message that is harness output: local-command output, the
    /// local-command caveat, or a slash-command envelope. Structural — the
    /// message must start with the envelope, not merely mention it.
    static func isEnvelope(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("Caveat: The messages below were generated by the user while running local commands") {
            return true
        }
        if slashCommand(trimmed) != nil { return true }
        return TaggedBlocks.startsWithWhole(trimmed, tags: ["local-command-stdout", "local-command-stderr"])
            && TaggedBlocks.strip(trimmed, tags: ["local-command-stdout", "local-command-stderr"]).body
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// `<tag>…</tag>` blocks recognised by position, never by substring: a
/// block counts only when its opening tag starts the text or a line and its
/// closing tag ends the text or a line.
enum TaggedBlocks {
    /// The text with every such block of `tags` removed, and how many went.
    static func strip(_ text: String, tags: [String]) -> (body: String, removed: Int) {
        var body = text
        var removed = 0
        var searchFrom = body.startIndex
        while let (tag, open) = nextOpening(in: body, from: searchFrom, tags: tags) {
            let closeTag = "</\(tag)>"
            guard let close = body.range(of: closeTag, range: open.upperBound..<body.endIndex),
                  endsLine(body, at: close.upperBound)
            else {
                searchFrom = open.upperBound
                continue
            }
            var end = close.upperBound
            if end < body.endIndex, body[end] == "\n" { end = body.index(after: end) }
            body.removeSubrange(open.lowerBound..<end)
            removed += 1
            searchFrom = open.lowerBound
        }
        return (body, removed)
    }

    /// True when `text` begins with a complete block of one of `tags`.
    static func startsWithWhole(_ text: String, tags: [String]) -> Bool {
        tags.contains { tag in
            text.hasPrefix("<\(tag)>") && text.range(of: "</\(tag)>") != nil
        }
    }

    /// The inside of `text` when the whole of it is one `<tag>` block.
    static func wholeContent(of text: String, tag: String) -> String? {
        guard text.hasPrefix("<\(tag)>"), text.hasSuffix("</\(tag)>"),
              text.count >= tag.count * 2 + 5
        else { return nil }
        let inner = text.dropFirst(tag.count + 2).dropLast(tag.count + 3)
        guard !inner.contains("</\(tag)>") else { return nil }
        return inner.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func content(of text: String, tag: String) -> String? {
        guard let open = text.range(of: "<\(tag)>"),
              let close = text.range(of: "</\(tag)>", range: open.upperBound..<text.endIndex)
        else { return nil }
        return text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func nextOpening(
        in text: String, from start: String.Index, tags: [String]
    ) -> (String, Range<String.Index>)? {
        var best: (String, Range<String.Index>)?
        for tag in tags {
            var cursor = start
            while let found = text.range(of: "<\(tag)>", range: cursor..<text.endIndex) {
                if startsLine(text, at: found.lowerBound) {
                    if best == nil || found.lowerBound < best!.1.lowerBound { best = (tag, found) }
                    break
                }
                cursor = found.upperBound
            }
        }
        return best
    }

    private static func startsLine(_ text: String, at index: String.Index) -> Bool {
        var cursor = index
        while cursor > text.startIndex {
            let previous = text.index(before: cursor)
            if text[previous] == "\n" { return true }
            guard text[previous] == " " || text[previous] == "\t" else { return false }
            cursor = previous
        }
        return true
    }

    private static func endsLine(_ text: String, at index: String.Index) -> Bool {
        var cursor = index
        while cursor < text.endIndex {
            if text[cursor] == "\n" { return true }
            guard text[cursor] == " " || text[cursor] == "\t" else { return false }
            cursor = text.index(after: cursor)
        }
        return true
    }
}

// MARK: - Codex reader

/// Reads a Codex rollout's `response_item`s — the model's context, which is
/// what a resume replays — and nothing else.
enum CodexConversionReader {
    static func read(_ lines: [Data]) -> ConversationTranscript {
        var transcript = ConversationTranscript()
        for data in lines { add(data, to: &transcript) }
        return transcript
    }

    /// One JSONL line, so the converter can stream a large log.
    static func add(_ data: Data, to transcript: inout ConversationTranscript) {
        guard let line = ConversionJSON.object(data),
              let payload = line["payload"] as? [String: Any]
        else { return }
        let timestamp = ConversionJSON.date(line["timestamp"])
        switch line["type"] as? String {
        case "session_meta":
            if let cwd = payload["cwd"] as? String, !cwd.isEmpty { transcript.cwd = cwd }
        case "response_item":
            readItem(payload, timestamp: timestamp, into: &transcript)
        default:
            return
        }
    }

    private static func readItem(_ payload: [String: Any], timestamp: Date?, into transcript: inout ConversationTranscript) {
        switch payload["type"] as? String {
        case "message":
            readMessage(payload, timestamp: timestamp, into: &transcript)
        case "function_call":
            let name = payload["name"] as? String ?? "tool"
            let arguments = payload["arguments"] as? String ?? ""
            let kind = shellKind(name: name, arguments: arguments)
                ?? .otherTool(name: name, input: arguments)
            transcript.items.append(.init(kind: kind, timestamp: timestamp, callID: payload["call_id"] as? String))
        case "local_shell_call":
            let action = payload["action"] as? [String: Any]
            if let argv = action?["command"] as? [String], let command = shellCommand(argv: argv) {
                transcript.items.append(.init(
                    kind: .shell(command: command, workdir: action?["working_directory"] as? String),
                    timestamp: timestamp,
                    callID: payload["call_id"] as? String
                ))
            } else {
                transcript.items.append(.init(
                    kind: .otherTool(name: "local_shell", input: ConversionJSON.compact(action)),
                    timestamp: timestamp,
                    callID: payload["call_id"] as? String
                ))
            }
        case "custom_tool_call":
            // `input` is the call; `encrypted_content`, when present, is not
            // ours to carry.
            transcript.items.append(.init(
                kind: .otherTool(name: payload["name"] as? String ?? "tool", input: payload["input"] as? String ?? ""),
                timestamp: timestamp,
                callID: payload["call_id"] as? String
            ))
        case "function_call_output", "custom_tool_call_output", "local_shell_call_output":
            let result = toolResult(payload["output"])
            transcript.attachResult(
                callID: payload["call_id"] as? String,
                output: result.text,
                isError: result.isError
            )
        case "web_search_call":
            let action = payload["action"] as? [String: Any]
            transcript.items.append(.init(
                kind: .otherTool(name: "web_search", input: ConversionJSON.compact(action)),
                timestamp: timestamp
            ))
        default:
            // reasoning (encrypted), additional_tools, compaction, …
            transcript.omitted += 1
        }
    }

    private static func readMessage(_ payload: [String: Any], timestamp: Date?, into transcript: inout ConversationTranscript) {
        let blocks = payload["content"] as? [[String: Any]] ?? []
        switch payload["role"] as? String {
        case "user":
            var texts: [String] = []
            var images: [ConversationImage] = []
            for block in blocks {
                switch block["type"] as? String {
                case "input_text", "text":
                    guard let text = block["text"] as? String, !text.isEmpty else { continue }
                    if let command = TaggedBlocks.wholeContent(
                        of: text.trimmingCharacters(in: .whitespacesAndNewlines), tag: "user_shell_command"
                    ) {
                        // The user ran this with `!`: kept as what they did,
                        // not as something they asked.
                        transcript.items.append(.init(
                            kind: .otherTool(name: SessionConversionLimits.userShellName, input: command),
                            timestamp: timestamp
                        ))
                    } else if isInjectedContext(text) {
                        transcript.omitted += 1
                    } else {
                        texts.append(text)
                    }
                case "input_image":
                    if let url = block["image_url"] as? String, let image = ConversationImage(dataURL: url) {
                        images.append(image)
                    } else {
                        transcript.omitted += 1
                    }
                default:
                    transcript.omitted += 1
                }
            }
            let text = texts.joined(separator: "\n")
            guard !text.isEmpty || !images.isEmpty else { return }
            transcript.items.append(.init(kind: .user(text: text, images: images), timestamp: timestamp))
        case "assistant":
            let text = blocks.compactMap { $0["text"] as? String }.filter { !$0.isEmpty }.joined(separator: "\n")
            guard !text.isEmpty else { return }
            transcript.items.append(.init(kind: .assistant(text: text), timestamp: timestamp))
        default:
            // developer / system: the harness's own instructions.
            transcript.omitted += 1
        }
    }

    /// Codex prepends context to the thread as user messages — the
    /// environment block, AGENTS.md, a loaded skill, notifications. They are
    /// the harness talking, and the target harness writes its own.
    ///
    /// Only the wrappers Codex is known to write count, and only when one
    /// wraps the whole message; anything else that merely looks like XML
    /// (`<task>…</task>`) is the user's own words.
    static func isInjectedContext(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("# AGENTS.md instructions") { return true }
        guard trimmed.hasPrefix("<"), let close = trimmed.firstIndex(of: ">") else { return false }
        let tag = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
        guard trimmed.hasSuffix("</\(tag)>") else { return false }
        return codexContextTags.contains(tag) || codexContextTagPrefixes.contains { tag.hasPrefix($0) }
    }

    /// Wrapper tags Codex writes into the user role on its own. Each was
    /// seen wrapping whole user messages in local rollouts (tag names and
    /// counts only) or appears as a literal wrapper in the codex 0.172
    /// binary; `user_instructions` is the older AGENTS.md block. Not here:
    /// `send_user_message_question_reply` (the user's own answer) and
    /// `user_shell_command` (the user's `!` command, carried as a summary).
    static let codexContextTags: Set<String> = [
        "environment_context", "user_instructions", "turn_aborted", "skill",
        "heartbeat", "subagent_notification", "agent_message_board_notification",
        "guardian_tool_descriptions", "guardian_context_omission", "guardian_sync_review",
        "node_repl_review_evidence", "recommended_plugins", "external_codex_apps_open_page",
        "collaboration_mode", "model_switch", "personality_spec", "realtime_conversation",
        "permissions instructions", "apps_instructions", "skills_instructions", "plugins_instructions"
    ]

    /// `external_codex_apps_selected_page_part_1_of_1` and its siblings.
    static let codexContextTagPrefixes = ["external_codex_apps_selected_page"]

    static func shellKind(name: String, arguments: String) -> ConversationItem.Kind? {
        guard ["exec_command", "shell", "shell_command", "container.exec"].contains(name),
              let data = arguments.data(using: .utf8),
              let args = ConversionJSON.object(data)
        else { return nil }
        let workdir = args["workdir"] as? String
        if let command = args["cmd"] as? String, !command.isEmpty {
            return .shell(command: command, workdir: workdir)
        }
        if let command = args["command"] as? String, !command.isEmpty {
            return .shell(command: command, workdir: workdir)
        }
        if let argv = args["command"] as? [String], let command = shellCommand(argv: argv) {
            return .shell(command: command, workdir: workdir)
        }
        return nil
    }

    /// `["bash", "-lc", "x"]` → `x`; any other argv, quoted and joined.
    static func shellCommand(argv: [String]) -> String? {
        guard !argv.isEmpty else { return nil }
        if argv.count == 3, ["bash", "sh", "zsh", "/bin/bash", "/bin/sh", "/bin/zsh"].contains(argv[0]),
           ["-lc", "-c"].contains(argv[1]) {
            return argv[2]
        }
        return argv.map(SessionResumeCommandBuilder.posixSingleQuoted).joined(separator: " ")
    }

    /// A tool output's text and whether it failed. The failure is read by
    /// `CodexToolOutput.classify` from the raw form — the JSON wrapper's
    /// `metadata.exit_code`, an `Exit code:` / `Process exited with code`
    /// header, `Script failed` — and a non-zero exit code is kept in the
    /// text when unwrapping would otherwise drop it.
    static func toolResult(_ value: Any?) -> (text: String, isError: Bool) {
        let raw = (value as? String) ?? ConversionJSON.text(value)
        let classified = CodexToolOutput.classify(raw)
        var text = outputText(value)
        if let exit = classified.exitCode, exit != 0, !text.hasPrefix("Exit code") {
            text = "Exit code: \(exit)\n" + text
        }
        return (text, classified.isError)
    }

    static func outputText(_ value: Any?) -> String {
        if let string = value as? String {
            // Older rollouts wrap shell output as `{"output": …, "metadata": …}`.
            if string.hasPrefix("{"), let data = string.data(using: .utf8),
               let object = ConversionJSON.object(data), let output = object["output"] as? String {
                return output
            }
            return string
        }
        return ConversionJSON.text(value)
    }
}

// MARK: - Writers

/// Random lowercase hex, for the ids the target formats expect.
enum ConversionIDs {
    static func hex(_ bytes: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<bytes).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
    }

    /// RFC 9562 UUIDv7: Codex's own thread-id form, time-ordered.
    static func uuidV7(now: Date) -> String {
        let millis = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in 0..<6 { bytes[index] = UInt8((millis >> (8 * UInt64(5 - index))) & 0xFF) }
        var generator = SystemRandomNumberGenerator()
        for index in 6..<16 { bytes[index] = UInt8.random(in: .min ... .max, using: &generator) }
        bytes[6] = (bytes[6] & 0x0F) | 0x70
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let parts = [hex.prefix(8), hex.dropFirst(8).prefix(4), hex.dropFirst(12).prefix(4),
                     hex.dropFirst(16).prefix(4), hex.dropFirst(20)]
        return parts.joined(separator: "-")
    }
}

/// Writes the items as a Codex rollout: a `session_meta` header, then the
/// `response_item`s a resume replays into the model's context, each user
/// and assistant message mirrored by the `event_msg` Codex's history view
/// reads.
enum CodexRolloutWriter {
    static func render(
        _ transcript: ConversationTranscript,
        sessionID: String,
        cwd: String,
        modelProvider: String,
        now: Date,
        stats: inout SessionConversionStats
    ) throws -> Data {
        var out = Data()
        let stamp = ConversionJSON.stamp(now)
        out.append(try ConversionJSON.line([
            "timestamp": stamp,
            "type": "session_meta",
            "payload": [
                "id": sessionID,
                "session_id": sessionID,
                "timestamp": stamp,
                "cwd": cwd,
                "originator": "codex_cli_rs",
                "cli_version": "0.0.0",
                "source": "cli",
                "model_provider": modelProvider
            ] as [String: Any]
        ]))
        func add(_ type: String, _ payload: [String: Any], at date: Date?) throws {
            out.append(try ConversionJSON.line([
                "timestamp": ConversionJSON.stamp(date ?? now),
                "type": type,
                "payload": payload
            ]))
        }
        func say(_ text: String, at date: Date?) throws {
            try add("response_item", [
                "type": "message", "role": "assistant",
                "content": [["type": "output_text", "text": text]]
            ], at: date)
            try add("event_msg", ["type": "agent_message", "message": text], at: date)
        }
        for item in transcript.items {
            switch item.kind {
            case let .user(text, images):
                var content: [[String: Any]] = []
                if !text.isEmpty { content.append(["type": "input_text", "text": text]) }
                for image in images { content.append(["type": "input_image", "image_url": image.dataURL]) }
                try add("response_item", ["type": "message", "role": "user", "content": content], at: item.timestamp)
                try add("event_msg", [
                    "type": "user_message", "message": text,
                    "images": images.map(\.dataURL), "local_images": [String](), "text_elements": [String]()
                ], at: item.timestamp)
                stats.messages += 1
            case let .assistant(text):
                try say(text, at: item.timestamp)
                stats.messages += 1
            case let .shell(command, workdir):
                let callID = "call_" + ConversionIDs.hex(12)
                let arguments = String(decoding: try JSONSerialization.data(
                    withJSONObject: ["cmd": command, "workdir": workdir ?? cwd],
                    options: [.sortedKeys, .withoutEscapingSlashes]
                ), as: UTF8.self)
                try add("response_item", [
                    "type": "function_call", "name": "exec_command",
                    "arguments": arguments, "call_id": callID
                ], at: item.timestamp)
                var output = item.result.map { SessionConversionLimits.cut($0, to: SessionConversionLimits.resultCharacters) }
                    ?? SessionConversionLimits.missingOutput
                if item.resultIsError { output = SessionConversionLimits.codexFailedOutput(output) }
                try add("response_item", [
                    "type": "function_call_output", "call_id": callID, "output": output
                ], at: item.timestamp)
                stats.toolCallsKept += 1
            case let .otherTool(name, input):
                try say(SessionConversionLimits.summary(name: name, input: input, output: item.result, isError: item.resultIsError), at: item.timestamp)
                stats.toolCallsSummarized += 1
            }
        }
        return out
    }
}

/// Writes the items as a Claude Code transcript: one line per block, each
/// line's `parentUuid` the line before it. Assistant lines say
/// `"<synthetic>"` — Claude Code's own name for a line no model wrote — so
/// no usage is attributed to them.
enum ClaudeTranscriptWriter {
    static func render(
        _ transcript: ConversationTranscript,
        sessionID: String,
        cwd: String,
        now: Date,
        stats: inout SessionConversionStats
    ) throws -> Data {
        var out = Data()
        var parent: String?
        var messageID: String?

        @discardableResult
        func line(_ type: String, _ message: [String: Any], at date: Date?, extra: [String: Any] = [:]) throws -> String {
            let uuid = UUID().uuidString.lowercased()
            var object: [String: Any] = [
                "parentUuid": parent ?? NSNull(),
                "isSidechain": false,
                "userType": "external",
                "entrypoint": "cli",
                "cwd": cwd,
                "sessionId": sessionID,
                "version": "2.0.0",
                "type": type,
                "message": message,
                "uuid": uuid,
                "timestamp": ConversionJSON.stamp(date ?? now)
            ]
            for (key, value) in extra { object[key] = value }
            out.append(try ConversionJSON.line(object))
            parent = uuid
            return uuid
        }

        @discardableResult
        func assistant(_ block: [String: Any], stop: String, at date: Date?) throws -> String {
            if messageID == nil { messageID = "msg_" + ConversionIDs.hex(12) }
            return try line("assistant", [
                "id": messageID ?? "",
                "type": "message",
                "role": "assistant",
                "model": "<synthetic>",
                "content": [block],
                "stop_reason": stop,
                "stop_sequence": NSNull(),
                "usage": [
                    "input_tokens": 0, "output_tokens": 0,
                    "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0
                ]
            ], at: date)
        }

        for item in transcript.items {
            switch item.kind {
            case let .user(text, images):
                messageID = nil
                let content: Any
                if images.isEmpty {
                    content = text
                } else {
                    var blocks: [[String: Any]] = []
                    if !text.isEmpty { blocks.append(["type": "text", "text": text]) }
                    for image in images {
                        blocks.append(["type": "image", "source": [
                            "type": "base64", "media_type": image.mediaType, "data": image.base64
                        ]])
                    }
                    content = blocks
                }
                try line("user", ["role": "user", "content": content], at: item.timestamp)
                stats.messages += 1
            case let .assistant(text):
                try assistant(["type": "text", "text": text], stop: "end_turn", at: item.timestamp)
                stats.messages += 1
            case let .shell(command, workdir):
                var fullCommand = command
                if let workdir, !workdir.isEmpty, workdir != cwd {
                    fullCommand = "cd " + SessionResumeCommandBuilder.posixSingleQuoted(workdir) + " && " + command
                }
                let toolID = "toolu_" + ConversionIDs.hex(12)
                let by = try assistant([
                    "type": "tool_use", "id": toolID, "name": "Bash", "input": ["command": fullCommand]
                ], stop: "tool_use", at: item.timestamp)
                messageID = nil
                let output = item.result.map { SessionConversionLimits.cut($0, to: SessionConversionLimits.resultCharacters) }
                    ?? SessionConversionLimits.missingOutput
                try line("user", [
                    "role": "user",
                    "content": [[
                        "type": "tool_result", "tool_use_id": toolID,
                        "content": output, "is_error": item.resultIsError
                    ] as [String: Any]]
                ], at: item.timestamp, extra: [
                    "toolUseResult": ["stdout": output, "stderr": "", "interrupted": false, "isImage": false] as [String: Any],
                    "sourceToolAssistantUUID": by
                ])
                stats.toolCallsKept += 1
            case let .otherTool(name, input):
                try assistant([
                    "type": "text",
                    "text": SessionConversionLimits.summary(name: name, input: input, output: item.result, isError: item.resultIsError)
                ], stop: "end_turn", at: item.timestamp)
                stats.toolCallsSummarized += 1
            }
        }
        return out
    }

    /// Claude Code's project folder name for a working directory: every
    /// character outside `[A-Za-z0-9]` becomes `-`. Claude Code hashes names
    /// longer than 200 characters in a way this does not reproduce, so
    /// those are refused rather than written where it would not look.
    static func projectFolderName(for cwd: String) -> String? {
        // `/[^a-zA-Z0-9]/g` without the `u` flag works on UTF-16 code units:
        // an emoji outside the BMP is two units, so two dashes.
        let units = Array(cwd.utf16)
        guard !units.isEmpty, units.count <= 200 else { return nil }
        let name = String(units.map { unit -> Character in
            let isAlphanumeric = (0x30...0x39).contains(unit) || (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit)
            return isAlphanumeric ? Character(Unicode.Scalar(UInt8(unit))) : "-"
        })
        guard name != "-" else { return nil }
        return name
    }
}

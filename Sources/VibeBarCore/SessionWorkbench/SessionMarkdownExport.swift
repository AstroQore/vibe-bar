import Foundation

/// A session as a Markdown document, for "Export Markdown…" and "Copy as
/// Markdown" on the Sessions page.
///
/// Pure: the caller hands in what the page already shows — the turns the
/// turn view draws (Codex, Claude Code, Cowork), or the messages of the raw
/// transcript as read under the viewer's byte bound — and gets text back.
/// Nothing here reads a file, so nothing here can include what the page did
/// not: a prompt is the cleaned prompt the turn view shows (injected blocks
/// stripped), a tool call is the one-line summary the step row shows, a
/// thinking step is the summary the step row shows and only when asked for,
/// and a raw tool message is clipped where the raw view folds it.
///
/// Prompts and answers are already Markdown — the page renders them through
/// `SessionMarkdown` — so they are written as their source, not re-rendered.
public enum SessionMarkdownExport {
    public enum Scope: String, Sendable, CaseIterable {
        /// Prompts, answers, and a summary line per tool call.
        case conversation
        /// The person's and the assistant's words only.
        case messagesOnly
    }

    public struct Options: Sendable, Equatable {
        public var scope: Scope
        public var includeThinking: Bool
        /// Write the home directory as `~` wherever it appears.
        public var abbreviateHome: Bool
        public var homeDirectory: String

        public init(
            scope: Scope = .conversation,
            includeThinking: Bool = false,
            abbreviateHome: Bool = true,
            homeDirectory: String = RealHomeDirectory.path
        ) {
            self.scope = scope
            self.includeThinking = includeThinking
            self.abbreviateHome = abbreviateHome
            self.homeDirectory = homeDirectory
        }
    }

    /// The facts at the head of the document. Labels are passed in already
    /// localized by the caller; values are written as the session has them.
    public struct Metadata: Sendable, Equatable {
        public var harness: String
        public var title: String
        public var projectDirectory: String?
        public var startedAt: Date?
        public var endedAt: Date?
        public var models: [String]
        public var sessionID: String
        /// Set when the export covers only the head of a larger log.
        public var partialNote: String?

        public init(
            harness: String,
            title: String,
            projectDirectory: String?,
            startedAt: Date?,
            endedAt: Date?,
            models: [String],
            sessionID: String,
            partialNote: String? = nil
        ) {
            self.harness = harness
            self.title = title
            self.projectDirectory = projectDirectory
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.models = models
            self.sessionID = sessionID
            self.partialNote = partialNote
        }
    }

    /// Words the document needs that are copy, not data.
    public struct Labels: Sendable, Equatable {
        public var harness = "Harness"
        public var project = "Project"
        public var time = "Time"
        public var models = "Models"
        public var sessionID = "Session ID"
        public var user = "You"
        public var assistant = "Assistant"
        public var tool = "Tool"
        public var system = "System"
        public var other = "Note"
        public var thinking = "Thinking"
        public var turn: @Sendable (Int) -> String = { "Turn \($0)" }

        public init() {}

        public static func == (lhs: Labels, rhs: Labels) -> Bool {
            lhs.harness == rhs.harness && lhs.project == rhs.project && lhs.time == rhs.time
                && lhs.models == rhs.models && lhs.sessionID == rhs.sessionID && lhs.user == rhs.user
                && lhs.assistant == rhs.assistant && lhs.tool == rhs.tool && lhs.system == rhs.system
                && lhs.other == rhs.other && lhs.thinking == rhs.thinking
        }
    }

    /// Where the raw view folds a long message, and so where an exported
    /// tool message stops (`TranscriptMessageCard.collapsedLength`).
    public static let toolMessageLimit = 1_500

    /// Thrown when `isCancelled` said so mid-render.
    public struct Cancelled: Error, Sendable {}

    // MARK: Turns

    public static func render(
        turns: [SessionStructure.Turn],
        metadata: Metadata,
        options: Options,
        labels: Labels = Labels(),
        formatDate: (Date) -> String = isoDate,
        isCancelled: () -> Bool = { false }
    ) throws -> String {
        var out = header(metadata, options: options, labels: labels, formatDate: formatDate)
        for (position, turn) in turns.enumerated() {
            if position % 32 == 0, isCancelled() { throw Cancelled() }
            if turn.status == .abandoned { continue }
            let prompt = turn.prompt.text?.trimmingCharacters(in: .whitespacesAndNewlines)
            let answer = turn.finalAnswer?.trimmingCharacters(in: .whitespacesAndNewlines)
            var body = ""
            if let prompt, !prompt.isEmpty {
                body += "**\(labels.user)**\n\n" + prompt + "\n\n"
            }
            if options.scope == .conversation {
                var lines: [String] = []
                for step in turn.steps {
                    if let line = stepLine(step, options: options, labels: labels) { lines.append(line) }
                }
                if !lines.isEmpty { body += lines.joined(separator: "\n") + "\n\n" }
            }
            if let answer, !answer.isEmpty {
                body += "**\(labels.assistant)**\n\n" + answer + "\n\n"
            }
            guard !body.isEmpty else { continue }
            out += "## \(labels.turn(turn.index + 1))\n\n" + body
        }
        return finish(out, options: options)
    }

    /// One bullet per step the turn view lists, as its row reads.
    static func stepLine(_ step: SessionStructure.Step, options: Options, labels: Labels) -> String? {
        switch step.kind {
        case .thinking:
            guard options.includeThinking else { return nil }
            let text = singleLine(step.resultSummary)
            return text.isEmpty ? "- _\(labels.thinking)_" : "- _\(labels.thinking):_ \(text)"
        case .note:
            return nil
        case .toolCall, .command, .mcpCall, .subagent, .guardianVerdict:
            var line = "- `\(inlineCode(step.name))`"
            let args = singleLine(step.argsSummary)
            if !args.isEmpty { line += " " + inlineCode(args, fenced: true) }
            if step.isError { line += " ✗" }
            return line
        }
    }

    // MARK: Messages

    public static func render(
        messages: [SessionMessage],
        metadata: Metadata,
        options: Options,
        labels: Labels = Labels(),
        formatDate: (Date) -> String = isoDate,
        isCancelled: () -> Bool = { false }
    ) throws -> String {
        var out = header(metadata, options: options, labels: labels, formatDate: formatDate)
        for (position, message) in messages.enumerated() {
            if position % 64 == 0, isCancelled() { throw Cancelled() }
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            switch message.role {
            case .user:
                out += "**\(labels.user)**\n\n" + text + "\n\n"
            case .assistant:
                out += "**\(labels.assistant)**\n\n" + text + "\n\n"
            case .tool, .system, .other:
                guard options.scope == .conversation else { continue }
                let label = message.role == .tool ? labels.tool : (message.role == .system ? labels.system : labels.other)
                let clipped = text.count > toolMessageLimit
                    ? String(text.prefix(toolMessageLimit)) + "\n…"
                    : text
                out += "**\(label)**\n\n" + fenced(clipped) + "\n\n"
            }
        }
        return finish(out, options: options)
    }

    // MARK: Pieces

    static func header(_ metadata: Metadata, options: Options, labels: Labels, formatDate: (Date) -> String) -> String {
        var out = "# " + singleLine(metadata.title) + "\n\n"
        var facts: [(String, String)] = [(labels.harness, metadata.harness)]
        if let project = metadata.projectDirectory, !project.isEmpty {
            facts.append((labels.project, "`" + inlineCode(project) + "`"))
        }
        if let start = metadata.startedAt {
            var span = formatDate(start)
            if let end = metadata.endedAt, end > start { span += " – " + formatDate(end) }
            facts.append((labels.time, span))
        }
        if !metadata.models.isEmpty {
            facts.append((labels.models, metadata.models.map { "`" + inlineCode($0) + "`" }.joined(separator: ", ")))
        }
        facts.append((labels.sessionID, "`" + inlineCode(metadata.sessionID) + "`"))
        for (label, value) in facts { out += "- **\(label):** \(value)\n" }
        if let note = metadata.partialNote, !note.isEmpty { out += "\n> " + singleLine(note) + "\n" }
        return out + "\n---\n\n"
    }

    static func finish(_ text: String, options: Options) -> String {
        var out = text
        while out.hasSuffix("\n\n") { out.removeLast() }
        if !out.hasSuffix("\n") { out += "\n" }
        guard options.abbreviateHome else { return out }
        return abbreviatingHome(out, homeDirectory: options.homeDirectory)
    }

    /// Every `<home>` followed by `/` or the end of a path written as `~`.
    /// `/Users/ann` is not a prefix of `/Users/anna`.
    public static func abbreviatingHome(_ text: String, homeDirectory: String) -> String {
        let home = SessionProjectScope.normalized(homeDirectory)
        guard home.count > 1, text.contains(home) else { return text }
        var out = ""
        var rest = Substring(text)
        while let range = rest.range(of: home) {
            out += rest[..<range.lowerBound]
            let next = rest[range.upperBound...].first
            if next == nil || next == "/" || !(next!.isLetter || next!.isNumber || next == "-" || next == "_" || next == ".") {
                out += "~"
            } else {
                out += rest[range]
            }
            rest = rest[range.upperBound...]
        }
        return out + rest
    }

    /// A fence longer than any run of backticks inside the text.
    static func fenced(_ text: String) -> String {
        var longest = 0
        var run = 0
        for character in text {
            if character == "`" { run += 1; longest = max(longest, run) } else { run = 0 }
        }
        let fence = String(repeating: "`", count: max(3, longest + 1))
        return fence + "\n" + text + "\n" + fence
    }

    static func singleLine(_ text: String?) -> String {
        guard let text else { return "" }
        return text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Text safe inside a code span. With `fenced`, the span's own backticks
    /// are added, doubled when the text holds one.
    static func inlineCode(_ text: String, fenced: Bool = false) -> String {
        let clean = text.replacingOccurrences(of: "\n", with: " ")
        guard fenced else { return clean.replacingOccurrences(of: "`", with: "'") }
        return clean.contains("`") ? "`` " + clean + " ``" : "`" + clean + "`"
    }

    public static func isoDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = .current
        return formatter.string(from: date)
    }

    // MARK: File name

    /// `<harness>-<title or id>-<yyyy-MM-dd>.md`, safe as one path segment:
    /// no separators, no control characters, no leading dot, at most 120
    /// characters before the extension.
    public static func suggestedFileName(harness: String, title: String?, sessionID: String, date: Date?) -> String {
        let name = sanitizedSegment(title).isEmpty ? sanitizedSegment(sessionID) : sanitizedSegment(title)
        var parts = [sanitizedSegment(harness), String(name.prefix(80))].filter { !$0.isEmpty }
        if let date {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = "yyyy-MM-dd"
            parts.append(formatter.string(from: date))
        }
        var stem = parts.joined(separator: "-")
        if stem.isEmpty { stem = "session" }
        return String(stem.prefix(120)) + ".md"
    }

    static func sanitizedSegment(_ text: String?) -> String {
        guard let text else { return "" }
        var out = ""
        var lastWasDash = false
        for scalar in text.unicodeScalars {
            let character = Character(scalar)
            let allowed = (character.isLetter || character.isNumber || character == "_" || character == ".")
                && !CharacterSet.controlCharacters.contains(scalar)
            if allowed {
                out.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash, !out.isEmpty {
                out += "-"
                lastWasDash = true
            }
        }
        while out.hasSuffix("-") || out.hasSuffix(".") { out.removeLast() }
        while out.hasPrefix(".") || out.hasPrefix("-") { out.removeFirst() }
        return out
    }
}

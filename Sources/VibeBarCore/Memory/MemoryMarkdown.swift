import Foundation

public struct MemoryWikilink: Hashable, Sendable {
    /// The link target as written, without `#heading` or `|alias`.
    public let target: String
    public let heading: String?
    public let alias: String?
    public let isEmbed: Bool

    /// What the target resolves by: Obsidian links by basename, so the last
    /// path component without `.md`, case-folded.
    public var key: String { MemoryMarkdown.linkKey(target) }
}

public struct MemoryHeading: Hashable, Sendable {
    public let level: Int
    public let text: String
    /// Line index within the body.
    public let line: Int
}

public struct MemoryChunk: Hashable, Sendable {
    public let ordinal: Int
    /// The heading path above this chunk, `"A › B"`, empty before the first
    /// heading.
    public let heading: String
    public let text: String
}

/// The Markdown the engine needs to see: headings, wikilinks, the hub's
/// managed block, and chunks for the index. Fenced code is opaque to all of
/// it — a `#` or `[[` inside a code block is code, not structure.
public enum MemoryMarkdown {
    /// Target size of one indexed chunk (§ 5).
    public static let chunkTarget = 1_200

    public static let managedBlockBegin = "<!-- vibebar:begin state -->"
    public static let managedBlockEnd = "<!-- vibebar:end -->"

    public static func linkKey(_ target: String) -> String {
        var name = target.trimmingCharacters(in: .whitespaces)
        if let slash = name.lastIndex(of: "/") { name = String(name[name.index(after: slash)...]) }
        if name.lowercased().hasSuffix(".md") { name = String(name.dropLast(3)) }
        return name.lowercased()
    }

    // MARK: Lines and fences

    private static func isFence(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~")
    }

    private static func lines(_ text: String) -> [String] {
        text.components(separatedBy: "\n").map {
            $0.hasSuffix("\r") ? String($0.dropLast()) : $0
        }
    }

    private static func heading(_ line: String) -> (level: Int, text: String)? {
        guard line.hasPrefix("#") else { return nil }
        let hashes = line.prefix { $0 == "#" }.count
        guard hashes <= 6 else { return nil }
        let rest = line.dropFirst(hashes)
        guard rest.isEmpty || rest.hasPrefix(" ") || rest.hasPrefix("\t") else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("#") { text = String(text.dropLast()).trimmingCharacters(in: .whitespaces) }
        return (hashes, text)
    }

    // MARK: Headings and links

    public static func headings(in body: String) -> [MemoryHeading] {
        var result: [MemoryHeading] = []
        var inFence = false
        for (index, line) in lines(body).enumerated() {
            if isFence(line) { inFence.toggle(); continue }
            guard !inFence, let parsed = heading(line) else { continue }
            result.append(MemoryHeading(level: parsed.level, text: parsed.text, line: index))
        }
        return result
    }

    private static let wikilinkPattern = try! NSRegularExpression(pattern: #"(!?)\[\[([^\[\]\n]+?)\]\]"#)

    /// `[[target]]`, `[[target|alias]]`, `[[target#heading|alias]]`,
    /// `![[embed]]`, outside fenced code and inline code spans.
    public static func wikilinks(in text: String) -> [MemoryWikilink] {
        var result: [MemoryWikilink] = []
        var inFence = false
        for line in lines(text) {
            if isFence(line) { inFence.toggle(); continue }
            guard !inFence, line.contains("[[") else { continue }
            let scanned = stripInlineCode(line)
            let range = NSRange(scanned.startIndex..., in: scanned)
            for match in wikilinkPattern.matches(in: scanned, range: range) {
                guard let inner = Range(match.range(at: 2), in: scanned) else { continue }
                let embed = Range(match.range(at: 1), in: scanned).map { !scanned[$0].isEmpty } ?? false
                if let link = parseLink(String(scanned[inner]), embed: embed) { result.append(link) }
            }
        }
        return result
    }

    /// One link body, also used for front-matter values like `"[[vibe-bar]]"`.
    public static func parseLink(_ raw: String, embed: Bool = false) -> MemoryWikilink? {
        var body = raw
        var alias: String?
        if let pipe = body.firstIndex(of: "|") {
            alias = String(body[body.index(after: pipe)...]).trimmingCharacters(in: .whitespaces)
            body = String(body[..<pipe])
        }
        var heading: String?
        if let hash = body.firstIndex(of: "#") {
            heading = String(body[body.index(after: hash)...]).trimmingCharacters(in: .whitespaces)
            body = String(body[..<hash])
        }
        let target = body.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else { return nil }
        return MemoryWikilink(target: target, heading: heading, alias: alias, isEmbed: embed)
    }

    /// The link inside a front-matter string such as `"[[vibe-bar]]"`, or the
    /// bare string itself when it is not bracketed.
    public static func frontMatterLink(_ value: String) -> MemoryWikilink? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("[["), trimmed.hasSuffix("]]") {
            return parseLink(String(trimmed.dropFirst(2).dropLast(2)))
        }
        return nil
    }

    private static func stripInlineCode(_ line: String) -> String {
        guard line.contains("`") else { return line }
        var out = ""
        var inCode = false
        for char in line {
            if char == "`" { inCode.toggle(); out.append(" "); continue }
            out.append(inCode ? " " : char)
        }
        return out
    }

    // MARK: Sections

    /// The text under the first heading whose text matches `name`
    /// (case-insensitive), up to the next heading of the same or higher level.
    public static func section(named name: String, in body: String) -> String? {
        let all = lines(body)
        let wanted = name.trimmingCharacters(in: .whitespaces).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "#").union(.whitespaces))
        var inFence = false
        var start: Int?
        var level = 0
        for (index, line) in all.enumerated() {
            if isFence(line) { inFence.toggle(); continue }
            guard !inFence, let parsed = heading(line) else { continue }
            if let begin = start {
                if parsed.level <= level {
                    return all[begin..<index].joined(separator: "\n")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            } else if parsed.text.lowercased() == wanted {
                start = index
                level = parsed.level
            }
        }
        guard let begin = start else { return nil }
        return all[begin...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Managed block

    /// The text between the hub markers, when both are present in order.
    public static func managedBlock(in body: String) -> String? {
        guard let begin = body.range(of: managedBlockBegin),
              let end = body.range(of: managedBlockEnd, range: begin.upperBound..<body.endIndex)
        else { return nil }
        return String(body[begin.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `body` with only the managed block's interior replaced; `nil` when the
    /// body has no well-formed block (the engine never inserts one into a
    /// region the user owns).
    public static func replacingManagedBlock(in body: String, with content: String) -> String? {
        guard let begin = body.range(of: managedBlockBegin),
              let end = body.range(of: managedBlockEnd, range: begin.upperBound..<body.endIndex)
        else { return nil }
        let newline = body.contains("\r\n") ? "\r\n" : "\n"
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: newline)
        let interior = newline + normalized + (normalized.isEmpty ? "" : newline)
        return String(body[..<begin.upperBound]) + interior + String(body[end.lowerBound...])
    }

    /// Unchecked task items (`- [ ] …`) outside the managed block and code.
    public static func openTasks(in body: String) -> [String] {
        var result: [String] = []
        var inFence = false
        var inBlock = false
        for line in lines(body) {
            if line.contains(managedBlockBegin) { inBlock = true; continue }
            if line.contains(managedBlockEnd) { inBlock = false; continue }
            if isFence(line) { inFence.toggle(); continue }
            guard !inFence, !inBlock else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- [ ] ") || trimmed.hasPrefix("* [ ] ") {
                result.append(String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespaces))
            }
        }
        return result
    }

    // MARK: Chunking

    /// Split on headings, then on paragraphs, packing paragraphs up to
    /// `target` characters. A paragraph longer than the target is split on
    /// line boundaries, and only a single line longer than the target is
    /// split inside itself. A fenced block is one paragraph.
    public static func chunks(body: String, target: Int = chunkTarget) -> [MemoryChunk] {
        struct Section { var heading: String; var paragraphs: [String] }
        var sections: [Section] = [Section(heading: "", paragraphs: [])]
        var stack: [(level: Int, text: String)] = []
        var paragraph: [String] = []
        var inFence = false

        func flushParagraph() {
            let text = paragraph.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { sections[sections.count - 1].paragraphs.append(text) }
            paragraph = []
        }

        for line in lines(body) {
            if isFence(line) {
                if !inFence { flushParagraph() }
                paragraph.append(line)
                inFence.toggle()
                if !inFence { flushParagraph() }
                continue
            }
            if inFence { paragraph.append(line); continue }
            if let parsed = heading(line) {
                flushParagraph()
                while let last = stack.last, last.level >= parsed.level { stack.removeLast() }
                stack.append((parsed.level, parsed.text))
                sections.append(Section(heading: stack.map(\.text).joined(separator: " › "), paragraphs: [line]))
                continue
            }
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                flushParagraph()
            } else {
                paragraph.append(line)
            }
        }
        flushParagraph()

        var chunks: [MemoryChunk] = []
        for section in sections {
            var current = ""
            func emit() {
                let text = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    chunks.append(MemoryChunk(ordinal: chunks.count, heading: section.heading, text: text))
                }
                current = ""
            }
            for piece in section.paragraphs.flatMap({ split($0, target: target) }) {
                if current.isEmpty {
                    current = piece
                } else if current.count + 2 + piece.count <= target {
                    current += "\n\n" + piece
                } else {
                    emit()
                    current = piece
                }
            }
            emit()
        }
        return chunks
    }

    private static func split(_ paragraph: String, target: Int) -> [String] {
        guard paragraph.count > target else { return [paragraph] }
        var pieces: [String] = []
        var current = ""
        for line in paragraph.components(separatedBy: "\n") {
            var remaining = Substring(line)
            while remaining.count > target {
                if !current.isEmpty { pieces.append(current); current = "" }
                pieces.append(String(remaining.prefix(target)))
                remaining = remaining.dropFirst(target)
            }
            let rest = String(remaining)
            if current.isEmpty {
                current = rest
            } else if current.count + 1 + rest.count <= target {
                current += "\n" + rest
            } else {
                pieces.append(current)
                current = rest
            }
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }
}

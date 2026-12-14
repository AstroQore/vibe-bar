import Foundation

public struct DeviceSyncLibrarySectionConflict: Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String?
    public let ancestor: String?
    public let local: String?
    public let remote: String?

    public init(id: String, title: String?, ancestor: String?, local: String?, remote: String?) {
        self.id = id
        self.title = title
        self.ancestor = ancestor
        self.local = local
        self.remote = remote
    }
}

public enum DeviceSyncLibrarySectionChoice: String, Codable, Sendable { case local, remote }

struct SyncLibraryInstructions {
    static let localStart = "<!-- vibebar:local-only -->"
    static let localEnd = "<!-- /vibebar:local-only -->"

    struct Section {
        let id: String
        let title: String?
        var text: String
    }

    private struct PrivateBlock {
        let offset: Int
        let text: String
    }

    let shared: String
    private let blocks: [PrivateBlock]

    init(_ original: String) throws {
        var shared = ""
        var blocks: [PrivateBlock] = []
        var remaining = original[...]
        while let start = remaining.range(of: Self.localStart) {
            guard remaining[..<start.lowerBound].range(of: Self.localEnd) == nil,
                  let end = remaining[start.upperBound...].range(of: Self.localEnd),
                  remaining[start.upperBound..<end.lowerBound].range(of: Self.localStart) == nil else {
                throw DeviceSyncLibraryError.invalidContent
            }
            let lineStart = remaining[..<start.lowerBound].lastIndex(where: \.isNewline)
                .map { remaining.index(after: $0) } ?? remaining.startIndex
            let newline = remaining[end.upperBound...].firstIndex(where: \.isNewline)
            let lineEnd = newline ?? remaining.endIndex
            let standalone = remaining[lineStart..<start.lowerBound].allSatisfy(\.isWhitespace)
                && remaining[end.upperBound..<lineEnd].allSatisfy(\.isWhitespace)
            let lower = standalone ? lineStart : start.lowerBound
            let upper = standalone ? (newline.map { remaining.index(after: $0) } ?? lineEnd) : end.upperBound
            shared += remaining[..<lower]
            blocks.append(.init(offset: shared.utf8.count, text: String(remaining[lower..<upper])))
            remaining = remaining[upper...]
        }
        guard remaining.range(of: Self.localEnd) == nil else { throw DeviceSyncLibraryError.invalidContent }
        shared += remaining
        guard shared.utf8.count <= SyncLibraryRecords.instructionLimit else { throw DeviceSyncLibraryError.tooLarge }
        self.shared = shared
        self.blocks = blocks
    }

    func insertingPrivateBlocks(into updated: String) -> String {
        guard !blocks.isEmpty else { return updated }
        guard !shared.utf8.elementsEqual(updated.utf8) else {
            return inserting(blocks, into: updated)
        }
        let previous = Self.sections(shared)
        let next = Self.sections(updated)
        var locations: [String: (offset: Int, text: String)] = [:]
        var offset = 0
        for section in next {
            locations[section.id] = (offset, section.text)
            offset += section.text.utf8.count
        }
        var pending = ArraySlice(blocks)
        var translated: [PrivateBlock] = []
        var previousOffset = 0
        var precedingEnd = 0
        for (index, section) in previous.enumerated() {
            let end = previousOffset + section.text.utf8.count
            while let block = pending.first,
                  block.offset < end || index == previous.count - 1 || (block.offset == end && !section.text.isEmpty) {
                var destination = precedingEnd
                if let (start, changed) = locations[section.id] {
                    let relative = block.offset - previousOffset
                    destination = start + Self.mapOffset(relative, from: section.text, to: changed)
                }
                translated.append(.init(offset: destination, text: block.text))
                pending = pending.dropFirst()
            }
            if let (start, changed) = locations[section.id] { precedingEnd = start + changed.utf8.count }
            previousOffset = end
        }
        return inserting(translated, into: updated)
    }

    private func inserting(_ blocks: [PrivateBlock], into text: String) -> String {
        let bytes = Data(text.utf8)
        var output = Data()
        var cursor = 0
        for block in blocks.enumerated().sorted(by: {
            ($0.element.offset, $0.offset) < ($1.element.offset, $1.offset)
        }).map(\.element) {
            let offset = min(block.offset, bytes.count)
            output.append(bytes[cursor..<offset])
            output.append(contentsOf: block.text.utf8)
            cursor = offset
        }
        output.append(bytes[cursor...])
        return String(decoding: output, as: UTF8.self)
    }

    private static func mapOffset(_ offset: Int, from previous: String, to updated: String) -> Int {
        let old = Data(previous.utf8)
        let new = Data(updated.utf8)
        guard old != new else { return offset }
        let left = old[..<offset]
        let right = old[offset...]
        if !right.isEmpty, let range = new.range(of: right),
           new[range.upperBound...].range(of: right) == nil { return range.lowerBound }
        if !left.isEmpty, let range = new.range(of: left),
           new[range.upperBound...].range(of: left) == nil { return range.upperBound }
        // The surrounding text changed. Preserve the position by line
        // within the same heading and stay on a UTF-8 boundary.
        let line = left.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
        if line == 0 { return 0 }
        var count = 0
        for (index, byte) in new.enumerated() where byte == 10 {
            count += 1
            if count == line { return index + 1 }
        }
        return new.count
    }

    struct Merge {
        let order: [String]
        let selected: [String: String]
        let conflicts: [DeviceSyncLibrarySectionConflict]

        func text(choices: [String: DeviceSyncLibrarySectionChoice] = [:]) throws -> String {
            var output = selected
            for conflict in conflicts {
                guard let choice = choices[conflict.id] else { throw DeviceSyncLibraryError.conflict }
                output[conflict.id] = choice == .local ? conflict.local : conflict.remote
            }
            return order.compactMap { output[$0] }.joined()
        }
    }

    static func merge(base: String?, local: String, remote: String) -> Merge {
        let ancestor = sections(base ?? "")
        let ours = sections(local)
        let theirs = sections(remote)
        let origin = Dictionary(uniqueKeysWithValues: ancestor.map { ($0.id, $0) })
        let left = Dictionary(uniqueKeysWithValues: ours.map { ($0.id, $0) })
        let right = Dictionary(uniqueKeysWithValues: theirs.map { ($0.id, $0) })
        var selected: [String: String] = [:]
        var conflicts: [DeviceSyncLibrarySectionConflict] = []
        let baseOrder = ancestor.map(\.id)
        let localOrder = ours.map(\.id)
        let remoteOrder = theirs.map(\.id)
        let common = Set(baseOrder).intersection(localOrder).intersection(remoteOrder)
        let localMoved = baseOrder.filter(common.contains) != localOrder.filter(common.contains)
        let remoteMoved = baseOrder.filter(common.contains) != remoteOrder.filter(common.contains)
        let preferRemote = !localMoved && remoteMoved
        let order = addingMissing(preferRemote ? localOrder : remoteOrder, to: preferRemote ? remoteOrder : localOrder)
        for id in order {
            let original = origin[id]?.text
            let local = left[id]?.text
            let remote = right[id]?.text
            if bytesEqual(local, remote) { selected[id] = local }
            else if base != nil, bytesEqual(local, original) { selected[id] = remote }
            else if base != nil, bytesEqual(remote, original) { selected[id] = local }
            else {
                conflicts.append(.init(id: id, title: (left[id] ?? right[id])?.title, ancestor: original,
                                       local: local, remote: remote))
            }
        }
        return Merge(order: order, selected: selected, conflicts: conflicts)
    }

    private static func bytesEqual(_ left: String?, _ right: String?) -> Bool {
        left.map { Data($0.utf8) } == right.map { Data($0.utf8) }
    }

    private static func addingMissing(_ additions: [String], to ordered: [String]) -> [String] {
        var result = ordered
        var tail: String?
        for id in additions {
            if !result.contains(id) {
                let index = tail.flatMap { result.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
                result.insert(id, at: index)
            }
            tail = id
        }
        return result
    }

    /// ATX and Setext headings outside fenced code. Nested, repeated names
    /// have distinct section IDs. Keep every source line byte for byte.
    static func sections(_ text: String) -> [Section] {
        let lines = text.utf8.split(separator: 10, omittingEmptySubsequences: false)
        var sections = [Section(id: "", title: nil, text: "")]
        var parents: [(level: Int, id: String)] = []
        var counts: [String: Int] = [:]
        var fence: (Character, Int)?
        var index = 0
        while index < lines.count {
            let raw = String(decoding: lines[index], as: UTF8.self)
            var fullLine = raw + (index + 1 < lines.count ? "\n" : "")
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let indent = raw.prefix(while: { $0 == " " }).count
            var heading: (Int, String)?
            if indent < 4, let first = line.first, first == "`" || first == "~" {
                let count = line.prefix(while: { $0 == first }).count
                if count >= 3 {
                    if let current = fence {
                        if current.0 == first && count >= current.1 && count == line.count { fence = nil }
                    } else { fence = (first, count) }
                }
            } else if fence == nil, indent < 4 {
                let count = line.prefix(while: { $0 == "#" }).count
                if (1...6).contains(count), line.dropFirst(count).first?.isWhitespace ?? true {
                    heading = (count, line.dropFirst(count).trimmingCharacters(in: .whitespaces))
                } else if !line.isEmpty, !line.hasPrefix("#"), index + 1 < lines.count {
                    let underline = String(decoding: lines[index + 1], as: UTF8.self)
                    let trimmed = underline.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let character = trimmed.first, character == "=" || character == "-",
                       trimmed.allSatisfy({ $0 == character }), underline.prefix(while: { $0 == " " }).count < 4 {
                        heading = (character == "=" ? 1 : 2, line)
                        index += 1
                        fullLine += underline + (index + 1 < lines.count ? "\n" : "")
                    }
                }
            }
            if let (level, title) = heading {
                while parents.last.map({ $0.level >= level }) == true { parents.removeLast() }
                let key = (parents.last?.id ?? "") + "/\(level):\(title.utf8.count):" + title
                counts[key, default: 0] += 1
                let id = key + "#\(counts[key, default: 0])"
                parents.append((level, id))
                sections.append(Section(id: id, title: title, text: fullLine))
            } else {
                sections[sections.count - 1].text += fullLine
            }
            index += 1
        }
        return sections
    }
}

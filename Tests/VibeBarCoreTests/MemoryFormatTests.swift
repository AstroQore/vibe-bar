import XCTest
@testable import VibeBarCore

final class MemoryFrontMatterTests: XCTestCase {
    private let sample = """
        ---
        id: 01JD0000000000000000000001
        # a comment the user wrote
        title: "Quoted: title"
        kind: fact
        custom_key: {nested: map, of: things}
        tags: [alpha, 'beta gamma', "delta"]
        evidence:
          - first item
          - "second: item"
        pinned: true
        notes: |
          a block scalar
          spanning lines
        odd line without colon
        ---
        # Body

        Text with [[link]].
        """

    func testUnmodifiedRoundTripIsByteExact() {
        for text in [sample, sample.replacingOccurrences(of: "\n", with: "\r\n"), "No front matter at all.\n", "", "---\n---\nbody", "\u{FEFF}" + sample] {
            XCTAssertEqual(MemoryNoteDocument(text: text).render(), text)
        }
    }

    func testParsesScalarsListsBooleansAndKeepsRaw() {
        let document = MemoryNoteDocument(text: sample)
        XCTAssertEqual(document.string("title"), "Quoted: title")
        XCTAssertEqual(document.value("tags"), .list(["alpha", "beta gamma", "delta"]))
        XCTAssertEqual(document.value("evidence"), .list(["first item", "second: item"]))
        XCTAssertEqual(document.value("pinned"), .bool(true))
        if case .raw = document.value("custom_key") {} else { XCTFail("flow map should stay raw") }
        if case .raw = document.value("notes") {} else { XCTFail("block scalar should stay raw") }
        XCTAssertEqual(document.unparsedLineCount, 1)
        XCTAssertEqual(document.keys, ["id", "title", "kind", "custom_key", "tags", "evidence", "pinned", "notes"])
        XCTAssertTrue(document.body.hasPrefix("# Body"))
    }

    func testSettingOneKeyLeavesEveryOtherLineAlone() {
        let document = MemoryNoteDocument(text: sample)
        let updated = document.setting("kind", to: .string("decision")).render()
        let before = sample.components(separatedBy: "\n")
        let after = updated.components(separatedBy: "\n")
        XCTAssertEqual(before.count, after.count)
        let changed = zip(before, after).filter { $0 != $1 }
        XCTAssertEqual(changed.count, 1)
        XCTAssertEqual(changed.first?.1, "kind: decision")
    }

    func testQuoteStyleAndBlockListArePreserved() {
        let document = MemoryNoteDocument(text: sample)
            .setting("title", to: .string("New title"))
            .setting("evidence", to: .list(["first item", "second: item", "third"]))
        let text = document.render()
        XCTAssertTrue(text.contains("title: \"New title\""))
        XCTAssertTrue(text.contains("evidence:\n  - first item\n  - \"second: item\"\n  - third\n"))
        XCTAssertTrue(text.contains("custom_key: {nested: map, of: things}"))
        XCTAssertTrue(text.contains("# a comment the user wrote"))
        XCTAssertTrue(text.contains("odd line without colon"))
        XCTAssertTrue(text.contains("notes: |\n  a block scalar\n  spanning lines"))
    }

    func testNewKeyIsAppendedAndCRLFKept() {
        let crlf = sample.replacingOccurrences(of: "\n", with: "\r\n")
        let text = MemoryNoteDocument(text: crlf).setting("verified", to: .string("2026-11-30")).render()
        XCTAssertTrue(text.contains("verified: 2026-11-30\r\n---\r\n"))
        XCTAssertFalse(text.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
    }

    func testNoteWithoutFrontMatterGainsOne() {
        let text = MemoryNoteDocument(text: "Just text\n").setting("status", to: .string("archived")).render()
        XCTAssertEqual(text, "---\nstatus: archived\n---\nJust text\n")
    }

    func testRenderedValuesParseBack() {
        let values: [String] = ["plain", "has: colon", "#hash", "true", "123", "[[wiki]]", "quote \" inside", "multi\nline", "中文"]
        for value in values {
            let text = MemoryNoteDocument.compose(fields: [("k", .string(value)), ("l", .list([value, "x"]))], body: "")
            let parsed = MemoryNoteDocument(text: text)
            XCTAssertEqual(parsed.value("k"), .string(value), value)
            XCTAssertEqual(parsed.value("l"), .list([value, "x"]), value)
        }
    }

    func testParserReportsNonConformingNotesWithoutFixing() {
        let text = "---\nid: nope\nkind: thing\nstatus: superseded\nscope: project:demo\n---\nbody"
        let note = MemoryNoteParser.parse(relativePath: "notes/x.md", text: text, folderClass: .normal)
        let codes = Set(note.issues.map(\.code))
        XCTAssertTrue(codes.isSuperset(of: [.invalidID, .invalidValue, .missingKey, .scopeWithoutHub, .supersededWithoutLink]))
        XCTAssertEqual(note.title, "x")
        let plain = MemoryNoteParser.parse(relativePath: "loose.md", text: "# Heading\n\nbody", folderClass: .normal)
        XCTAssertEqual(plain.issues.first?.code, .noFrontMatter)
        XCTAssertEqual(plain.title, "Heading")
    }

    func testULID() {
        let id = MemoryULID.make(date: MemoryTestVault.fixedNow)
        XCTAssertEqual(id.count, 26)
        XCTAssertTrue(MemoryULID.isValid(id))
        XCTAssertFalse(MemoryULID.isValid("not-a-ulid"))
        XCTAssertTrue(MemoryULID.isValid(MemoryTestVault.ulid(7)))
        XCTAssertNotEqual(MemoryULID.make(date: MemoryTestVault.fixedNow), id)
    }

    func testTimestampsCarryOffset() {
        let clock = MemoryClock(timeZone: TimeZone(identifier: "Asia/Shanghai")!, now: { MemoryTestVault.fixedNow })
        XCTAssertEqual(clock.timestamp(), "2026-11-30T20:00:00+08:00")
        XCTAssertEqual(clock.day(), "2026-11-30")
        XCTAssertEqual(clock.parse("2026-11-30T20:00:00+08:00"), MemoryTestVault.fixedNow)
    }
}

final class MemoryMarkdownTests: XCTestCase {
    func testWikilinksAndAliases() {
        let body = """
            See [[vibe-bar]], [[notes/2026/x.md|the x note]], [[hub#State|alias]] and ![[image.png]].
            `[[not a link]]`
            ```
            [[also not]]
            ```
            """
        let links = MemoryMarkdown.wikilinks(in: body)
        XCTAssertEqual(links.map(\.key), ["vibe-bar", "x", "hub", "image.png"])
        XCTAssertEqual(links[1].alias, "the x note")
        XCTAssertEqual(links[2].heading, "State")
        XCTAssertTrue(links[3].isEmbed)
        XCTAssertEqual(MemoryMarkdown.frontMatterLink("[[vibe-bar]]")?.key, "vibe-bar")
    }

    func testChunksSplitOnHeadingsThenParagraphsAndNeverExceedTarget() {
        let paragraph = String(repeating: "word ", count: 100)  // 500 chars
        let body = "# Title\n\nintro\n\n## A\n\n\(paragraph)\n\n\(paragraph)\n\n\(paragraph)\n\n## B\n\n```\ncode\n\nmore code\n```\n"
        let chunks = MemoryMarkdown.chunks(body: body, target: 1_200)
        XCTAssertEqual(chunks.first?.heading, "Title")
        XCTAssertTrue(chunks.allSatisfy { $0.text.count <= 1_200 })
        XCTAssertEqual(chunks.filter { $0.heading == "Title › A" }.count, 2)
        XCTAssertTrue(chunks.contains { $0.heading == "Title › B" && $0.text.contains("code\n\nmore code") })
        let long = String(repeating: "x", count: 3_000)
        let split = MemoryMarkdown.chunks(body: long, target: 1_200)
        XCTAssertEqual(split.map(\.text.count), [1_200, 1_200, 600])
    }

    func testManagedBlockReplacementTouchesOnlyTheInterior() {
        let body = "User intro\n\(MemoryMarkdown.managedBlockBegin)\nold\n\(MemoryMarkdown.managedBlockEnd)\nUser outro\n"
        let replaced = MemoryMarkdown.replacingManagedBlock(in: body, with: "new line")!
        XCTAssertEqual(replaced, "User intro\n\(MemoryMarkdown.managedBlockBegin)\nnew line\n\(MemoryMarkdown.managedBlockEnd)\nUser outro\n")
        XCTAssertNil(MemoryMarkdown.replacingManagedBlock(in: "no markers", with: "x"))
        XCTAssertEqual(MemoryMarkdown.managedBlock(in: replaced), "new line")
    }

    func testSectionsAndOpenTasks() {
        let body = "# T\n\n## Setup\n\nstep\n\n### Sub\n\ndeep\n\n## Other\n\n- [ ] open one\n- [x] done\n"
        XCTAssertEqual(MemoryMarkdown.section(named: "setup", in: body), "## Setup\n\nstep\n\n### Sub\n\ndeep")
        XCTAssertNil(MemoryMarkdown.section(named: "missing", in: body))
        XCTAssertEqual(MemoryMarkdown.openTasks(in: body), ["open one"])
    }

    func testFileNamesAndSlugs() {
        XCTAssertEqual(MemoryVaultPaths.kebab("Use RealHomeDirectory, always!"), "use-realhomedirectory-always")
        XCTAssertEqual(MemoryVaultPaths.kebab("中文 标题"), "中文-标题")
        XCTAssertEqual(MemoryVaultPaths.noteFileName(day: "2026-11-30", title: "A b", suffix: "0f3a"), "2026-11-30-a-b-0f3a.md")
        XCTAssertEqual(
            Array(MemoryVaultPaths.candidateSlugs(forWorkingDirectory: "/Users/example/Code/vibe-bar/.agents/worktrees/memory").prefix(4)),
            ["memory", "worktrees", "agents", "vibe-bar"]
        )
    }
}

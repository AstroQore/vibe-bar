import XCTest
@testable import VibeBarCore

final class SkillListIndexTests: XCTestCase {
    private func skill(_ directory: String, repo: String? = nil, description: String? = nil,
                       apps: [SkillAppTarget] = [], missing: Bool = false) -> Skill {
        let id: SkillID = repo
            .flatMap { slug -> SkillID? in
                let parts = slug.split(separator: "/").map(String.init)
                return .repo(owner: parts[0], repo: parts[1], directory: directory)
            } ?? .local(directory: directory)
        var skill = Skill(
            id: id,
            name: directory,
            description: description,
            directory: directory,
            installedAt: Date(timeIntervalSince1970: 0),
            apps: Dictionary(uniqueKeysWithValues: apps.map { ($0, SkillMaterialization(method: .symlink)) })
        )
        skill.sharedDirectoryMissing = missing
        return skill
    }

    func testGroupsBySourceRepositoriesFirstAndSortsByName() {
        let index = SkillListIndex(skills: [
            skill("zeta"),
            skill("pdf", repo: "anthropics/skills"),
            skill("docx", repo: "anthropics/skills"),
            skill("alpha"),
            skill("wrangler", repo: "cloudflare/skills"),
        ], discovered: [], builtIns: [])

        let sections = index.sections(query: "", includeBuiltIns: false)

        XCTAssertEqual(sections.groups.map(\.kind), [
            .repository("anthropics/skills"), .repository("cloudflare/skills"), .local,
        ])
        XCTAssertEqual(sections.groups[0].skills.map(\.name), ["docx", "pdf"])
        XCTAssertEqual(sections.groups[2].skills.map(\.name), ["alpha", "zeta"])
        XCTAssertEqual(sections.groups[0].webURL?.absoluteString, "https://github.com/anthropics/skills")
        XCTAssertNil(sections.groups[2].webURL)
        XCTAssertEqual(sections.installed.map(\.name), ["docx", "pdf", "wrangler", "alpha", "zeta"])
    }

    func testRepositorySlugsDifferingOnlyInCaseAreOneGroup() {
        let index = SkillListIndex(skills: [
            skill("pdf", repo: "Anthropics/skills"),
            skill("docx", repo: "anthropics/skills"),
            skill("xlsx", repo: "anthropics/skills"),
            skill("wrangler", repo: "cloudflare/skills"),
        ], discovered: [], builtIns: [])

        let groups = index.sections(query: "", includeBuiltIns: false).groups

        XCTAssertEqual(groups.count, 2)
        // The most common spelling names the group; identity is case-free.
        XCTAssertEqual(groups[0].kind, .repository("anthropics/skills"))
        XCTAssertEqual(groups[0].id, "repo:anthropics/skills")
        XCTAssertEqual(groups[0].skills.map(\.name), ["docx", "pdf", "xlsx"])
        XCTAssertEqual(groups[0].totalCount, 3)
        XCTAssertEqual(Set(groups.map(\.id)).count, groups.count, "group identities stay unique")

        // A tie keeps the spelling seen first.
        let tie = SkillListIndex(skills: [
            skill("a", repo: "Owner/Pack"),
            skill("b", repo: "owner/pack"),
        ], discovered: [], builtIns: [])
        XCTAssertEqual(tie.sections(query: "", includeBuiltIns: false).groups.map(\.kind), [.repository("Owner/Pack")])
    }

    func testFilterMatchesNameDescriptionAndRepositoryCaseInsensitively() {
        let index = SkillListIndex(skills: [
            skill("pdf", repo: "anthropics/skills", description: "Read PDF forms"),
            skill("docx", repo: "anthropics/skills"),
            skill("notes", description: "Keeps a PDF log"),
        ], discovered: [], builtIns: [])

        let byDescription = index.sections(query: "  pdf ", includeBuiltIns: false)
        XCTAssertEqual(byDescription.installed.map(\.name), ["pdf", "notes"])
        // A filtered group still knows its full size, for "1 of 2".
        XCTAssertEqual(byDescription.groups.first?.skills.count, 1)
        XCTAssertEqual(byDescription.groups.first?.totalCount, 2)

        let byRepository = index.sections(query: "ANTHROPICS/", includeBuiltIns: false)
        XCTAssertEqual(byRepository.installed.map(\.name), ["docx", "pdf"])

        XCTAssertTrue(index.sections(query: "nothing-matches", includeBuiltIns: false).isEmpty)
    }

    func testGroupCountsWhatEachHarnessSeesAndSkipsMissingRows() {
        let index = SkillListIndex(skills: [
            skill("a", apps: [.claude]),
            skill("b", apps: [.claude]),
            skill("c", apps: [.claude], missing: true),
        ], discovered: [], builtIns: [])

        let group = try? XCTUnwrap(index.sections(query: "", includeBuiltIns: false).groups.first)

        XCTAssertEqual(group?.actionableCount, 2)
        XCTAssertEqual(group?.visibleCounts[.claude], 2)
        // Codex reads the shared root itself: every present row counts.
        XCTAssertEqual(group?.visibleCounts[.codex], 2)
        XCTAssertEqual(group?.skills.count, 3, "a missing row is still listed")
    }

    /// The page re-derives its list from this on every filter change and
    /// every inventory change. With the largest library seen in the field
    /// (several hundred skills), building the index and answering a burst of
    /// keystrokes has to stay far below one frame per keystroke; the bound is
    /// generous so a busy CI machine does not flake.
    func testThreeHundredSkillsIndexAndFilterQuickly() {
        let skills = (0..<300).map { number in
            skill(
                "skill-\(number)",
                repo: number % 3 == 0 ? "owner\(number % 7)/pack" : nil,
                description: "Use when you need to handle case \(number) in a project.",
                apps: [.claude, .grok, .gemini]
            )
        }
        let start = CFAbsoluteTimeGetCurrent()
        let index = SkillListIndex(skills: skills, discovered: [], builtIns: [])
        var shown = 0
        for query in ["s", "sk", "ski", "skil", "skill", "skill-", "skill-1", "skill-12", "case 7", ""] {
            shown += index.sections(query: query, includeBuiltIns: true).installedCount
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertGreaterThan(shown, 300)
        XCTAssertLessThan(elapsed, 1.0, "index + 10 filters over 300 skills took \(elapsed)s")
    }
}

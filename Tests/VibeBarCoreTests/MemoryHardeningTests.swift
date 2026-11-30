import XCTest
@testable import VibeBarCore

/// Review findings deferred from PR 474, fixed before a real vault is bound:
/// the generator claim, link checks on merged evidence and reference links,
/// front-matter delimiters, the Workbench preview and the MCP availability
/// while a configured binding opens.
final class MemoryHardeningTests: XCTestCase {
    private typealias V = MemoryTestVault

    private static let me = "00000000-0000-4000-8000-000000000001"
    private static let otherMac = "00000000-0000-4000-8000-000000000002"

    private static func config(generator: String? = nil, claimedAt: String? = nil, claim: String? = nil) -> String {
        var fields = [#""format": 2"#, #""restricted": ["company"]"#, #""timezone": "Asia/Shanghai""#]
        if let generator { fields.append(#""generator": "\#(generator)""#) }
        if let claimedAt { fields.append(#""generatorClaimedAt": "\#(claimedAt)""#) }
        if let claim { fields.append(#""generatorClaim": "\#(claim)""#) }
        return "{" + fields.joined(separator: ", ") + "}"
    }

    /// An engine for `device` with its own sidecar, as on another Mac
    /// sharing the synced vault.
    private func mac(_ vault: V, device: String, now: Date, sidecar: String) throws -> MemoryEngine {
        try MemoryEngine(configuration: MemoryEngineConfiguration(
            vaultID: vault.vaultID, vaultRoot: vault.root,
            sidecarDirectory: vault.base.appendingPathComponent(sidecar, isDirectory: true),
            deviceID: device, now: { now }, pressure: .never
        ))
    }

    private func generator(_ vault: V) -> MemoryVaultConfig? {
        MemoryVaultConfig(data: Data(vault.read("_system/memory.json").utf8))
    }

    // MARK: 1 — the generator claim

    func testMaintenanceClaimsOnlyAnUnclaimedVault() async throws {
        let vault = try V(config: Self.config())
        let engine = try mac(vault, device: Self.me, now: V.fixedNow, sidecar: "a")
        _ = await engine.runMaintenance(briefEnabled: true)
        let claimed = try XCTUnwrap(generator(vault))
        XCTAssertEqual(claimed.generator, Self.me, "an unclaimed vault is claimed")
        XCTAssertEqual(claimed.generatorClaim, MemoryGeneratorRule.auto)
        XCTAssertNotNil(claimed.generatorClaimedAt)
        XCTAssertTrue(vault.read("_system/memory.json").contains("\"restricted\""), "other keys survive")

        // Another Mac holds it: never taken, no brief written here.
        let held = try V(config: Self.config(generator: Self.otherMac, claimedAt: "2026-11-01T00:00:00Z", claim: "auto"))
        let before = held.read("_system/memory.json")
        let other = try mac(held, device: Self.me, now: V.fixedNow, sidecar: "a")
        let report = await other.runMaintenance(briefEnabled: true, force: true)
        XCTAssertEqual(held.read("_system/memory.json"), before, "another Mac's claim is left alone")
        XCTAssertFalse(report.briefWritten)
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.url("_system/BRIEF.md").path))
        let isGenerator = await other.isGenerator
        XCTAssertFalse(isGenerator)
    }

    func testClaimIsDecidedOnTheFileAsItIsWhenWritten() async throws {
        let vault = try V(config: Self.config())
        let engine = try mac(vault, device: Self.me, now: V.fixedNow, sidecar: "a")
        // Between deciding and writing, the other Mac's claim syncs in.
        let otherClaim = Self.config(generator: Self.otherMac, claimedAt: "2026-11-30T11:00:00Z", claim: "auto")
        let root = vault.root
        await engine.setConfigWriteHook {
            try? Data(otherClaim.utf8).write(to: root.appendingPathComponent("_system/memory.json"))
        }
        _ = await engine.runMaintenance(briefEnabled: true)
        await engine.setConfigWriteHook(nil)
        XCTAssertEqual(generator(vault)?.generator, Self.otherMac, "the changed file is decided again, and kept")
        let isGenerator = await engine.isGenerator
        XCTAssertFalse(isGenerator)
    }

    func testTwoAutomaticClaimsConvergeOnTheEarlierOne() async throws {
        let vault = try V(config: Self.config())
        let unclaimed = vault.read("_system/memory.json")
        let early = V.fixedNow
        let late = V.fixedNow.addingTimeInterval(90)
        let macA = try mac(vault, device: Self.me, now: early, sidecar: "a")
        let macB = try mac(vault, device: Self.otherMac, now: late, sidecar: "b")

        // Both read an unclaimed vault before either claim synced.
        _ = await macA.runMaintenance(briefEnabled: false)
        try vault.write("_system/memory.json", unclaimed)
        _ = await macB.runMaintenance(briefEnabled: false)
        XCTAssertEqual(generator(vault)?.generator, Self.otherMac, "sync kept the later write")

        // A reads B's later claim and re-asserts its earlier one; B, reading
        // that, yields. Further passes change nothing.
        _ = await macA.runMaintenance(briefEnabled: false)
        XCTAssertEqual(generator(vault)?.generator, Self.me)
        _ = await macB.runMaintenance(briefEnabled: false)
        XCTAssertEqual(generator(vault)?.generator, Self.me)
        let settled = vault.read("_system/memory.json")
        _ = await macA.runMaintenance(briefEnabled: false)
        _ = await macB.runMaintenance(briefEnabled: false)
        XCTAssertEqual(vault.read("_system/memory.json"), settled, "converged")
        let aHolds = await macA.isGenerator
        let bHolds = await macB.isGenerator
        XCTAssertTrue(aHolds)
        XCTAssertFalse(bHolds)

        // The other sync outcome (A's write kept): B simply yields.
        let second = try V(config: Self.config())
        let a2 = try mac(second, device: Self.me, now: early, sidecar: "a")
        let b2 = try mac(second, device: Self.otherMac, now: late, sidecar: "b")
        let blank = second.read("_system/memory.json")
        _ = await b2.runMaintenance(briefEnabled: false)
        let bClaim = second.read("_system/memory.json")
        try second.write("_system/memory.json", blank)
        _ = await a2.runMaintenance(briefEnabled: false)
        XCTAssertNotEqual(second.read("_system/memory.json"), bClaim)
        _ = await b2.runMaintenance(briefEnabled: false)
        XCTAssertEqual(generator(second)?.generator, Self.me)
    }

    func testOnlyAnExplicitTakeoverReplacesAnotherClaim() async throws {
        let vault = try V(config: Self.config())
        let macA = try mac(vault, device: Self.me, now: V.fixedNow, sidecar: "a")
        let macB = try mac(vault, device: Self.otherMac, now: V.fixedNow.addingTimeInterval(3_600), sidecar: "b")
        _ = await macA.runMaintenance(briefEnabled: false)
        XCTAssertEqual(generator(vault)?.generator, Self.me)

        try await macB.takeOverGenerator()
        XCTAssertEqual(generator(vault)?.generator, Self.otherMac)
        XCTAssertEqual(generator(vault)?.generatorClaim, MemoryGeneratorRule.takeover)
        // A's earlier automatic claim does not stand against a takeover.
        _ = await macA.runMaintenance(briefEnabled: false)
        XCTAssertEqual(generator(vault)?.generator, Self.otherMac)
        let aHolds = await macA.isGenerator
        XCTAssertFalse(aHolds)
    }

    // MARK: 2 — merged evidence is checked where it lands

    func testSameFactEvidenceIsCheckedFromTheExistingNotesFolder() async throws {
        let vault = try V()
        let statement = "The deploy window is Tuesday morning."
        try vault.write("company/hubs/acme.md", V.note(id: V.ulid(1), title: "Acme", kind: "hub", scope: "company", body: "# Acme\n"))
        try vault.write("notes/old.md", V.note(id: V.ulid(2), title: statement, body: "# \(statement)\n\n\(statement)\n"))
        let engine = try vault.engine()
        await engine.reconcile()
        let before = vault.read("notes/old.md")

        let result = await engine.save(MemorySaveRequest(text: statement, evidence: ["[Acme](../company/hubs/acme.md)"], scope: "global"))
        XCTAssertEqual(result.action, .refused, result.message)
        XCTAssertTrue(result.message.contains("segregated domain 'company'"), result.message)
        XCTAssertEqual(vault.read("notes/old.md"), before, "nothing appended")

        let fine = await engine.save(MemorySaveRequest(text: statement, evidence: ["ran the deploy check"], scope: "global"))
        XCTAssertEqual(fine.action, .merged, fine.message)
    }

    // MARK: 3 — reference-style links

    func testReferenceStyleLinksAreChecked() async throws {
        XCTAssertEqual(MemoryMarkdown.referenceDefinitionTargets(in: "[a]:\n   company/x.md\n[b]: <y.md>"), ["company/x.md", "y.md"])
        XCTAssertEqual(MemoryMarkdown.referenceDefinitionTargets(in: "> [a]:\n> <company/x.md>"), ["company/x.md"])
        let vault = try V()
        try vault.write("company/hubs/acme.md", V.note(id: V.ulid(1), title: "Acme", kind: "hub", scope: "company", body: "# Acme\n"))
        let engine = try vault.engine()
        await engine.reconcile()
        let before = vault.markdownFiles()

        let refused: [MemorySaveRequest] = [
            MemorySaveRequest(text: "See [the plan][acme].\n\n[acme]: company/hubs/acme.md", scope: "global"),
            MemorySaveRequest(text: "See [acme][].\n\n[acme]: <company/hubs/acme.md> \"Plan\"", scope: "global"),
            MemorySaveRequest(text: "See [acme].\n\n> [acme]: ../../company/hubs/acme.md#Plan", scope: "global"),
            MemorySaveRequest(text: "See [the plan][p].", why: "[p]: company/hubs/acme.md", scope: "global"),
            MemorySaveRequest(text: "Plain text.", evidence: ["[p]: company/hubs/acme%2Emd"], scope: "global"),
            // The destination may follow the colon on the next line.
            MemorySaveRequest(text: "See [the plan][acme].\n\n[acme]:\n  company/hubs/acme.md", scope: "global"),
            MemorySaveRequest(text: "See [acme].\n\n> [acme]:\n> <company/hubs/acme.md> \"Plan\"", scope: "global")
        ]
        for request in refused {
            let result = await engine.save(request)
            XCTAssertEqual(result.action, .refused, request.text)
            XCTAssertTrue(result.message.contains("segregated domain 'company'"), result.message)
        }
        XCTAssertEqual(vault.markdownFiles(), before)

        let kept: [MemorySaveRequest] = [
            MemorySaveRequest(text: "Docs at [site][s].\n\n[s]: https://example.com/acme", scope: "global"),
            MemorySaveRequest(text: "Example only:\n\n```\n[acme]: company/hubs/acme.md\n```", scope: "global")
        ]
        for request in kept {
            let result = await engine.save(request)
            XCTAssertEqual(result.action, .created, result.message)
        }
    }

    // MARK: 4 — front-matter delimiters start in column 0

    private static let blockScalarNote = """
        ---
        id: 01JD0000000000000000000001
        kind: fact
        title: Release checklist
        status: active
        scope: global
        notes: |
          Paste the template:
          ---
          ...


          and keep the blank lines.
        # a comment the user keeps
        tags: [release]
        ---
        # Release checklist

        Body text.

        """

    func testIndentedDelimitersInsideABlockScalarAreContent() throws {
        for crlf in [false, true] {
            let text = crlf ? Self.blockScalarNote.replacingOccurrences(of: "\n", with: "\r\n") : Self.blockScalarNote
            let document = MemoryNoteDocument(text: text)
            XCTAssertEqual(document.value("tags"), .list(["release"]), "the real closing delimiter was found")
            XCTAssertEqual(document.render(), text)
            let archived = document.setting("status", to: .string("archived")).render()
            let expected = text.replacingOccurrences(of: "status: active", with: "status: archived")
            XCTAssertEqual(Array(archived.utf8), Array(expected.utf8), "only the status line changes, byte for byte")
            let added = document.setting("verified", to: .string("2026-11-30")).render()
            let newline = crlf ? "\r\n" : "\n"
            XCTAssertEqual(added, text.replacingOccurrences(of: "tags: [release]" + newline, with: "tags: [release]" + newline + "verified: 2026-11-30" + newline))
        }
        // An indented opening line is not front matter.
        XCTAssertFalse(MemoryNoteDocument(text: "  ---\nkey: value\n---\nbody\n").hasFrontMatter)
    }

    func testForgetKeepsTheRestOfTheUsersYAMLByteForByte() async throws {
        // `status` after the block scalar: a delimiter misread inside the
        // scalar would hide it, and the new value would land in the scalar.
        let note = Self.blockScalarNote
            .replacingOccurrences(of: "status: active\n", with: "")
            .replacingOccurrences(of: "tags: [release]\n", with: "tags: [release]\nstatus: active\n")
        let vault = try V()
        try vault.write("notes/checklist.md", note)
        let engine = try vault.engine()
        await engine.reconcile()
        let result = await engine.forget(handle: "01JD0000000000000000000001", why: "done")
        XCTAssertEqual(result.action, .archived, result.message)
        XCTAssertEqual(
            Array(vault.read("notes/checklist.md").utf8),
            // The reason (`why`) is kept as archived_reason, appended after the last key.
            Array(note.replacingOccurrences(of: "status: active", with: "status: archived\narchived_reason: done").utf8)
        )
    }

    // MARK: 5 — only the latest preview read publishes

    func testOnlyTheLatestPreviewRequestPublishes() {
        var requests = MemoryLatestRequest()
        let slowOld = requests.begin()
        let current = requests.begin()
        XCTAssertFalse(requests.accepts(slowOld), "a slower read for the previous selection lands late")
        XCTAssertTrue(requests.accepts(current))
        requests.invalidate()
        XCTAssertFalse(requests.accepts(current), "an engine change drops reads in flight")
    }

    // MARK: 6 — a configured binding reports "opening", with instructions

    func testConfiguredBindingReportsOpeningNotUnbound() async {
        let binding = MemoryVaultBindingSettings(vaultID: "a1b2c3d4e5f60718", path: "/Users/example/Vault")
        let policy = MemoryMCPPolicy(allowWriteTools: false)
        func reason(_ availability: MemoryMCPAvailability) -> String? {
            if case let .opening(why) = availability { return why }
            return nil
        }
        let launch = MemoryEngineGate.availability(engine: nil, state: .unbound, binding: binding, policy: policy)
        XCTAssertNotNil(reason(launch), "configured but not yet evaluated")
        XCTAssertTrue(reason(launch)?.contains("opening") ?? false)
        if case .unavailable = MemoryEngineGate.availability(engine: nil, state: .unbound, binding: nil, policy: policy) {} else {
            XCTFail("no binding: unavailable")
        }
        // Rebound to another vault: the old vault's state is not the answer.
        let old = MemoryVaultCandidate(id: "0718a1b2c3d4e5f6", path: "/Users/example/Old", lastOpened: nil, isOpen: false)
        XCTAssertNotNil(reason(MemoryEngineGate.availability(
            engine: nil, state: .ready(old, MemoryVaultConfig()), binding: binding, policy: policy
        )))

        let opening = MemoryMCPSurface { .opening("The bound vault is still opening. Try again in a moment.") }
        let instructions = await opening.instructions()
        XCTAssertEqual(instructions, MemoryMCPSurface.instructions)
        let unbound = MemoryMCPSurface { .unavailable("No Obsidian vault is bound.") }
        let none = await unbound.instructions()
        XCTAssertNil(none)
    }

    // MARK: 7 — the Memory page appearing while paused

    func testMemoryPageAppearingWhilePausedKeepsTheEngine() {
        let candidate = MemoryVaultCandidate(id: "a1b2c3d4e5f60718", path: "/Users/example/Vault", lastOpened: nil, isOpen: true)
        let binding = MemoryVaultBindingSettings(vaultID: candidate.id, path: candidate.path)
        let ready = MemoryBindingState.ready(candidate, MemoryVaultConfig())
        var lifecycle = MemoryEngineLifecycle()
        let first = lifecycle.beginEvaluation(of: binding)
        XCTAssertTrue(lifecycle.accepts(evaluation: first, currentBinding: binding))
        guard case let .start(_, generation) = lifecycle.adopt(ready, current: .unbound).action else {
            return XCTFail("expected a start")
        }
        XCTAssertTrue(lifecycle.opened(generation: generation))
        // A pass paused the binding (marker unreadable).
        let paused = MemoryBindingState.needsMigration(candidate, reason: "_system/memory.json could not be read")

        // Each appearance (and the Workbench refresh) evaluates again; the
        // evaluator sees whatever the marker is now.
        for seen in [paused, .initialisable(candidate), paused] {
            let ticket = lifecycle.beginEvaluation(of: binding)
            XCTAssertTrue(lifecycle.accepts(evaluation: ticket, currentBinding: binding))
            let adoption = lifecycle.adopt(seen, current: paused)
            XCTAssertEqual(adoption.action, .none, "\(seen)")
            XCTAssertTrue(lifecycle.hasEngine)
            XCTAssertTrue(lifecycle.isCurrent(generation), "no restart, so the watcher stays")
        }
        // The refresh's pass is the current engine's.
        let pass = lifecycle.beginIndexing()
        XCTAssertEqual(pass, generation)
        XCTAssertTrue(lifecycle.finishIndexing(generation: generation))
    }
}

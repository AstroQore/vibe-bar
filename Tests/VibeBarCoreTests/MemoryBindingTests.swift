import XCTest
@testable import VibeBarCore

final class MemoryBindingTests: XCTestCase {
    private func registry(_ entries: [(String, String)]) -> Data {
        let vaults = entries.map { id, path in "\"\(id)\": {\"path\": \"\(path)\", \"ts\": 1796040000000, \"open\": true}" }
        return Data("{\"vaults\": {\(vaults.joined(separator: ","))}, \"other\": 1}".utf8)
    }

    func testRegistryParsingDropsUnsafeEntries() {
        let data = registry([("abc123", "/Users/example/Vault"), ("../evil", "/tmp/x"), ("rel", "relative/path")])
        let candidates = MemoryVaultRegistry.parse(data)
        XCTAssertEqual(candidates.map(\.id), ["abc123"])
        XCTAssertEqual(candidates.first?.name, "Vault")
        XCTAssertTrue(candidates.first?.isOpen ?? false)
        XCTAssertEqual(MemoryVaultRegistry.parse(Data("not json".utf8)), [])
        XCTAssertTrue(MemoryVaultRegistry.registryURL(homeDirectory: "/Users/example").path
            .hasSuffix("Library/Application Support/obsidian/obsidian.json"))
    }

    func testBindingStateMachine() throws {
        let vault = try MemoryTestVault(initialise: false)
        let path = vault.root.path
        let candidates = MemoryVaultRegistry.parse(registry([(vault.vaultID, path)]))
        let binding = MemoryVaultBindingSettings(vaultID: vault.vaultID, path: path)

        XCTAssertEqual(MemoryBindingEvaluator.evaluate(binding: nil, registry: candidates), .unbound)
        // Empty (dot-folders do not count) → initialisable.
        try vault.write(".obsidian/workspace.md", "x")
        guard case .initialisable = MemoryBindingEvaluator.evaluate(binding: binding, registry: candidates) else {
            return XCTFail("empty vault should be initialisable")
        }
        // Notes but no marker → needs migration.
        try vault.write("Some note.md", "hello")
        guard case .needsMigration = MemoryBindingEvaluator.evaluate(binding: binding, registry: candidates) else {
            return XCTFail("vault with notes should need migration")
        }
        // Wrong format → needs migration.
        try vault.write("_system/memory.json", "{\"format\": 1}")
        guard case .needsMigration = MemoryBindingEvaluator.evaluate(binding: binding, registry: candidates) else {
            return XCTFail("format 1 should need migration")
        }
        try vault.write("_system/memory.json", "{\"format\": 2}")
        XCTAssertTrue(MemoryBindingEvaluator.evaluate(binding: binding, registry: candidates).isReady)
        // Left the registry / path changed / folder gone / outside demo home.
        XCTAssertEqual(
            MemoryBindingEvaluator.evaluate(binding: binding, registry: []),
            .missing(vaultID: vault.vaultID, path: path, reason: .notInRegistry)
        )
        let moved = MemoryVaultRegistry.parse(registry([(vault.vaultID, path + "-moved")]))
        XCTAssertEqual(
            MemoryBindingEvaluator.evaluate(binding: binding, registry: moved),
            .missing(vaultID: vault.vaultID, path: path, reason: .pathChanged)
        )
        XCTAssertEqual(
            MemoryBindingEvaluator.evaluate(binding: binding, registry: candidates, allowedRoot: "/Users/example/demo"),
            .missing(vaultID: vault.vaultID, path: path, reason: .outsideDemoHome)
        )
        try FileManager.default.removeItem(at: vault.root)
        XCTAssertEqual(
            MemoryBindingEvaluator.evaluate(binding: binding, registry: candidates),
            .missing(vaultID: vault.vaultID, path: path, reason: .pathMissing)
        )
    }

    func testDemoHomeContainmentResolvesLinksAndDotDot() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibebar-memory-demo-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let demoHome = base.appendingPathComponent("demo-home", isDirectory: true)
        let outside = base.appendingPathComponent("outside-vault", isDirectory: true)
        let inside = demoHome.appendingPathComponent("Vault", isDirectory: true)
        for folder in [outside, inside] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("_system"), withIntermediateDirectories: true)
            try Data("{\"format\": 2}".utf8).write(to: folder.appendingPathComponent("_system/memory.json"))
        }
        let link = demoHome.appendingPathComponent("linked-vault")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        func state(_ path: String) -> MemoryBindingState {
            let id = "0123456789abcdef"
            return MemoryBindingEvaluator.evaluate(
                binding: MemoryVaultBindingSettings(vaultID: id, path: path),
                registry: MemoryVaultRegistry.parse(registry([(id, path)])),
                allowedRoot: demoHome.path
            )
        }
        XCTAssertTrue(state(inside.path).isReady, "a real folder inside the demo home binds")
        for escape in [link.path, demoHome.path + "/../outside-vault", demoHome.path + "/Vault/../../outside-vault"] {
            guard case .missing(_, _, .outsideDemoHome) = state(escape) else {
                return XCTFail("\(escape) escapes the demo home")
            }
        }
        // A link that stays inside is fine, and the root may itself be a link.
        let innerLink = demoHome.appendingPathComponent("inner-link")
        try FileManager.default.createSymbolicLink(at: innerLink, withDestinationURL: inside)
        XCTAssertTrue(MemoryBindingEvaluator.isInside(innerLink.path, root: demoHome.path))
        let rootLink = base.appendingPathComponent("home-link")
        try FileManager.default.createSymbolicLink(at: rootLink, withDestinationURL: demoHome)
        XCTAssertTrue(MemoryBindingEvaluator.isInside(inside.path, root: rootLink.path))
        XCTAssertFalse(MemoryBindingEvaluator.isInside(outside.path, root: rootLink.path))
        XCTAssertFalse(MemoryBindingEvaluator.isInside(demoHome.path + "-sibling", root: demoHome.path))
    }

    func testInitialiseOnlyOnEmptyVault() throws {
        let vault = try MemoryTestVault(initialise: false)
        try vault.write(".obsidian/app.json", "{}")
        let config = try MemoryVaultInitializer.initialise(
            vaultRoot: vault.root, deviceID: vault.deviceID, timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        XCTAssertTrue(config.isFormat2)
        XCTAssertEqual(config.generator, vault.deviceID)
        XCTAssertEqual(config.restricted, ["company"])
        for folder in ["_system", "_system/views", "hubs", "notes", "user", "company", "archive"] {
            var isDirectory: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: vault.url(folder).path, isDirectory: &isDirectory) && isDirectory.boolValue, folder)
        }
        for view in MemoryVaultViews.all {
            let text = vault.read("_system/views/" + view.fileName)
            XCTAssertTrue(text.contains("views:") && text.contains("type: table") && text.contains("filters:"))
        }
        XCTAssertEqual(vault.read(".obsidian/app.json"), "{}")
        // A second initialise is refused, and so is one on a vault with notes.
        XCTAssertThrowsError(try MemoryVaultInitializer.initialise(vaultRoot: vault.root, deviceID: "x"))
        let other = try MemoryTestVault(initialise: false)
        try other.write("existing.md", "note")
        XCTAssertThrowsError(try MemoryVaultInitializer.initialise(vaultRoot: other.root, deviceID: "x"))
        XCTAssertFalse(other.exists("_system/memory.json"))
    }

    func testVaultConfigKeepsUnknownKeys() {
        let data = Data(#"{"format": 2, "restricted": ["company", ".hidden", "a/b"], "future": [1, 2], "brief": {"maxChars": 900, "style": "x"}}"#.utf8)
        var config = MemoryVaultConfig(data: data)!
        XCTAssertEqual(config.restricted, ["company"])
        XCTAssertEqual(config.briefMaxChars, 900)
        config.generator = "device"
        let round = try! JSONSerialization.jsonObject(with: config.encoded()) as! [String: Any]
        XCTAssertEqual(round["future"] as? [Int], [1, 2])
        XCTAssertEqual((round["brief"] as? [String: Any])?["style"] as? String, "x")
        XCTAssertEqual(round["generator"] as? String, "device")
        XCTAssertEqual(config.folderClass(ofRelativePath: "company/notes/x.md"), .segregated)
        XCTAssertEqual(config.folderClass(ofRelativePath: "archive/x.md"), .cold)
        XCTAssertEqual(config.folderClass(ofRelativePath: "_system/BRIEF.md"), .system)
        XCTAssertEqual(config.folderClass(ofRelativePath: "notes/x.md"), .normal)
    }

    func testSettingsDecodeDefaultsAndRoundTrip() throws {
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"displayMode":"remaining"}"#.utf8))
        XCTAssertNil(decoded.memory.binding)
        XCTAssertFalse(decoded.memory.allowWriteTools)
        XCTAssertTrue(decoded.memory.dailyBrief)
        var settings = AppSettings.default
        settings.memory = MemorySettings(binding: MemoryVaultBindingSettings(vaultID: "abc", path: "/Users/example/V"), allowWriteTools: true)
        let again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(again.memory, settings.memory)
    }

    func testLocalStorePathsStayUnderVibeBar() {
        XCTAssertEqual(
            VibeBarLocalStore.memoryVaultDirectory(vaultID: "abc", homeDirectory: "/Users/example")?.path,
            "/Users/example/.vibebar/memory/abc"
        )
        XCTAssertNil(VibeBarLocalStore.memoryVaultDirectory(vaultID: "../x", homeDirectory: "/Users/example"))
    }
}

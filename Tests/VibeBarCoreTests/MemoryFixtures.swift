import Foundation
@testable import VibeBarCore

/// A synthetic format 2 vault in a temporary directory, plus a sidecar
/// directory for the engine. Nothing here touches a real vault, a real
/// Obsidian registry or the real `~/.vibebar/`.
final class MemoryTestVault {
    let base: URL
    let root: URL
    let sidecar: URL
    let vaultID = "a1b2c3d4e5f60718"
    let deviceID = "00000000-0000-4000-8000-000000000001"
    /// 2026-11-30T12:00:00Z.
    static let fixedNow = Date(timeIntervalSince1970: 1_796_040_000)

    init(config: String? = nil, initialise: Bool = true) throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibebar-memory-tests-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("Vault", isDirectory: true)
        sidecar = base.appendingPathComponent("sidecar", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if initialise {
            try write("_system/memory.json", config ?? """
                {"format": 2, "restricted": ["company"], "cold": ["archive"], "timezone": "Asia/Shanghai", \
                "brief": {"maxChars": 4000}, "generator": "\(deviceID)", "futureKey": {"keep": true}}
                """)
        }
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    func write(_ path: String, _ text: String) throws {
        let url = url(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func read(_ path: String) -> String {
        (try? String(contentsOf: url(path), encoding: .utf8)) ?? ""
    }

    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }

    /// Every `.md` under the vault, relative, sorted.
    func markdownFiles() -> [String] {
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        var result: [String] = []
        let prefix = root.resolvingSymlinksInPath().path + "/"
        while let url = enumerator?.nextObject() as? URL {
            let path = url.resolvingSymlinksInPath().path
            if path.hasSuffix(".md"), path.hasPrefix(prefix) { result.append(String(path.dropFirst(prefix.count))) }
        }
        return result.sorted()
    }

    static func note(
        id: String,
        title: String,
        kind: String = "fact",
        status: String = "active",
        scope: String = "global",
        entities: [String] = [],
        extra: [String] = [],
        body: String
    ) -> String {
        var lines = [
            "---",
            "id: \(id)",
            "kind: \(kind)",
            "title: \(title)",
            "status: \(status)",
            "scope: \(scope)"
        ]
        if !entities.isEmpty {
            lines.append("entities: [" + entities.map { "\"[[\($0)]]\"" }.joined(separator: ", ") + "]")
        }
        lines += [
            "origin: user",
            "author: tester",
            "created: 2026-11-01T09:00:00+08:00",
            "updated: 2026-11-01T09:00:00+08:00",
            "volatility: stable",
            "confidence: high",
            "source: user-stated"
        ]
        lines += extra
        lines.append("---")
        return lines.joined(separator: "\n") + "\n" + body
    }

    /// A deterministic, valid ULID for fixtures.
    static func ulid(_ n: Int) -> String {
        let digits = String(n)
        return "01JD" + String(repeating: "0", count: 22 - digits.count) + digits
    }

    func engine(
        judge: any MemoryJudge = MemoryRuleJudge(),
        now: Date = MemoryTestVault.fixedNow,
        deviceID: String? = nil,
        batchSize: Int = 64
    ) throws -> MemoryEngine {
        var configuration = MemoryEngineConfiguration(
            vaultID: vaultID,
            vaultRoot: root,
            sidecarDirectory: sidecar,
            deviceID: deviceID ?? self.deviceID,
            judge: judge,
            now: { now },
            pressure: .never,
            batchSize: batchSize
        )
        configuration.skillsHomeDirectory = base.appendingPathComponent("Home").path
        return try MemoryEngine(configuration: configuration)
    }
}

/// A judge that pretends to be a model, for the seams.
struct ScriptedJudge: MemoryJudge {
    var relation: MemoryRelation = .unrelated
    var domain: MemoryDomainVerdict = .uncertain
    var keep = true

    var isModelBacked: Bool { true }

    func classify(_ text: String, hints: MemoryClassificationHints) async throws -> MemoryClassification {
        var base = try await MemoryRuleJudge().classify(text, hints: hints)
        base.worthKeeping = keep
        base.reason = keep ? nil : "scripted: not worth keeping"
        return base
    }

    func relate(_ text: String, to neighbours: [MemoryJudgeCandidate]) async throws -> [MemoryRelation] {
        neighbours.map { _ in relation }
    }

    func rerank(query: String, task: String?, candidates: [MemoryJudgeCandidate]) async throws -> [Double?] {
        candidates.map { _ in nil }
    }

    func domainCheck(_ text: String, domains: [String]) async throws -> MemoryDomainVerdict { domain }
}

import Foundation

/// The bound vault: Obsidian's id for it and the path it had when bound.
public struct MemoryVaultBindingSettings: Codable, Equatable, Sendable {
    public var vaultID: String
    public var path: String

    public init(vaultID: String, path: String) {
        self.vaultID = vaultID
        self.path = path
    }
}

/// `AppSettings.memory`. Off until a vault is bound (§ 1 principle 6); the
/// write tools are off until the user turns them on.
public struct MemorySettings: Codable, Equatable, Sendable {
    public static let `default` = MemorySettings()

    public var binding: MemoryVaultBindingSettings?
    /// `memory.save` / `verify` / `supersede` / `forget` over MCP.
    public var allowWriteTools: Bool
    /// Daily `_system/BRIEF.md` and hub blocks, on the generator Mac only.
    public var dailyBrief: Bool

    public init(
        binding: MemoryVaultBindingSettings? = nil,
        allowWriteTools: Bool = false,
        dailyBrief: Bool = true
    ) {
        self.binding = binding
        self.allowWriteTools = allowWriteTools
        self.dailyBrief = dailyBrief
    }

    private enum CodingKeys: String, CodingKey {
        case binding, allowWriteTools, dailyBrief
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        binding = try? c.decodeIfPresent(MemoryVaultBindingSettings.self, forKey: .binding)
        allowWriteTools = (try? c.decodeIfPresent(Bool.self, forKey: .allowWriteTools)) ?? false
        dailyBrief = (try? c.decodeIfPresent(Bool.self, forKey: .dailyBrief)) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(binding, forKey: .binding)
        try c.encode(allowWriteTools, forKey: .allowWriteTools)
        try c.encode(dailyBrief, forKey: .dailyBrief)
    }
}

/// The engine's own cache: `~/.vibebar/memory/<vault id>/` (§ 5). Everything
/// here is derived and can be deleted; the vault is the truth.
extension VibeBarLocalStore {
    public static var memoryDirectory: URL {
        memoryDirectory(homeDirectory: RealHomeDirectory.path)
    }

    public static func memoryDirectory(homeDirectory: String) -> URL {
        baseDirectory(homeDirectory: homeDirectory).appendingPathComponent("memory", isDirectory: true)
    }

    /// `nil` for an id that is not a single safe path component.
    public static func memoryVaultDirectory(vaultID: String, homeDirectory: String = RealHomeDirectory.path) -> URL? {
        guard MemoryVaultRegistry.isSafeVaultID(vaultID) else { return nil }
        return memoryDirectory(homeDirectory: homeDirectory).appendingPathComponent(vaultID, isDirectory: true)
    }

    /// This Mac's id for § 12's `generator` rule: random, made once, kept
    /// only in `~/.vibebar/memory/device_id`. Not a hardware identifier.
    public static func memoryDeviceID(homeDirectory: String = RealHomeDirectory.path) -> String {
        let url = memoryDirectory(homeDirectory: homeDirectory).appendingPathComponent("device_id")
        if let data = try? Data(contentsOf: url),
           let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           UUID(uuidString: text) != nil {
            return text
        }
        let id = UUID().uuidString
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? Data(id.utf8).write(to: url, options: .atomic)
        return id
    }
}

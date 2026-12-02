import Foundation

/// One companion skill shipped inside the app bundle.
public struct BundledCompanionSkill: Sendable, Hashable {
    /// Directory name in the bundle and in `~/.agents/skills/`.
    public let directory: String
    /// The skill's folder inside the resource bundle (read-only).
    public let source: URL

    public init(directory: String, source: URL) {
        self.directory = directory
        self.source = source
    }
}

/// The companion skills Vibe Bar ships as resources of `VibeBarCore`
/// (`Sources/VibeBarCore/CompanionSkills/<name>/`) and keeps current
/// in the shared skills library (`SkillsService.syncCompanionSkills()`).
///
/// The resource folder is the only copy of these skills in the repository.
public enum CompanionSkillCatalog {
    /// Every companion skill this build ships, in install order. A folder
    /// missing from the bundle is skipped, never guessed at.
    public static let directoryNames = ["vibe-bar", "vibe-bar-memory"]

    static let resourceFolder = "CompanionSkills"

    /// The bundled skills, found the way `PricingResolver` finds
    /// `pricing.json`: first the resource bundle the packaging script embeds
    /// under the app's `Contents/Resources`, then SwiftPM's `Bundle.module`
    /// (tests and `swift run`). The packaged app has no build directory, so
    /// `Bundle.module` is consulted only when the embedded bundle is absent.
    public static func bundled() -> [BundledCompanionSkill] {
        guard let root = resourceRoot() else { return [] }
        return skills(in: root)
    }

    /// The skills under `root`, one per name in `directoryNames` that is a
    /// real directory holding a `SKILL.md`.
    public static func skills(in root: URL) -> [BundledCompanionSkill] {
        directoryNames.compactMap { name in
            let folder = root.appendingPathComponent(name, isDirectory: true)
            guard
                SkillFileSystem.kind(of: folder) == .directory,
                SkillFileSystem.kind(of: folder.appendingPathComponent("SKILL.md")) == .regularFile
            else { return nil }
            return BundledCompanionSkill(directory: name, source: folder)
        }
    }

    static func resourceRoot() -> URL? {
        if let resources = Bundle.main.resourceURL {
            let embedded = resources.appendingPathComponent("VibeBar_VibeBarCore.bundle", isDirectory: true)
            if let bundle = Bundle(url: embedded),
               let url = bundle.url(forResource: resourceFolder, withExtension: nil) {
                return url
            }
        }
        return Bundle.module.url(forResource: resourceFolder, withExtension: nil)
    }
}

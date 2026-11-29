import Foundation

/// Maps AntiGravity's internal model ids to human labels.
///
/// Some AntiGravity trajectories expose only opaque ids —
/// `MODEL_PLACEHOLDER_M132`, `MODEL_PLACEHOLDER_M20`, … — while newer
/// database turns also carry their precise field-21 label. `GetUserStatus`'s
/// `clientModelConfigs` independently carries the same id + label
/// (`Gemini 3.5 Flash (High)`), so the quota adapter feeds those
/// `id → label` pairs in here each time it refreshes. The cost scanner uses
/// this store whenever a trajectory or RPC response lacks the embedded label:
///   1. show real model names instead of placeholders, and
///   2. price placeholder models at their real rate — a bare
///      `MODEL_PLACEHOLDER_*` normalizes to `antigravity-default`
///      (Sonnet rate), but the resolved label normalizes correctly
///      (e.g. "…Flash…" → the much cheaper Gemini Flash rate).
///
/// Stored at `<homeDirectory>/.vibebar/antigravity_model_labels.json`
/// and merged across sessions, since a single `GetUserStatus` only lists
/// the currently-available models.
public struct AntigravityModelLabelStore: Codable, Sendable, Equatable {
    public var labels: [String: String]

    public init(labels: [String: String] = [:]) {
        self.labels = labels
    }

    /// Resolve a raw model id to its label, or return the id unchanged
    /// when no label is known.
    public func resolve(_ modelId: String) -> String {
        labels[modelId] ?? modelId
    }

    // MARK: - Disk I/O

    public static func fileURL(homeDirectory: String) -> URL {
        URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(VibeBarLocalStore.directoryName, isDirectory: true)
            .appendingPathComponent("antigravity_model_labels.json")
    }

    /// The labels a reader can resolve with. An unreadable file reads as no
    /// labels here; `merge` is the path that must tell the two apart.
    public static func load(homeDirectory: String = RealHomeDirectory.path) -> AntigravityModelLabelStore {
        read(homeDirectory: homeDirectory).value ?? AntigravityModelLabelStore()
    }

    /// Labels accumulate across sessions — a model that has left
    /// `GetUserStatus` is never listed again — so the file keeps a last good
    /// generation and an unreadable one is never replaced by a fresh merge.
    static func stateFile(homeDirectory: String) -> LastGoodStateFile {
        LastGoodStateFile(url: fileURL(homeDirectory: homeDirectory), maxBytes: 1024 * 1024)
    }

    static func read(homeDirectory: String) -> StateFileRead<AntigravityModelLabelStore> {
        var file = stateFile(homeDirectory: homeDirectory)
        return file.read { try JSONDecoder().decode(AntigravityModelLabelStore.self, from: $0) }
    }

    public func save(homeDirectory: String = RealHomeDirectory.path) {
        let url = Self.fileURL(homeDirectory: homeDirectory)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        guard let data = try? JSONEncoder().encode(self) else { return }
        var file = Self.stateFile(homeDirectory: homeDirectory)
        try? file.write(data) {
            (try? JSONDecoder().decode(AntigravityModelLabelStore.self, from: $0)) != nil
        }
    }

    /// Merge new `id → label` pairs into the persisted store. Empty
    /// keys/values are dropped; the file is only rewritten when a value
    /// actually changes, so a steady-state refresh does no disk I/O.
    @discardableResult
    public static func merge(
        _ newLabels: [String: String],
        homeDirectory: String = RealHomeDirectory.path
    ) -> AntigravityModelLabelStore {
        let cleaned = newLabels.reduce(into: [String: String]()) { acc, pair in
            let id = pair.key.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = pair.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty && !label.isEmpty { acc[id] = label }
        }
        let existing = read(homeDirectory: homeDirectory)
        var store = existing.value ?? AntigravityModelLabelStore()
        guard !cleaned.isEmpty else { return store }
        var changed = false
        for (id, label) in cleaned where store.labels[id] != label {
            store.labels[id] = label
            changed = true
        }
        // Unreadable: resolve with this refresh's labels, but leave the file
        // alone rather than replace every label it held with them.
        if changed, !existing.isUnreadable { store.save(homeDirectory: homeDirectory) }
        return store
    }
}

import Foundation

public enum QuotaAmountsConsent: String, Codable, Sendable {
    case unasked, declined, agreed
}

public struct DeviceSyncPreferences: Codable, Equatable, Sendable {
    public static let `default` = Self()

    public var excludedDirectories: [String]
    public var excludedCostDevices: Set<String>
    public var excludedLegacyDevices: Set<String>
    public var syncUsage: Bool
    public var quotaAmountsConsent: QuotaAmountsConsent
    public var includeQuotaAmounts: Bool { quotaAmountsConsent == .agreed }

    public func shouldPromptForQuotaAmounts(isSyncingQuota: Bool, privacyMode: Bool) -> Bool {
        isSyncingQuota && syncQuota && quotaAmountsConsent == .unasked && !privacyMode
    }

    /// Check the atomically replaced settings document at the transport
    /// boundary, including before the file watcher has adopted an edit.
    static func publicationPolicy(from url: URL) -> SyncQuotaPublicationPolicy {
        guard VibeBarLocalStore.allowsStoreAccess(url),
              let data = try? Data(contentsOf: url), data.count <= SettingsDocument.maximumBytes else { return .init() }
        struct QuotaSettings: Decodable { var deviceSync: DeviceSyncPreferences? }
        let preferences = (try? JSONDecoder().decode(QuotaSettings.self, from: data))?.deviceSync
        return .init(quotaEnabled: preferences?.syncQuota ?? true,
                     includesAmounts: preferences?.includeQuotaAmounts ?? false)
    }

    public var syncQuota: Bool
    public var syncSessions: Bool
    public var shareTranscripts: Bool
    public var prepushTranscripts: Bool
    public var library: DeviceSyncLibraryPreferences
    public var additionalRanges: [String: Bool]
    /// A self-hosted control plane for the hosted-relay sign-in; nil is
    /// `ControlPlaneOrigin.default`. Kept only after a sign-in there worked.
    public var controlPlane: String?

    public var controlPlaneOrigin: ControlPlaneOrigin {
        controlPlane.flatMap { try? ControlPlaneOrigin($0) } ?? .default
    }

    public init(excludedDirectories: [String] = [], excludedCostDevices: Set<String> = [], syncQuota: Bool = true, syncSessions: Bool = true,
                shareTranscripts: Bool = false, prepushTranscripts: Bool = false,
                syncUsage: Bool = true, excludedLegacyDevices: Set<String> = [], additionalRanges: [String: Bool] = [:], library: DeviceSyncLibraryPreferences = .init(),
                quotaAmountsConsent: QuotaAmountsConsent = .unasked) {
        self.excludedDirectories = excludedDirectories
        self.excludedCostDevices = excludedCostDevices
        self.excludedLegacyDevices = excludedLegacyDevices
        self.syncUsage = syncUsage
        self.syncQuota = syncQuota
        self.quotaAmountsConsent = quotaAmountsConsent
        self.syncSessions = syncSessions
        self.shareTranscripts = shareTranscripts
        self.prepushTranscripts = prepushTranscripts
        self.additionalRanges = additionalRanges
        self.library = library
    }

    private enum CodingKeys: String, CodingKey {
        case excludedDirectories, excludedCostDevices, syncUsage, syncQuota, syncSessions, shareTranscripts, prepushTranscripts
        case additionalRanges, library, excludedLegacyDevices, controlPlane, quotaAmountsConsent
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        excludedDirectories = try values.decodeIfPresent([String].self, forKey: .excludedDirectories) ?? []
        shareTranscripts = try values.decodeIfPresent(Bool.self, forKey: .shareTranscripts) ?? false
        prepushTranscripts = try values.decodeIfPresent(Bool.self, forKey: .prepushTranscripts) ?? false
        syncSessions = try values.decodeIfPresent(Bool.self, forKey: .syncSessions) ?? true
        syncUsage = try values.decodeIfPresent(Bool.self, forKey: .syncUsage) ?? true
        library = try values.decodeIfPresent(DeviceSyncLibraryPreferences.self, forKey: .library) ?? .init()
        additionalRanges = try values.decodeIfPresent([String: Bool].self, forKey: .additionalRanges) ?? [:]
        quotaAmountsConsent = (try? values.decode(QuotaAmountsConsent.self, forKey: .quotaAmountsConsent)) ?? .unasked
        syncQuota = try values.decodeIfPresent(Bool.self, forKey: .syncQuota) ?? true
        excludedCostDevices = Set(try values.decodeIfPresent([String].self, forKey: .excludedCostDevices) ?? [])
        excludedLegacyDevices = Set(try values.decodeIfPresent([String].self, forKey: .excludedLegacyDevices) ?? [])
        controlPlane = try values.decodeIfPresent(String.self, forKey: .controlPlane)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(excludedDirectories, forKey: .excludedDirectories)
        try values.encode(excludedCostDevices.sorted(), forKey: .excludedCostDevices)
        try values.encode(excludedLegacyDevices.sorted(), forKey: .excludedLegacyDevices)
        try values.encode(library, forKey: .library)
        try values.encode(syncUsage, forKey: .syncUsage)
        try values.encode(additionalRanges, forKey: .additionalRanges)
        try values.encode(syncQuota, forKey: .syncQuota)
        try values.encode(quotaAmountsConsent, forKey: .quotaAmountsConsent)
        try values.encode(syncSessions, forKey: .syncSessions)
        try values.encode(shareTranscripts, forKey: .shareTranscripts)
        try values.encode(prepushTranscripts, forKey: .prepushTranscripts)
        try values.encodeIfPresent(controlPlane, forKey: .controlPlane)
    }

    public func isEnabled(_ range: DeviceSyncRange) -> Bool {
        switch range {
        case .usage: syncUsage
        case .quota: syncQuota
        case .sessions: syncSessions
        case .transcripts: shareTranscripts
        case .skills: library.skills
        case .instructions: library.instructions
        case .settings: library.settings
        default: additionalRanges[range.rawValue] ?? false
        }
    }

    public mutating func setEnabled(_ enabled: Bool, for range: DeviceSyncRange) {
        switch range {
        case .usage: syncUsage = enabled
        case .quota: syncQuota = enabled
        case .sessions: syncSessions = enabled
        case .transcripts: shareTranscripts = enabled
        case .skills: library.skills = enabled
        case .instructions: library.instructions = enabled
        case .settings: library.settings = enabled
        default: additionalRanges[range.rawValue] = enabled
        }
    }

    struct ProjectRules: Equatable, Sendable {
        private let directories: Set<String>
        private let resolvedDirectories: Set<String>

        init(_ paths: [String], homeDirectory: String) {
            directories = Set(paths.compactMap { path in
                let expanded = path == "~" || path.hasPrefix("~/")
                    ? homeDirectory + String(path.dropFirst()) : path
                guard expanded.hasPrefix("/") else { return nil }
                return URL(fileURLWithPath: expanded).standardizedFileURL.path
            })
            resolvedDirectories = Set(directories.map {
                URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
            })
        }

        var hasExclusions: Bool { !directories.isEmpty }

        var digest: String {
            SyncCrypto.b64(SyncCrypto.sha(SyncCrypto.fields(directories.sorted().map(SyncCrypto.Field.text))))
        }

        func allows(_ path: String) -> Bool {
            guard path.hasPrefix("/") else { return false }
            return isOutside(URL(fileURLWithPath: path).standardizedFileURL, exclusions: directories)
        }

        func allowsSessionPath(_ path: String) -> Bool {
            guard allows(path) else { return false }
            guard hasExclusions else { return true }
            return isOutside(URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL,
                             exclusions: resolvedDirectories)
        }

        private func isOutside(_ url: URL, exclusions: Set<String>) -> Bool {
            var candidate = url
            while true {
                if exclusions.contains(candidate.path) { return false }
                if candidate.path == "/" { return true }
                candidate.deleteLastPathComponent()
            }
        }
    }
}

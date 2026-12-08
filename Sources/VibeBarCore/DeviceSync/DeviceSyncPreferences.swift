import Foundation

public struct DeviceSyncPreferences: Codable, Equatable, Sendable {
    public static let `default` = Self()

    public var excludedDirectories: [String]
    public var excludedCostDevices: Set<String>

    public init(excludedDirectories: [String] = [], excludedCostDevices: Set<String> = []) {
        self.excludedDirectories = excludedDirectories
        self.excludedCostDevices = excludedCostDevices
    }

    private enum CodingKeys: String, CodingKey {
        case excludedDirectories, excludedCostDevices
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        excludedDirectories = try values.decodeIfPresent([String].self, forKey: .excludedDirectories) ?? []
        excludedCostDevices = Set(try values.decodeIfPresent([String].self, forKey: .excludedCostDevices) ?? [])
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(excludedDirectories, forKey: .excludedDirectories)
        try values.encode(excludedCostDevices.sorted(), forKey: .excludedCostDevices)
    }

    struct ProjectRules: Equatable, Sendable {
        private let directories: Set<String>

        init(_ paths: [String], homeDirectory: String) {
            directories = Set(paths.compactMap { path in
                let expanded = path == "~" || path.hasPrefix("~/")
                    ? homeDirectory + String(path.dropFirst()) : path
                guard expanded.hasPrefix("/") else { return nil }
                return URL(fileURLWithPath: expanded).standardizedFileURL.path
            })
        }

        var digest: String {
            SyncCrypto.b64(SyncCrypto.sha(SyncCrypto.fields(directories.sorted().map(SyncCrypto.Field.text))))
        }

        func allows(_ path: String) -> Bool {
            guard path.hasPrefix("/") else { return false }
            var candidate = URL(fileURLWithPath: path).standardizedFileURL
            while true {
                if directories.contains(candidate.path) { return false }
                if candidate.path == "/" { return true }
                candidate.deleteLastPathComponent()
            }
        }
    }
}

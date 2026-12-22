import Foundation

extension SyncUsage {
    /// The wire name of a harness is its raw value.
    public static func id(harness: Harness, native: UsageNativeIdentity?) -> String? {
        id(harness: harness.rawValue, native: native)
    }
}

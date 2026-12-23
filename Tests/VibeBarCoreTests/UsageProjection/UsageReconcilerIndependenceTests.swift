import XCTest

/// The reference reconciler must not reuse the calculator or today's
/// aggregation (§ 12.1): its sources may not name them.
final class UsageReconcilerIndependenceTests: XCTestCase {
    static let forbidden = [
        "UsageProjection", "SyncUsageSummary", "SyncCostAuthority.table", "combine(", "adjustedModels",
        "usage_cost_adjusted", "usage_token_adjusted", "winner", "syncCostMicros", "legacyCostMicros", "RemoteUsageLedger"
    ]

    func testReferenceSourcesNameNoSharedCalculation() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = root.appendingPathComponent("Sources/VibeBarCore/DeviceSync/UsageProjection/Reference")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for token in Self.forbidden {
                XCTAssertFalse(text.contains(token), "\(file.lastPathComponent) names \(token)")
            }
        }
    }
}

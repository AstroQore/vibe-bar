import XCTest
@testable import VibeBarCore

extension XCTestCase {
    func makeTemporaryVibeBarHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: home) }
        return home
    }

    @MainActor
    func makeQuotaService(
        adapters: [ToolType: any QuotaAdapter],
        mockProvider: @escaping () -> Bool,
        initialAccountIds: [String] = [],
        refreshTimeoutSeconds: Double = QuotaService.defaultRefreshTimeoutSeconds,
        homeDirectory: URL? = nil,
        exitRegionGuard: ExitRegionGuard = ExitRegionGuard()
    ) throws -> QuotaService {
        let home = try homeDirectory ?? makeTemporaryVibeBarHome()
        let service = QuotaService(
            adapters: adapters, mockProvider: mockProvider,
            initialAccountIds: initialAccountIds, refreshTimeoutSeconds: refreshTimeoutSeconds,
            homeDirectory: home.path, exitRegionGuard: exitRegionGuard
        )
        addTeardownBlock { await service.finishPersistence() }
        return service
    }
}

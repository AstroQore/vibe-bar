import Combine
import CryptoKit
import XCTest
@testable import VibeBarCore

@MainActor
final class RemoteConfigurationStateTests: XCTestCase {
    func testMissingConfigDoesNotReadCredentialsOrOpenLedger() async throws {
        let directory = try temporaryDirectory()
        let configURL = directory.appendingPathComponent("remote_core.json")
        let service = RemoteProbeService(configurationSource: .init(
            loadConfig: { try RemoteCoreConfigStore.loadIfPresent(at: configURL) },
            loadIdentity: { XCTFail("Unexpected identity read"); throw TestError.unavailable },
            makeClient: { _ in XCTFail("Unexpected Relay client"); throw TestError.unavailable },
            openLedger: { _ in XCTFail("Unexpected ledger open"); throw TestError.unavailable }
        ))
        let (loaded, observer) = observe(.unconfigured, in: service)
        defer { service.stop(); observer.cancel() }

        service.start()
        await fulfillment(of: [loaded], timeout: 3)
        XCTAssertFalse(service.hasConfiguration)
        XCTAssertTrue(service.machines.isEmpty)
    }

    func testUnreadableIdentityKeepsBindingAndWorkspaceHistoryReadOnly() async throws {
        let directory = try temporaryDirectory()
        let config = try makeConfig()
        let ledgerURL = directory.appendingPathComponent("remote_usage.sqlite3")
        let ledger = try RemoteUsageLedger(url: ledgerURL)
        try await seedHistory(ledger, workspace: config.workspaceID)
        try await seedHistory(ledger, workspace: UUID())
        let service = RemoteProbeService(configurationSource: .init(
            loadConfig: { config },
            loadIdentity: { throw KeychainStore.KeychainError.itemNotFound },
            makeClient: { _ in XCTFail("Unexpected Relay client"); throw TestError.unavailable },
            openLedger: { readOnly in
                XCTAssertTrue(readOnly)
                return try RemoteUsageLedger(url: ledgerURL, readOnly: readOnly)
            }
        ), credentialRetryDelays: [.seconds(60)])
        let (loaded, observer) = observe(.credentialsUnavailable, in: service)
        defer { service.stop(); observer.cancel() }

        service.start()
        await fulfillment(of: [loaded], timeout: 3)
        XCTAssertTrue(service.hasConfiguration)
        XCTAssertTrue(service.configurationState.isBlocked)
        XCTAssertFalse(service.isConfigured)
        XCTAssertEqual(service.workspaceID, config.workspaceID)
        XCTAssertEqual(service.machines.map(\.workspaceID), [config.workspaceID])
        XCTAssertNil(service.lastUpdated)
        let snapshots = await service.costSnapshots(includingMachineIDs: Set(service.machines.map(\.id)))
        XCTAssertTrue(snapshots.isEmpty)
    }

    func testCorruptBindingKeepsLedgerHistoryWithoutReadingCredentials() async throws {
        let directory = try temporaryDirectory()
        let configURL = directory.appendingPathComponent("remote_core.json")
        try Data("{}".utf8).write(to: configURL)
        let ledgerURL = directory.appendingPathComponent("remote_usage.sqlite3")
        let ledger = try RemoteUsageLedger(url: ledgerURL)
        let workspaces = [UUID(), UUID()]
        for workspace in workspaces { try await seedHistory(ledger, workspace: workspace) }

        let service = RemoteProbeService(configurationSource: .init(
            loadConfig: { try RemoteCoreConfigStore.loadIfPresent(at: configURL) },
            loadIdentity: { XCTFail("Unexpected identity read"); throw TestError.unavailable },
            makeClient: { _ in XCTFail("Unexpected Relay client"); throw TestError.unavailable },
            openLedger: { readOnly in
                XCTAssertTrue(readOnly)
                return try RemoteUsageLedger(url: ledgerURL, readOnly: readOnly)
            }
        ))
        let (loaded, observer) = observe(.configurationUnavailable, in: service)
        defer { service.stop(); observer.cancel() }

        service.start()
        await fulfillment(of: [loaded], timeout: 3)
        XCTAssertTrue(service.configurationState.isBlocked)
        XCTAssertTrue(service.hasConfiguration)
        XCTAssertNil(service.workspaceID)
        XCTAssertEqual(Set(service.machines.map(\.workspaceID)), Set(workspaces))
    }

    func testLedgerUnavailableForSyncFallsBackToReadOnlyHistory() async throws {
        let directory = try temporaryDirectory()
        let config = try makeConfig()
        let ledgerURL = directory.appendingPathComponent("remote_usage.sqlite3")
        let ledger = try RemoteUsageLedger(url: ledgerURL)
        try await seedHistory(ledger, workspace: config.workspaceID)

        let service = RemoteProbeService(configurationSource: .init(
            loadConfig: { config },
            loadIdentity: { Self.makeIdentity() },
            makeClient: { Self.makeClient($0) },
            openLedger: { readOnly in
                guard readOnly else { throw TestError.unavailable }
                return try RemoteUsageLedger(url: ledgerURL, readOnly: true)
            }
        ))
        let (loaded, observer) = observe(.ledgerUnavailable, in: service)
        defer { service.stop(); observer.cancel() }

        service.start()
        await fulfillment(of: [loaded], timeout: 3)
        XCTAssertTrue(service.configurationState.isBlocked)
        XCTAssertTrue(service.hasConfiguration)
        XCTAssertEqual(service.machines.map(\.workspaceID), [config.workspaceID])
        let reader = try RemoteUsageLedger(url: ledgerURL, readOnly: true)
        do {
            try await reader.recordSync(workspaceID: config.workspaceID, coreDeviceID: config.coreDeviceID,
                                        cursor: "synthetic-cursor", errorCode: nil)
            XCTFail("Historical connections must reject cursor writes")
        } catch {
            let cursor = try await ledger.relayCursor(workspaceID: config.workspaceID, coreDeviceID: config.coreDeviceID)
            XCTAssertNil(cursor)
        }
        let missing = directory.appendingPathComponent("missing.sqlite3")
        XCTAssertThrowsError(try RemoteUsageLedger(url: missing, readOnly: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testTokenReadRetriesWithBackoffAndStartsSyncAfterRecovery() async throws {
        let directory = try temporaryDirectory()
        let config = try makeConfig()
        let ledgerURL = directory.appendingPathComponent("remote_usage.sqlite3")
        let attempts = CredentialAttempts()
        let service = RemoteProbeService(configurationSource: .init(
            loadConfig: { config },
            loadIdentity: { Self.makeIdentity() },
            makeClient: {
                if attempts.record() < 3 { throw KeychainStore.KeychainError.interactionNotAllowed }
                return Self.makeClient($0)
            },
            openLedger: { try RemoteUsageLedger(url: ledgerURL, readOnly: $0) }
        ), credentialRetryDelays: [.milliseconds(40), .milliseconds(80)])
        let (blocked, blockedObserver) = observe(.credentialsUnavailable, in: service)
        let synced = expectation(description: "Relay cycle completed after credentials recovered")
        let syncObserver = service.$lastUpdated.compactMap { $0 }.first().sink { _ in synced.fulfill() }
        defer { service.stop(); blockedObserver.cancel(); syncObserver.cancel() }

        service.start()
        await fulfillment(of: [blocked, synced], timeout: 5, enforceOrder: true)
        XCTAssertEqual(service.configurationState, .ready)
        XCTAssertNil(service.lastErrorCode)
        let intervals = attempts.intervals
        XCTAssertEqual(intervals.count, 2)
        if intervals.count == 2 {
            XCTAssertGreaterThanOrEqual(intervals[0], .milliseconds(35))
            XCTAssertGreaterThanOrEqual(intervals[1], .milliseconds(75))
        }
    }

    func testDemoDisplaysHistoryWithoutReadingCredentials() async throws {
        let directory = try temporaryDirectory()
        let config = try makeConfig()
        let ledgerURL = directory.appendingPathComponent("remote_usage.sqlite3")
        let ledger = try RemoteUsageLedger(url: ledgerURL)
        try await seedHistory(ledger, workspace: config.workspaceID)

        let service = RemoteProbeService(configurationSource: .init(
            loadConfig: { config },
            loadIdentity: { XCTFail("Unexpected identity read"); throw TestError.unavailable },
            makeClient: { _ in XCTFail("Unexpected Relay client"); throw TestError.unavailable },
            openLedger: { readOnly in
                XCTAssertTrue(readOnly)
                return try RemoteUsageLedger(url: ledgerURL, readOnly: readOnly)
            }
        ), isDemo: true)
        let (loaded, observer) = observe(.ready, in: service)
        defer { service.stop(); observer.cancel() }

        service.start()
        await fulfillment(of: [loaded], timeout: 3)
        XCTAssertEqual(service.machines.count, 1)
        XCTAssertNotNil(service.lastUpdated)
    }

    func testMissingIdentityIsNeverReplacedByANewOne() async {
        let backend = VibeBarCredentialVault.Backend(
            readVault: { throw KeychainStore.KeychainError.itemNotFound },
            writeVault: { _ in XCTFail("Unexpected Vault write") },
            readLegacy: { _, _ in throw KeychainStore.KeychainError.itemNotFound },
            deleteLegacy: { _, _ in },
            uptime: { 0 }
        )
        VibeBarCredentialVault.withBackendForTesting(backend) {
            do {
                _ = try RemoteCoreIdentityStore.load()
                XCTFail("Expected a missing identity")
            } catch {
                XCTAssertEqual(error as? KeychainStore.KeychainError, .itemNotFound)
            }
            do {
                _ = try RemoteCoreIdentityStore.relayBearerToken(workspaceID: UUID())
                XCTFail("Expected a missing Relay credential")
            } catch {
                XCTAssertEqual(error as? KeychainStore.KeychainError, .itemNotFound)
            }
        }
    }

    func testManualPairingCreatesIdentityOnlyWithoutAnExistingBinding() async throws {
        let missing: () throws -> RemoteCoreIdentity = { throw KeychainStore.KeychainError.itemNotFound }
        XCTAssertThrowsError(try RemoteCoreIdentityStore.loadOrCreateForManualPairing(
            isUnconfigured: { false },
            loadIdentity: missing,
            storeIdentity: { _ in XCTFail("Unexpected identity creation") }
        ))
        var saved: RemoteCoreIdentity?
        let created = try RemoteCoreIdentityStore.loadOrCreateForManualPairing(
            isUnconfigured: { true },
            loadIdentity: missing,
            storeIdentity: { saved = $0 }
        )
        XCTAssertEqual(saved?.publicDescriptor.recipientPublicKey, created.publicDescriptor.recipientPublicKey)
    }

    private func observe(
        _ state: RemoteProbeService.ConfigurationState, in service: RemoteProbeService
    ) -> (XCTestExpectation, AnyCancellable) {
        let reached = expectation(description: "configuration reached \(state)")
        let observer = service.$configurationState.dropFirst().first(where: { $0 == state }).sink { _ in
            reached.fulfill()
        }
        return (reached, observer)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = try SessionStructureFixtures.temporaryDirectory("remote-configuration-state")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeConfig() throws -> RemoteCoreConfig {
        try RemoteCoreConfig(
            workspaceID: UUID(), coreDeviceID: UUID(),
            relayURL: URL(string: "https://relay.example.invalid")!,
            coreEpoch: 1, ingestKeyID: "ingest-epoch-1", probeSigningPublicKeys: [:]
        )
    }

    private nonisolated static func makeIdentity() -> RemoteCoreIdentity {
        RemoteCoreIdentity(signingPrivateKey: P256.Signing.PrivateKey(), recipientPrivateKey: P256.KeyAgreement.PrivateKey())
    }

    private nonisolated static func makeClient(_ config: RemoteCoreConfig) -> RemoteRelayClient {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [EmptyRelay.self]
        return RemoteRelayClient(config: config, bearerToken: String(repeating: "t", count: 32),
                                 session: URLSession(configuration: session))
    }

    private func seedHistory(_ ledger: RemoteUsageLedger, workspace: UUID) async throws {
        let payload = RemoteIngestPayload(
            schema: 1, workspaceID: workspace, producerID: UUID(),
            probe: .init(alias: "Example machine", version: "1", platform: "macos", timezone: "UTC"),
            previousSequence: nil, operations: [],
            status: .init(lastScanAt: "2026-08-04T00:00:00Z", backlogBatches: 0,
                          appliedControlSequence: 0, sources: [:])
        )
        _ = try await ledger.importBatch(payload, sequence: 1, receivedAt: Date())
    }

    private enum TestError: Error { case unavailable }

    private final class CredentialAttempts: @unchecked Sendable {
        private let lock = NSLock()
        private var timestamps: [ContinuousClock.Instant] = []

        func record() -> Int {
            lock.withLock {
                timestamps.append(.now)
                return timestamps.count
            }
        }

        var intervals: [Duration] {
            lock.withLock { zip(timestamps, timestamps.dropFirst()).map { $0.duration(to: $1) } }
        }
    }

    private final class EmptyRelay: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let url = request.url else { return }
            let body: String
            if url.path.hasSuffix("/devices") {
                body = #"{"devices":[]}"#
            } else if url.path.hasSuffix("/batches") {
                body = #"{"batches":[],"next_cursor":""}"#
            } else {
                XCTFail("Unexpected Relay request")
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Cache-Control": "no-store"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

import Foundation
import XCTest
@testable import VibeBarCore

/// Records every request and answers from a script.
final class ControlPlaneTransportStub: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [Result<ControlPlaneClient.Response, Error>]
    private(set) var requests: [URLRequest] = []

    init(_ answers: [Result<ControlPlaneClient.Response, Error>]) { self.answers = answers }

    var transport: ControlPlaneClient.Transport {
        { [self] request in
            try lock.withLock {
                requests.append(request)
                guard !answers.isEmpty else { throw URLError(.cannotConnectToHost) }
                return try answers.removeFirst().get()
            }
        }
    }

    var bodies: [[String: Any]] {
        lock.withLock {
            requests.compactMap { $0.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
        }
    }

    static func json(_ status: Int, _ object: Any, retryAfter: String? = nil) -> Result<ControlPlaneClient.Response, Error> {
        .success(.init(status: status, body: try! JSONSerialization.data(withJSONObject: object), retryAfter: retryAfter))
    }
}

final class ControlPlaneMemoryStore: ControlPlaneCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [String: ControlPlaneSession] = [:]
    /// A vault that refuses to delete, as a locked Keychain can.
    var refusesDelete = false
    /// A vault that refuses to write, as a locked Keychain can.
    var refusesWrite = false

    func read(_ origin: ControlPlaneOrigin) throws -> ControlPlaneSession? { lock.withLock { sessions[origin.text] } }
    func write(_ session: ControlPlaneSession, for origin: ControlPlaneOrigin) throws {
        try lock.withLock {
            if refusesWrite { throw KeychainStore.KeychainError.interactionNotAllowed }
            sessions[origin.text] = session
        }
    }
    func delete(_ origin: ControlPlaneOrigin) throws {
        try lock.withLock {
            if refusesDelete { throw KeychainStore.KeychainError.interactionNotAllowed }
            sessions[origin.text] = nil
        }
    }
}

/// A vault whose next read or delete stops inside the call until the test
/// lets it go, so two changes to one entry can be interleaved on purpose.
private final class ControlPlaneGatedStore: ControlPlaneCredentialStoring, @unchecked Sendable {
    enum Gate { case read, delete }
    let inner = ControlPlaneMemoryStore()
    private let lock = NSLock()
    private var armed: Gate?
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)

    func arm(_ gate: Gate) { lock.withLock { armed = gate } }

    private func pass(_ gate: Gate) {
        let stops = lock.withLock {
            guard armed == gate else { return false }
            armed = nil
            return true
        }
        guard stops else { return }
        entered.signal()
        release.wait()
    }

    func read(_ origin: ControlPlaneOrigin) throws -> ControlPlaneSession? {
        let session = try inner.read(origin)
        pass(.read)
        return session
    }
    func write(_ session: ControlPlaneSession, for origin: ControlPlaneOrigin) throws { try inner.write(session, for: origin) }
    func delete(_ origin: ControlPlaneOrigin) throws {
        pass(.delete)
        try inner.delete(origin)
    }
}

private struct ScriptedAuthenticator: ControlPlaneWebAuthenticating {
    let answer: @Sendable (URL) throws -> URL
    func authenticate(_ url: URL, callbackScheme: String) async throws -> URL {
        XCTAssertEqual(callbackScheme, "vibebar")
        return try answer(url)
    }
}

final class OfficialRelayTests: XCTestCase {
    private let code = String(repeating: "A", count: 42) + "z"
    private let relayToken = String(repeating: "B", count: 42) + "A"

    // MARK: PKCE

    func testPKCEChallengeMatchesRFC7636Vector() throws {
        let pkce = try ControlPlanePKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        XCTAssertEqual(pkce.challenge, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testGeneratedVerifierIsFreshAndWellFormed() throws {
        let first = ControlPlanePKCE()
        let second = ControlPlanePKCE()
        XCTAssertNotEqual(first.verifier, second.verifier)
        XCTAssertNotNil(first.verifier.range(of: #"\A[A-Za-z0-9_-]{43}\z"#, options: .regularExpression))
        XCTAssertNotNil(first.challenge.range(of: #"\A[A-Za-z0-9_-]{43}\z"#, options: .regularExpression))
        XCTAssertThrowsError(try ControlPlanePKCE(verifier: "short"))
        XCTAssertThrowsError(try ControlPlanePKCE(verifier: String(repeating: "a", count: 42) + "+"))
    }

    // MARK: Callback

    func testCallbackAcceptsOneCodeOrOneError() throws {
        XCTAssertEqual(try ControlPlaneCallback(URL(string: "vibebar://auth/callback?code=\(code)")!), .code(code))
        XCTAssertEqual(try ControlPlaneCallback(URL(string: "VIBEBAR://auth/callback?code=\(code)")!), .code(code))
        XCTAssertEqual(try ControlPlaneCallback(URL(string: "vibebar://auth/callback?error=access_denied")!),
                       .failure(.accessDenied))
        XCTAssertEqual(try ControlPlaneCallback(URL(string: "vibebar://auth/callback?error=state_mismatch")!),
                       .failure(.stateMismatch))
        XCTAssertEqual(try ControlPlaneCallback(URL(string: "vibebar://auth/callback?error=%3Cscript%3E")!),
                       .failure(.unknown))
    }

    func testCallbackRefusesForgedShapes() {
        let forged = [
            "https://auth/callback?code=\(code)",                       // wrong scheme
            "vibebar://evil/callback?code=\(code)",                     // wrong host
            "vibebar://auth/other?code=\(code)",                        // wrong path
            "vibebar://auth/callback?code=\(code)&state=abc",           // a second parameter
            "vibebar://auth/callback?state=abc",                        // a state instead of a code
            "vibebar://auth/callback?code=\(code)&code=\(code)",        // the code twice
            "vibebar://auth/callback?code=\(code)&error=access_denied", // both
            "vibebar://auth/callback?code=\(code.dropLast())",          // 42 characters
            "vibebar://auth/callback?code=\(code.dropLast())%2B",       // a character outside Base64URL
            "vibebar://auth/callback?code=\(code)#fragment",
            "vibebar://user@auth/callback?code=\(code)",
            "vibebar://auth:8080/callback?code=\(code)",
            "vibebar://auth/callback",
            "vibebar://auth/callback?code",
        ]
        for text in forged {
            XCTAssertThrowsError(try ControlPlaneCallback(URL(string: text)!), text) {
                XCTAssertEqual($0 as? ControlPlaneError, .invalidCallback, text)
            }
        }
    }

    // MARK: Control-plane address

    func testControlPlaneAddressRules() throws {
        XCTAssertEqual(ControlPlaneOrigin.default.text, "https://vibebar.aqor.io")
        XCTAssertEqual(try ControlPlaneOrigin(" HTTPS://Control.Example.com/ ").text, "https://control.example.com")
        XCTAssertEqual(try ControlPlaneOrigin("control.example.com:8443").text, "https://control.example.com:8443")
        for refused in ["", "http://control.example.com", "https://control.example.com/app", "https://user@control.example.com",
                        "https://user:pw@control.example.com", "https://control.example.com?x=1",
                        "https://control.example.com#top", "ftp://control.example.com", "http://127.0.0.1:4000",
                        "https://control.example.com:0"] {
            XCTAssertThrowsError(try ControlPlaneOrigin(refused), refused)
        }
        XCTAssertEqual(try ControlPlaneOrigin("http://127.0.0.1:4000", allowLoopback: true).text, "http://127.0.0.1:4000")
        XCTAssertThrowsError(try ControlPlaneOrigin("http://localhost:4000", allowLoopback: true))
        XCTAssertThrowsError(try ControlPlaneOrigin("http://127.0.0.1", allowLoopback: true))
    }

    // MARK: Client

    private func client(_ stub: ControlPlaneTransportStub) -> ControlPlaneClient {
        ControlPlaneClient(origin: try! ControlPlaneOrigin("https://control.example.com"), transport: stub.transport)
    }

    func testSignInAddressCarriesOnlyTheChallenge() throws {
        let url = client(.init([])).signInURL(challenge: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "control.example.com")
        XCTAssertEqual(components.path, "/api/v1/auth/github/start")
        XCTAssertEqual(components.queryItems?.map(\.name), ["client", "code_challenge", "code_challenge_method"])
        XCTAssertEqual(components.queryItems?.first?.value, "native")
        XCTAssertEqual(components.queryItems?.last?.value, "S256")
    }

    func testErrorAnswersMapToTheirMeaning() async throws {
        let cases: [(Result<ControlPlaneClient.Response, Error>, ControlPlaneError)] = [
            (ControlPlaneTransportStub.json(401, ["error": "unauthorized"]), .unauthorized),
            (ControlPlaneTransportStub.json(400, ["error": "invalid_grant"]), .invalidGrant),
            (ControlPlaneTransportStub.json(400, ["error": "unknown_region"]), .unknownRegion),
            (ControlPlaneTransportStub.json(403, ["error": "workspace_limit"]), .workspaceLimit),
            (ControlPlaneTransportStub.json(403, ["error": "access_closed"]), .accessClosed),
            (ControlPlaneTransportStub.json(403, ["error": "workspace_suspended"]), .workspaceSuspended),
            (ControlPlaneTransportStub.json(403, ["error": "forbidden"]), .forbidden),
            (ControlPlaneTransportStub.json(409, ["error": "region_mismatch", "region": "eu-west"]), .regionMismatch("eu-west")),
            (ControlPlaneTransportStub.json(409, ["error": "token_conflict"]), .tokenConflict),
            (ControlPlaneTransportStub.json(429, ["error": "rate_limited"]), .rateLimited),
            (ControlPlaneTransportStub.json(503, ["error": "pending_reconciliation"]), .pendingReconciliation),
            (ControlPlaneTransportStub.json(503, ["error": "unavailable"], retryAfter: "1"), .unavailable(retryAfter: .seconds(1))),
            (ControlPlaneTransportStub.json(503, ["error": "unavailable"]), .unavailable(retryAfter: nil)),
            (.failure(URLError(.networkConnectionLost)), .network),
            (.success(.init(status: 201, body: Data("not json".utf8))), .invalidResponse),
        ]
        for (answer, expected) in cases {
            let stub = ControlPlaneTransportStub([answer])
            do {
                _ = try await client(stub).bootstrap(token: "platform", request: .init(
                    signing: "s", agreement: "a", region: nil, requestID: UUID(), createNew: false))
                XCTFail("expected \(expected)")
            } catch {
                XCTAssertEqual(error as? ControlPlaneError, expected)
            }
        }
        let exists = ControlPlaneTransportStub([ControlPlaneTransportStub.json(409, ["error": "workspace_exists", "workspaces": [
            ["id": "00000000-0000-4000-8000-000000000001", "name": "Vibe Bar", "role": "owner", "region": "default"]
        ]])])
        do {
            _ = try await client(exists).bootstrap(token: "platform", request: .init(
                signing: "s", agreement: "a", region: nil, requestID: UUID(), createNew: false))
            XCTFail("expected workspace_exists")
        } catch let ControlPlaneError.workspaceExists(list) {
            XCTAssertEqual(list.map(\.role), ["owner"])
        }
    }

    func testBootstrapSendsKeysRegionAndRequestIDOnly() async throws {
        let workspace = "00000000-0000-4000-8000-000000000001"
        let device = "00000000-0000-4000-8000-000000000002"
        let stub = ControlPlaneTransportStub([
            ControlPlaneTransportStub.json(201, ["workspace": workspace, "device": device, "token": relayToken,
                                                 "relay_url": "https://relay.example.com"]),
            ControlPlaneTransportStub.json(201, ["workspace": workspace, "device": device, "token": relayToken,
                                                 "relay_url": "http://127.0.0.1:9"]),
        ])
        let id = UUID()
        let first = try await client(stub).bootstrap(token: "platform", request: .init(
            signing: "S", agreement: "A", region: "eu-west", requestID: id, createNew: false))
        XCTAssertEqual(first.credential.workspace, workspace)
        XCTAssertEqual(first.relay.url.absoluteString, "https://relay.example.com")
        XCTAssertEqual(stub.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer platform")
        XCTAssertEqual(stub.requests.first?.value(forHTTPHeaderField: "User-Agent"), "VibeBar")
        XCTAssertEqual(stub.bodies.first.map { Set($0.keys) }, ["signing", "agreement", "region", "request_id"])
        XCTAssertEqual(stub.bodies.first?["request_id"] as? String, id.uuidString.lowercased())
        // A relay the control plane names must still be https.
        do {
            _ = try await client(stub).bootstrap(token: "platform", request: .init(
                signing: "S", agreement: "A", region: nil, requestID: id, createNew: true))
            XCTFail("http relay accepted")
        } catch { XCTAssertEqual(error as? ControlPlaneError, .invalidResponse) }
        XCTAssertEqual(stub.bodies.last?["new"] as? Bool, true)
        XCTAssertNil(stub.bodies.last?["region"])
    }

    func testRegionsDropUnusableRelays() async throws {
        let stub = ControlPlaneTransportStub([ControlPlaneTransportStub.json(200, [
            ["id": "default", "region": "ap-east", "name": "East Asia", "relay_url": "https://relay-ap.example.com", "default": true],
            ["id": "plain", "region": "x", "name": "Plain", "relay_url": "http://relay.example.com", "default": false],
            ["id": "Bad Id", "region": "x", "name": "Bad", "relay_url": "https://relay.example.com", "default": false],
            ["id": "eu-west", "region": "eu-west", "name": "Western Europe", "relay_url": "https://relay-eu.example.com"],
        ])])
        let regions = try await client(stub).regions()
        XCTAssertEqual(regions.map(\.id), ["default", "eu-west"])
        XCTAssertEqual(regions.map(\.isDefault), [true, false])
        XCTAssertNil(stub.requests.first?.value(forHTTPHeaderField: "Authorization"))
    }

    func testRegionsAreCappedAtThirtyTwo() async throws {
        let list = (0..<40).map { index in
            ["id": "node-\(index)", "region": "r", "name": "Node \(index)", "relay_url": "https://relay-\(index).example.com"]
        }
        let regions = try await client(.init([ControlPlaneTransportStub.json(200, list)])).regions()
        XCTAssertEqual(regions.count, ControlPlaneClient.maximumRegions)
        XCTAssertEqual(regions.first?.id, "node-0")
        XCTAssertEqual(regions.last?.id, "node-31")
    }

    func testRetryIsOfferedOnlyForABusyOrUnreachableServer() {
        var state = DeviceSyncOfficialState(account: "octocat")
        state.failure = .unavailable(retryAfter: .seconds(120))
        XCTAssertFalse(state.offersRetry, "no regions loaded, nothing to resend")
        state.regions = [RelayRegionTiming(region: region("a"), latency: nil)]
        XCTAssertTrue(state.offersRetry)
        state.failure = .network
        XCTAssertTrue(state.offersRetry)
        // Two issuances crossed: the same id again gets the newest one.
        state.failure = .tokenConflict
        XCTAssertTrue(state.offersRetry)
        for failure: ControlPlaneError? in [nil, .regionMismatch("a"), .workspaceLimit, .accessClosed, .rateLimited, .keychain] {
            state.failure = failure
            XCTAssertFalse(state.offersRetry, "\(String(describing: failure))")
        }
    }

    func testRegionMismatchOutsideTheListIsResentWithoutARegion() {
        let listed: Set<String> = ["a", "b"]
        var attempt = OfficialRelayBootstrapAttempt()
        let id = attempt.requestID
        XCTAssertEqual(attempt.region(for: "a", listed: listed), "a")
        // Bound to a listed node: the sheet selects it, and the choice is sent.
        XCTAssertEqual(attempt.step(after: .regionMismatch("b")), .failed(.regionMismatch("b")))
        XCTAssertFalse(attempt.isBoundElsewhere(listed: listed))
        XCTAssertEqual(attempt.region(for: "b", listed: listed), "b")
        // Bound to a node the list does not offer: no region, same id, so the
        // server keeps the node it saved.
        XCTAssertEqual(attempt.step(after: .regionMismatch("retired")), .failed(.regionMismatch("retired")))
        XCTAssertTrue(attempt.isBoundElsewhere(listed: listed))
        XCTAssertNil(attempt.region(for: "a", listed: listed))
        attempt.resumeManually()
        XCTAssertEqual(attempt.requestID, id)
        XCTAssertNil(attempt.region(for: "a", listed: listed))
        // A new id is bound to nothing yet.
        attempt.startNewAttempt()
        XCTAssertEqual(attempt.region(for: "a", listed: listed), "a")
        let timings = [RelayRegionTiming(region: region("b"), latency: nil)]
        XCTAssertEqual(ControlPlaneError.regionMismatch("b").message(regions: timings),
                       L10n.Settings.DeviceSync.Official.Error.regionMismatch(region: "B"))
        XCTAssertEqual(ControlPlaneError.regionMismatch("retired").message(regions: timings),
                       L10n.Settings.DeviceSync.Official.Error.regionMismatchUnlisted(region: "retired"))
    }

    func testRegionMismatchOutsideTheListResendsTheSameIDWithoutRegion() async throws {
        let stub = ControlPlaneTransportStub([
            ControlPlaneTransportStub.json(409, ["error": "region_mismatch", "region": "retired"]),
            ControlPlaneTransportStub.json(201, ["workspace": "00000000-0000-4000-8000-000000000001",
                                                 "device": "00000000-0000-4000-8000-000000000002",
                                                 "token": relayToken, "relay_url": "https://relay.example.com"]),
        ])
        let provisioner = OfficialRelayProvisioner(client: client(stub), sleep: { _ in })
        let listed: Set<String> = ["default"]
        var attempt = OfficialRelayBootstrapAttempt()
        let first = try await provisioner.provision(token: "platform", signing: "S", agreement: "A",
                                                    region: attempt.region(for: "default", listed: listed), attempt: &attempt)
        guard case .failed(.regionMismatch("retired")) = first else { return XCTFail("\(first)") }
        attempt.resumeManually()
        let second = try await provisioner.provision(token: "platform", signing: "S", agreement: "A",
                                                     region: attempt.region(for: "default", listed: listed), attempt: &attempt)
        guard case .provisioned = second else { return XCTFail("\(second)") }
        XCTAssertEqual(stub.bodies[0]["region"] as? String, "default")
        XCTAssertNil(stub.bodies[1]["region"])
        XCTAssertEqual(stub.bodies[0]["request_id"] as? String, stub.bodies[1]["request_id"] as? String)
    }

    // MARK: One creation per sign-in

    func testCreationBelongsToTheSignInThatStartedIt() throws {
        let origin = try ControlPlaneOrigin("https://control.example.com")
        let other = try ControlPlaneOrigin("https://other.example.com")
        let octocat = ControlPlaneSession(token: "platform-token-0000000000000001", handle: "octocat", expiresAt: nil, userID: "1")
        let issued = ControlPlaneFirstDevice(
            credential: try SyncFirstDeviceCredential(workspace: "00000000-0000-4000-8000-000000000001",
                                                      device: "00000000-0000-4000-8000-000000000002", bearer: relayToken),
            relay: try SyncRelayOrigin("https://relay.example.com"))
        var creation = OfficialRelayCreation()
        creation.bind(to: .init(origin: origin, session: octocat))
        _ = creation.attempt.step(after: .workspaceExists([]))
        creation.attempt.startNewAttempt(createNew: true)
        let id = creation.attempt.requestID
        creation.issued = issued
        // The same account again, with a fresh token after an expiry: the
        // same creation, so a lost answer is still answered by the same group.
        creation.bind(to: .init(origin: origin, session: .init(token: "platform-token-0000000000000002",
                                                               handle: "octocat", expiresAt: nil, userID: "1")))
        XCTAssertEqual(creation.attempt.requestID, id)
        XCTAssertNotNil(creation.issued)
        // Another account: nothing carries over, not the credential, the id or `new`.
        creation.bind(to: .init(origin: origin, session: .init(token: "platform-token-0000000000000003",
                                                               handle: "hubot", expiresAt: nil, userID: "2")))
        XCTAssertNil(creation.issued)
        XCTAssertNotEqual(creation.attempt.requestID, id)
        XCTAssertFalse(creation.attempt.createNew)
        // Another control plane, even for the same account id.
        creation.issued = issued
        let second = creation.attempt.requestID
        creation.bind(to: .init(origin: other, session: .init(token: "platform-token-0000000000000004",
                                                              handle: "hubot", expiresAt: nil, userID: "2")))
        XCTAssertNil(creation.issued)
        XCTAssertNotEqual(creation.attempt.requestID, second)
        // Signing out forgets it outright.
        creation.issued = issued
        creation.forget()
        XCTAssertNil(creation.issued)
        XCTAssertNil(creation.owner)
        // Without an account id, the handle tells sign-ins apart.
        XCTAssertNotEqual(OfficialRelayCreation.Owner(origin: origin, session: .init(token: "t", handle: "a", expiresAt: nil)),
                          OfficialRelayCreation.Owner(origin: origin, session: .init(token: "t", handle: "b", expiresAt: nil)))
    }

    // MARK: An unfinished creation outlives the sheet

    func testUnfinishedCreationSurvivesAClosedSheetAndResendsTheSameID() async throws {
        let store = ControlPlaneMemoryStore()
        let origin = try ControlPlaneOrigin("https://control.example.com")
        let session = ControlPlaneSession(token: "platform-token-0000000000000001", handle: "octocat", expiresAt: nil, userID: "1")
        try store.write(session, for: origin)
        let stub = ControlPlaneTransportStub([])
        let account = ControlPlaneAccount(client: client(stub), store: store)
        let owner = OfficialRelayCreation.Owner(origin: origin, session: session)

        // First sheet: Create Another Group, kept before it is sent, then
        // every answer is lost.
        var open = OfficialRelayCreation()
        open.bind(to: owner, restoring: try account.session()?.pendingCreation)
        open.attempt.startNewAttempt(createNew: true)
        XCTAssertTrue(try account.recordPendingCreation(open.pending, token: session.token))
        var attempt = open.attempt
        let lost = try await OfficialRelayProvisioner(client: client(stub), sleep: { _ in }).provision(
            token: session.token, signing: "S1", agreement: "A1", region: nil, attempt: &attempt)
        guard case .failed(.network) = lost else { return XCTFail("\(lost)") }
        let id = attempt.requestID

        // Closed and reopened: a new creation built from the store, with new
        // keys, resumes the same id and `new`.
        var reopened = OfficialRelayCreation()
        reopened.bind(to: owner, restoring: try account.session()?.pendingCreation)
        XCTAssertEqual(reopened.attempt.requestID, id)
        XCTAssertTrue(reopened.attempt.createNew)
        let answered = ControlPlaneTransportStub([ControlPlaneTransportStub.json(201, [
            "workspace": "00000000-0000-4000-8000-000000000001", "device": "00000000-0000-4000-8000-000000000002",
            "token": relayToken, "relay_url": "https://relay.example.com"])])
        var resumed = reopened.attempt
        let outcome = try await OfficialRelayProvisioner(client: client(answered), sleep: { _ in }).provision(
            token: session.token, signing: "S2", agreement: "A2", region: nil, attempt: &resumed)
        guard case .provisioned = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(stub.bodies.first?["request_id"] as? String, id.uuidString.lowercased())
        XCTAssertEqual(answered.bodies.first?["request_id"] as? String, id.uuidString.lowercased())
        XCTAssertEqual(answered.bodies.first?["signing"] as? String, "S2")
        XCTAssertEqual(answered.bodies.first?["new"] as? Bool, true)

        // Roster published: removed, the sign-in stays.
        XCTAssertTrue(try account.recordPendingCreation(nil, token: session.token))
        XCTAssertNil(try account.session()?.pendingCreation)
        XCTAssertEqual(try account.session()?.token, session.token)
        var afterwards = OfficialRelayCreation()
        afterwards.bind(to: owner, restoring: try account.session()?.pendingCreation)
        XCTAssertNotEqual(afterwards.attempt.requestID, id)
        XCTAssertFalse(afterwards.attempt.createNew)
    }

    func testUnfinishedCreationIsNeverAnotherAccountsAndGoesWithTheSignIn() async throws {
        let store = ControlPlaneMemoryStore()
        let origin = try ControlPlaneOrigin("https://control.example.com")
        let octocat = ControlPlaneSession(token: "platform-token-0000000000000001", handle: "octocat", expiresAt: nil, userID: "1")
        var attempt = OfficialRelayBootstrapAttempt()
        _ = attempt.step(after: .regionMismatch("eu-west"))
        let pending = OfficialRelayPendingCreation(attempt, owner: .init(origin: origin, session: octocat))
        try store.write(octocat, for: origin)
        let stub = ControlPlaneTransportStub([
            ControlPlaneTransportStub.json(200, ["token": "platform-token-0000000000000002", "user": ["id": "1", "handle": "octocat"]]),
            ControlPlaneTransportStub.json(200, ["token": "platform-token-0000000000000003", "user": ["id": "2", "handle": "hubot"]]),
            .success(.init(status: 204, body: Data())),
        ])
        let account = ControlPlaneAccount(client: client(stub), store: store)
        // Written only under the sign-in it was made for.
        XCTAssertFalse(try account.recordPendingCreation(pending, token: "platform-token-0000000000000009"))
        XCTAssertNil(try store.read(origin)?.pendingCreation)
        XCTAssertTrue(try account.recordPendingCreation(pending, token: octocat.token))
        XCTAssertEqual(try store.read(origin)?.pendingCreation, pending)

        // The same account signing in again keeps it, with the bound node.
        let callback = ScriptedAuthenticator { _ in URL(string: "vibebar://auth/callback?code=\(self.code)")! }
        let again = try await account.signIn(using: callback)
        XCTAssertEqual(again.pendingCreation, pending)
        var resumed = OfficialRelayCreation()
        resumed.bind(to: .init(origin: origin, session: again), restoring: again.pendingCreation)
        XCTAssertEqual(resumed.attempt.requestID, attempt.requestID)
        XCTAssertEqual(resumed.attempt.boundRegion, "eu-west")

        // Another account neither inherits it from the store nor resumes it.
        var other = OfficialRelayCreation()
        other.bind(to: .init(origin: origin, session: .init(token: "t", handle: "hubot", expiresAt: nil, userID: "2")),
                   restoring: pending)
        XCTAssertNotEqual(other.attempt.requestID, attempt.requestID)
        XCTAssertNil(other.attempt.boundRegion)
        let hubot = try await account.signIn(using: callback)
        XCTAssertNil(hubot.pendingCreation)
        XCTAssertNil(try store.read(origin)?.pendingCreation)
        // Another control plane, same account id: not its attempt either.
        XCTAssertFalse(pending.belongs(to: .init(origin: try ControlPlaneOrigin("https://other.example.com"), session: octocat)))

        // Sign-out removes it with the token.
        try store.write(octocat, for: origin)
        try account.recordPendingCreation(pending, token: octocat.token)
        try await account.signOut()
        XCTAssertNil(try store.read(origin))
    }

    func testRetryDeadlineSurvivesAClosedSheetAndIsWaitedOut() async throws {
        // A long `503 Retry-After`, then the sheet is closed: the reopened
        // one waits out what is left of it before anything is sent.
        let store = ControlPlaneMemoryStore()
        let origin = try ControlPlaneOrigin("https://control.example.com")
        let session = ControlPlaneSession(token: "platform-token-0000000000000001", handle: "octocat", expiresAt: nil, userID: "1")
        try store.write(session, for: origin)
        let account = ControlPlaneAccount(client: client(ControlPlaneTransportStub([])), store: store)
        let owner = OfficialRelayCreation.Owner(origin: origin, session: session)
        let start = ContinuousClock.now
        let wall = Date(timeIntervalSince1970: 1_800_000_000)
        let busy = ControlPlaneTransportStub([ControlPlaneTransportStub.json(503, ["error": "unavailable"], retryAfter: "7200")])
        var open = OfficialRelayCreation()
        open.bind(to: owner, now: start, wallNow: wall)
        var attempt = open.attempt
        let first = try await OfficialRelayProvisioner(client: client(busy), sleep: { _ in }, jitter: { 1 },
                                                       now: { start }, wallNow: { wall })
            .provision(keeping: open.pending, in: account, token: session.token, signing: "S1", agreement: "A1",
                       region: nil, attempt: &attempt)
        guard case .failed(.unavailable(retryAfter: .seconds(7200))) = first else { return XCTFail("\(first)") }
        open.attempt = attempt
        XCTAssertEqual(open.pending?.notBefore, 1_800_007_200)
        XCTAssertTrue(try account.recordPendingCreation(open.pending, token: session.token))

        // Reopened an hour later, in a new process with a new monotonic clock.
        let later = ContinuousClock.now + .seconds(5)
        var reopened = OfficialRelayCreation()
        reopened.bind(to: owner, restoring: try account.session()?.pendingCreation,
                      now: later, wallNow: wall.addingTimeInterval(3600))
        XCTAssertEqual(reopened.attempt.requestID, attempt.requestID)
        XCTAssertEqual(reopened.attempt.wait(at: later), .seconds(3600))
        XCTAssertEqual(reopened.pending?.notBefore, 1_800_007_200, "restoring does not move the deadline")
        let answered = ControlPlaneTransportStub([ControlPlaneTransportStub.json(201, [
            "workspace": "00000000-0000-4000-8000-000000000001", "device": "00000000-0000-4000-8000-000000000002",
            "token": relayToken, "relay_url": "https://relay.example.com"])])
        let slept = ControlPlaneBox<[(Duration, Int)]>([])
        var resumed = reopened.attempt
        resumed.resumeManually()
        let outcome = try await OfficialRelayProvisioner(
            client: client(answered), sleep: { delay in slept.mutate { $0.append((delay, answered.requests.count)) } },
            jitter: { 1 }, now: { later }, wallNow: { wall.addingTimeInterval(3600) })
            .provision(keeping: reopened.pending, in: account, token: session.token, signing: "S2", agreement: "A2",
                       region: nil, attempt: &resumed)
        guard case .provisioned = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(slept.value.map(\.0), [.seconds(3600)])
        XCTAssertEqual(slept.value.first?.1, 0, "the wait came before the request")
        XCTAssertEqual(answered.bodies.first?["request_id"] as? String, attempt.requestID.uuidString.lowercased())
    }

    func testRetryDeadlineIsKeptBeforeAnAutomaticRetrySleepsAndSurvivesCancellation() async throws {
        // A `503 Retry-After: 30` is retried automatically; the sheet is
        // closed while that sleep runs. The deadline is already in the
        // vault, so the reopened sheet waits it out before sending.
        let store = ControlPlaneMemoryStore()
        let origin = try ControlPlaneOrigin("https://control.example.com")
        let session = ControlPlaneSession(token: "platform-token-0000000000000001", handle: "octocat", expiresAt: nil, userID: "1")
        try store.write(session, for: origin)
        let account = ControlPlaneAccount(client: client(ControlPlaneTransportStub([])), store: store)
        let owner = OfficialRelayCreation.Owner(origin: origin, session: session)
        let start = ContinuousClock.now
        let wall = Date(timeIntervalSince1970: 1_800_000_000)
        let busy = ControlPlaneTransportStub([ControlPlaneTransportStub.json(503, ["error": "unavailable"], retryAfter: "30")])
        var open = OfficialRelayCreation()
        open.bind(to: owner, now: start, wallNow: wall)
        let pending = open.pending
        XCTAssertNil(pending?.notBefore)
        let seed = open.attempt
        let sleeping = ControlPlaneBox<[Duration]>([])
        let provisioner = OfficialRelayProvisioner(
            client: client(busy),
            sleep: { delay in
                sleeping.mutate { $0.append(delay) }
                throw CancellationError()
            },
            jitter: { 1 }, now: { start }, wallNow: { wall })
        do {
            var attempt = seed
            _ = try await provisioner.provision(keeping: pending, in: account, token: session.token,
                                                signing: "S1", agreement: "A1", region: nil, attempt: &attempt)
            XCTFail("the automatic retry was not cancelled")
        } catch is CancellationError {}
        XCTAssertEqual(sleeping.value, [.seconds(30)])
        XCTAssertEqual(busy.requests.count, 1)
        let kept = try XCTUnwrap(try account.session()?.pendingCreation)
        XCTAssertEqual(kept.requestID, seed.requestID)
        XCTAssertEqual(kept.notBefore, 1_800_000_030, "the deadline was kept before the sleep")

        // Reopened ten seconds later in a new process.
        let later = ContinuousClock.now + .seconds(5)
        var reopened = OfficialRelayCreation()
        reopened.bind(to: owner, restoring: kept, now: later, wallNow: wall.addingTimeInterval(10))
        XCTAssertEqual(reopened.attempt.requestID, seed.requestID)
        XCTAssertEqual(reopened.attempt.wait(at: later), .seconds(20))
        let answered = ControlPlaneTransportStub([ControlPlaneTransportStub.json(201, [
            "workspace": "00000000-0000-4000-8000-000000000001", "device": "00000000-0000-4000-8000-000000000002",
            "token": relayToken, "relay_url": "https://relay.example.com"])])
        let slept = ControlPlaneBox<[(Duration, Int)]>([])
        var resumed = reopened.attempt
        resumed.resumeManually()
        let outcome = try await OfficialRelayProvisioner(
            client: client(answered), sleep: { delay in slept.mutate { $0.append((delay, answered.requests.count)) } },
            jitter: { 1 }, now: { later }, wallNow: { wall.addingTimeInterval(10) })
            .provision(keeping: reopened.pending, in: account, token: session.token, signing: "S2", agreement: "A2",
                       region: nil, attempt: &resumed)
        guard case .provisioned = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(slept.value.map(\.0), [.seconds(20)])
        XCTAssertEqual(slept.value.first?.1, 0, "the wait came before the request")
        XCTAssertEqual(answered.bodies.first?["request_id"] as? String, seed.requestID.uuidString.lowercased())
    }

    func testRestoredRetryDeadlineInThePastOrFarFuture() throws {
        let origin = try ControlPlaneOrigin("https://control.example.com")
        let session = ControlPlaneSession(token: "t", handle: "octocat", expiresAt: nil, userID: "1")
        let owner = OfficialRelayCreation.Owner(origin: origin, session: session)
        let start = ContinuousClock.now
        let wall = Date(timeIntervalSince1970: 1_800_000_000)
        func pending(notBefore: Int64) throws -> OfficialRelayPendingCreation {
            let id = UUID().uuidString
            let json = #"{"request_id":"\#(id)","new":false,"not_before":\#(notBefore),"origin":"\#(origin.text)","account":"id:1"}"#
            return try JSONDecoder().decode(OfficialRelayPendingCreation.self, from: Data(json.utf8))
        }
        // Already past: no wait, and nothing carried forward.
        var past = OfficialRelayCreation()
        past.bind(to: owner, restoring: try pending(notBefore: 1_799_999_000), now: start, wallNow: wall)
        XCTAssertEqual(past.attempt.wait(at: start), .zero)
        XCTAssertNil(past.attempt.notBefore)
        XCTAssertNil(past.pending?.notBefore)
        // Further than the one-day ceiling (a clock that moved): cut to it.
        var far = OfficialRelayCreation()
        far.bind(to: owner, restoring: try pending(notBefore: 1_800_000_000 + 30 * 86_400), now: start, wallNow: wall)
        XCTAssertEqual(far.attempt.wait(at: start), .seconds(ControlPlaneClient.maximumRetryAfter))
        XCTAssertEqual(far.pending?.notBefore, 1_800_000_000 + ControlPlaneClient.maximumRetryAfter)
    }

    func testRequestIDThatCannotBeKeptIsNeverSent() async throws {
        let store = ControlPlaneMemoryStore()
        let origin = try ControlPlaneOrigin("https://control.example.com")
        let session = ControlPlaneSession(token: "platform-token-0000000000000001", handle: "octocat", expiresAt: nil, userID: "1")
        try store.write(session, for: origin)
        let stub = ControlPlaneTransportStub([])
        let account = ControlPlaneAccount(client: client(stub), store: store)
        let provisioner = OfficialRelayProvisioner(client: client(stub), sleep: { _ in })
        var creation = OfficialRelayCreation()
        creation.bind(to: .init(origin: origin, session: session))
        creation.attempt.startNewAttempt(createNew: true)
        let before = creation.attempt

        // The vault refuses the write: the keychain failure, zero requests,
        // and the attempt as it was, so Create tries the write again.
        store.refusesWrite = true
        var attempt = creation.attempt
        do {
            _ = try await provisioner.provision(keeping: creation.pending, in: account, token: session.token,
                                                signing: "S", agreement: "A", region: nil, attempt: &attempt)
            XCTFail("sent without keeping the id")
        } catch let error as ControlPlaneError {
            XCTAssertEqual(error, .keychain)
        }
        XCTAssertEqual(stub.requests.count, 0)
        XCTAssertEqual(attempt, before)
        XCTAssertNil(try store.read(origin)?.pendingCreation)

        // The stored sign-in is no longer this one: needs sign-in, nothing sent.
        store.refusesWrite = false
        try store.write(ControlPlaneSession(token: "platform-token-0000000000000002", handle: "octocat",
                                            expiresAt: nil, userID: "1"), for: origin)
        do {
            _ = try await provisioner.provision(keeping: creation.pending, in: account, token: session.token,
                                                signing: "S", agreement: "A", region: nil, attempt: &attempt)
            XCTFail("sent under a sign-in that is gone")
        } catch let error as ControlPlaneError {
            XCTAssertEqual(error, .unauthorized)
        }
        XCTAssertEqual(stub.requests.count, 0)
        XCTAssertNil(try store.read(origin)?.pendingCreation)

        // Kept: then, and only then, the request goes out.
        try store.write(session, for: origin)
        _ = try await provisioner.provision(keeping: creation.pending, in: account, token: session.token,
                                            signing: "S", agreement: "A", region: nil, attempt: &attempt)
        XCTAssertEqual(try store.read(origin)?.pendingCreation?.requestID, before.requestID)
        XCTAssertGreaterThan(stub.requests.count, 0)
    }

    func testPendingCreationWithoutARetryDeadlineStillDecodes() throws {
        // Written by an earlier commit of this branch: no `not_before`.
        let json = #"{"request_id":"00000000-0000-4000-8000-0000000000aa","new":true,"bound_region":"eu-west","#
            + #""origin":"https://control.example.com","account":"id:1"}"#
        let pending = try JSONDecoder().decode(OfficialRelayPendingCreation.self, from: Data(json.utf8))
        XCTAssertNil(pending.notBefore)
        XCTAssertEqual(pending.boundRegion, "eu-west")
        let start = ContinuousClock.now
        let attempt = OfficialRelayBootstrapAttempt(restoring: pending, now: start)
        XCTAssertEqual(attempt.wait(at: start), .zero)
        XCTAssertTrue(attempt.createNew)
    }

    func testSessionFromAnEarlierBuildStillDecodes() throws {
        let earlier = Data(#"{"token":"platform-token-0000000000000001","handle":"octocat"}"#.utf8)
        let session = try JSONDecoder().decode(ControlPlaneSession.self, from: earlier)
        XCTAssertEqual(session.token, "platform-token-0000000000000001")
        XCTAssertNil(session.userID)
        XCTAssertNil(session.pendingCreation)
        // And a pending attempt round-trips under its own keys.
        let origin = try ControlPlaneOrigin("https://control.example.com")
        var attempt = OfficialRelayBootstrapAttempt()
        attempt.startNewAttempt(createNew: true)
        var stored = session
        stored.pendingCreation = OfficialRelayPendingCreation(attempt, owner: .init(origin: origin, session: session))
        let data = try JSONEncoder().encode(stored)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let pending = try XCTUnwrap(object["pending_creation"] as? [String: Any])
        XCTAssertEqual(Set(pending.keys), ["request_id", "new", "origin", "account"])
        XCTAssertEqual(try JSONDecoder().decode(ControlPlaneSession.self, from: data), stored)
    }

    // MARK: Switching control plane

    func testSwitchingControlPlaneForgetsTheOldTokenBeforeRevokingIt() async throws {
        let store = ControlPlaneMemoryStore()
        let origin = try ControlPlaneOrigin("https://control.example.com")
        let old = ControlPlaneSession(token: "platform-token-0000000000000001", handle: "octocat", expiresAt: nil, userID: "1")
        try store.write(old, for: origin)
        let stub = ControlPlaneTransportStub([.success(.init(status: 204, body: Data()))])
        let account = ControlPlaneAccount(client: client(stub), store: store)
        let token = try account.forgetLocally()
        XCTAssertEqual(token, old.token)
        XCTAssertNil(try store.read(origin), "deleted before anything is sent")
        XCTAssertTrue(stub.requests.isEmpty)
        // The person signs back in there while the revocation is on its way:
        // it must leave the fresh token alone.
        let fresh = ControlPlaneSession(token: "platform-token-0000000000000002", handle: "octocat", expiresAt: nil, userID: "1")
        try store.write(fresh, for: origin)
        await account.revoke(try XCTUnwrap(token))
        XCTAssertEqual(try store.read(origin), fresh)
        XCTAssertEqual(stub.requests.last?.url?.path, "/api/v1/auth/logout")
        XCTAssertEqual(stub.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer " + old.token)
        // A vault that keeps the entry says so, and nothing is revoked.
        store.refusesDelete = true
        XCTAssertThrowsError(try account.forgetLocally()) { XCTAssertEqual($0 as? ControlPlaneError, .keychain) }
    }

    // MARK: Sign-in, token, sign-out

    /// A pending-creation update that read the stored sign-in, then a
    /// sign-out: the update cannot write the entry back after the delete.
    /// And one that starts while the delete is under way finds nothing and
    /// says it wrote nothing.
    func testPendingCreationUpdateNeverRecreatesASignedOutEntry() async throws {
        let origin = try ControlPlaneOrigin("https://control-interleave.example.com")
        let session = ControlPlaneSession(token: "platform-token-0000000000000001", handle: "octocat", expiresAt: nil, userID: "1")
        let pending = OfficialRelayPendingCreation(OfficialRelayBootstrapAttempt(), owner: .init(origin: origin, session: session))
        let client = ControlPlaneClient(origin: origin, transport: ControlPlaneTransportStub([]).transport)

        // The update reads first and stops there; the sign-out starts.
        let first = ControlPlaneGatedStore()
        try first.inner.write(session, for: origin)
        let account = ControlPlaneAccount(client: client, store: first)
        first.arm(.read)
        let update = Task.detached { try account.recordPendingCreation(pending, token: session.token) }
        first.entered.wait()
        let signOut = Task.detached { try await account.signOut(revoke: false) }
        try await Task.sleep(for: .milliseconds(100))
        first.release.signal()
        let wroteBeforeDelete = try await update.value
        try await signOut.value
        XCTAssertTrue(wroteBeforeDelete, "it finished whole before the delete began")
        XCTAssertNil(try first.inner.read(origin), "signed out stays signed out")

        // The sign-out is deleting; the update starts meanwhile.
        let second = ControlPlaneGatedStore()
        try second.inner.write(session, for: origin)
        let other = ControlPlaneAccount(client: client, store: second)
        second.arm(.delete)
        let deleting = Task.detached { try await other.signOut(revoke: false) }
        second.entered.wait()
        let late = Task.detached { try other.recordPendingCreation(pending, token: session.token) }
        try await Task.sleep(for: .milliseconds(100))
        second.release.signal()
        try await deleting.value
        let wrote = try await late.value
        XCTAssertFalse(wrote, "the update reports that it did not write")
        XCTAssertNil(try second.inner.read(origin), "and the entry is absent")
    }

    func testSignOutWithoutRevokingStillForgetsTheToken() async throws {
        let stub = ControlPlaneTransportStub([])
        let store = ControlPlaneMemoryStore()
        let origin = try ControlPlaneOrigin("https://control.example.com")
        try store.write(.init(token: "platform-token-0000000000000000", handle: "octocat", expiresAt: nil), for: origin)
        try await ControlPlaneAccount(client: client(stub), store: store).signOut(revoke: false)
        XCTAssertNil(try store.read(origin))
        XCTAssertTrue(stub.requests.isEmpty, "Privacy Mode sends nothing to the control plane")
    }

    func testSignOutReportsATokenTheVaultKept() async throws {
        let stub = ControlPlaneTransportStub([.success(.init(status: 204, body: Data()))])
        let store = ControlPlaneMemoryStore()
        let origin = try ControlPlaneOrigin("https://control.example.com")
        let session = ControlPlaneSession(token: "platform-token-0000000000000000", handle: "octocat", expiresAt: nil)
        try store.write(session, for: origin)
        store.refusesDelete = true
        do {
            try await ControlPlaneAccount(client: client(stub), store: store).signOut()
            XCTFail("a token still in the vault was reported as signed out")
        } catch { XCTAssertEqual(error as? ControlPlaneError, .keychain) }
        XCTAssertEqual(try store.read(origin), session, "still signed in, so still shown")
        XCTAssertEqual(ControlPlaneError.keychain.message(), L10n.Settings.DeviceSync.Error.unexpected)
    }

    func testSignInExchangesTheCodeWithTheVerifierAndStoresTheToken() async throws {
        let stub = ControlPlaneTransportStub([
            ControlPlaneTransportStub.json(200, ["token": "platform-token-0000000000000000000000000000",
                                                 "expires_at": "2026-01-01T00:00:00.000Z",
                                                 "user": ["id": "1", "handle": "octocat", "displayName": "Octo"]]),
            .success(.init(status: 204, body: Data())),
        ])
        let store = ControlPlaneMemoryStore()
        let account = ControlPlaneAccount(client: client(stub), store: store)
        let challenge = ControlPlaneBox<String?>(nil)
        let session = try await account.signIn(using: ScriptedAuthenticator { url in
            challenge.value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "code_challenge" }?.value
            return URL(string: "vibebar://auth/callback?code=\(self.code)")!
        })
        XCTAssertEqual(session.handle, "octocat")
        XCTAssertEqual(session.userID, "1")
        XCTAssertNotNil(session.expiresAt)
        XCTAssertEqual(try account.session(), session)
        let exchange = try XCTUnwrap(stub.bodies.first)
        XCTAssertEqual(exchange["code"] as? String, code)
        let verifier = try XCTUnwrap(exchange["code_verifier"] as? String)
        XCTAssertEqual(ControlPlanePKCE.challenge(for: verifier), challenge.value)
        // Another control plane never sees this token.
        XCTAssertNil(try store.read(ControlPlaneOrigin.default))

        try await account.signOut()
        XCTAssertNil(try account.session())
        XCTAssertEqual(stub.requests.last?.url?.path, "/api/v1/auth/logout")
        XCTAssertEqual(stub.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer " + session.token)
    }

    func testSignInFailuresAndRejectedCodesStoreNothing() async throws {
        let store = ControlPlaneMemoryStore()
        let denied = ControlPlaneAccount(client: client(.init([])), store: store)
        do {
            try await denied.signIn(using: ScriptedAuthenticator { _ in URL(string: "vibebar://auth/callback?error=access_denied")! })
            XCTFail("signed in")
        } catch { XCTAssertEqual(error as? ControlPlaneError, .signInFailed(.accessDenied)) }
        do {
            try await denied.signIn(using: ScriptedAuthenticator { _ in URL(string: "vibebar://auth/callback?code=x&state=y")! })
            XCTFail("signed in")
        } catch { XCTAssertEqual(error as? ControlPlaneError, .invalidCallback) }
        let replayed = ControlPlaneAccount(client: client(.init([ControlPlaneTransportStub.json(400, ["error": "invalid_grant"])])),
                                           store: store)
        do {
            try await replayed.signIn(using: ScriptedAuthenticator { _ in URL(string: "vibebar://auth/callback?code=\(self.code)")! })
            XCTFail("signed in")
        } catch { XCTAssertEqual(error as? ControlPlaneError, .invalidGrant) }
        XCTAssertNil(try store.read(try ControlPlaneOrigin("https://control.example.com")))
    }

    func testExpiredTokenAsksToSignInAgain() async throws {
        let stub = ControlPlaneTransportStub([ControlPlaneTransportStub.json(401, ["error": "unauthorized"])])
        var attempt = OfficialRelayBootstrapAttempt()
        let outcome = try await OfficialRelayProvisioner(client: client(stub), sleep: { _ in }).provision(
            token: "expired", signing: "S", agreement: "A", region: nil, attempt: &attempt)
        guard case .needsSignIn = outcome else { return XCTFail("\(outcome)") }
        let store = ControlPlaneMemoryStore()
        let origin = try ControlPlaneOrigin("https://control.example.com")
        try store.write(.init(token: "expired", handle: "octocat", expiresAt: nil), for: origin)
        ControlPlaneAccount(client: client(stub), store: store).forget()
        XCTAssertNil(try store.read(origin))
    }

    // MARK: Latency

    private func region(_ id: String, default isDefault: Bool = false) -> ControlPlaneRegion {
        ControlPlaneRegion(id: id, region: id, name: id.uppercased(),
                           relay: try! SyncRelayOrigin("https://\(id).example.com"), isDefault: isDefault)
    }

    func testFastestRegionWinsAndSilentOnesGoLast() async {
        let regions = [region("slow"), region("down", default: true), region("fast"), region("hangs")]
        let calls = ControlPlaneBox<[String: Int]>([:])
        let timings = await RelayRegionLatency.measure(regions, samples: 3, timeout: .milliseconds(200)) { origin in
            let host = origin.url.host!.components(separatedBy: ".")[0]
            let call = calls.mutate { $0[host, default: 0] += 1; return $0[host]! }
            switch host {
            case "slow": return .milliseconds(180 - call)
            case "fast": return call == 1 ? .milliseconds(400) : .milliseconds(20 + call)
            case "hangs":
                try? await Task.sleep(for: .seconds(30))
                return .milliseconds(1)
            default: return nil
            }
        }
        XCTAssertEqual(timings.map(\.region.id), ["fast", "slow", "down", "hangs"])
        XCTAssertEqual(timings.first?.milliseconds, 22)
        XCTAssertEqual(timings[1].milliseconds, 177)
        XCTAssertNil(timings[2].latency)
        XCTAssertEqual(calls.value["slow"], 3)
        XCTAssertEqual(RelayRegionLatency.preferred(timings)?.id, "fast")
    }

    func testWhenNoRegionAnswersTheDefaultComesFirst() {
        let timings = [RelayRegionTiming(region: region("b"), latency: nil),
                       RelayRegionTiming(region: region("z", default: true), latency: nil),
                       RelayRegionTiming(region: region("a"), latency: nil)]
        XCTAssertEqual(RelayRegionLatency.ordered(timings).map(\.region.id), ["z", "a", "b"])
    }

    // MARK: Bootstrap retries

    func testUnavailableAndLostAnswersRetryWithTheSameRequestID() {
        var attempt = OfficialRelayBootstrapAttempt()
        let id = attempt.requestID
        XCTAssertEqual(attempt.step(after: .network), .retry(after: .milliseconds(500)))
        XCTAssertEqual(attempt.step(after: .unavailable(retryAfter: .seconds(5))), .retry(after: .seconds(5)))
        XCTAssertEqual(attempt.step(after: .unavailable(retryAfter: nil)), .retry(after: .seconds(2)))
        XCTAssertEqual(attempt.step(after: .unavailable(retryAfter: .seconds(60))), .retry(after: .seconds(60)))
        XCTAssertEqual(attempt.step(after: .network), .failed(.network))
        XCTAssertEqual(attempt.requestID, id)
        attempt.resumeManually()
        XCTAssertEqual(attempt.step(after: .network), .retry(after: .milliseconds(500)))
        XCTAssertEqual(attempt.requestID, id)
    }

    func testRetryAfterIsNeverCutShort() {
        var attempt = OfficialRelayBootstrapAttempt()
        let id = attempt.requestID
        // Backoff longer than the server's wait: the longer one wins.
        XCTAssertEqual(attempt.step(after: .unavailable(retryAfter: .seconds(1)), jitter: 1), .retry(after: .seconds(1)))
        XCTAssertEqual(attempt.step(after: .unavailable(retryAfter: .zero), jitter: 1), .retry(after: .seconds(1)))
        // Longer than a minute: no automatic retry at all, and the person's
        // Try Again keeps the id.
        for wait in [Duration.seconds(61), .seconds(120), .seconds(300)] {
            XCTAssertEqual(attempt.step(after: .unavailable(retryAfter: wait)), .failed(.unavailable(retryAfter: wait)))
        }
        XCTAssertEqual(attempt.automaticRetries, 2)
        attempt.resumeManually()
        XCTAssertEqual(attempt.requestID, id)
    }

    func testManualRetryWaitsForRetryAfter() async throws {
        // The server's wait is remembered past the failure, for the person's
        // Retry as much as for an automatic one, and a new id keeps it too.
        let start = ContinuousClock.now
        var attempt = OfficialRelayBootstrapAttempt()
        XCTAssertEqual(attempt.wait(at: start), .zero)
        XCTAssertEqual(attempt.step(after: .unavailable(retryAfter: .seconds(120)), now: start),
                       .failed(.unavailable(retryAfter: .seconds(120))))
        attempt.resumeManually()
        XCTAssertEqual(attempt.wait(at: start), .seconds(120))
        XCTAssertEqual(attempt.wait(at: start + .seconds(100)), .seconds(20))
        XCTAssertEqual(attempt.wait(at: start + .seconds(121)), .zero)
        attempt.startNewAttempt()
        XCTAssertEqual(attempt.wait(at: start + .seconds(30)), .seconds(90))
        // Retries run out after an automatic series: the last Retry-After still holds.
        var spent = OfficialRelayBootstrapAttempt()
        for _ in 0..<OfficialRelayBootstrapAttempt.maximumAutomaticRetries {
            _ = spent.step(after: .unavailable(retryAfter: .seconds(10)), now: start)
        }
        XCTAssertEqual(spent.step(after: .unavailable(retryAfter: .seconds(45)), now: start),
                       .failed(.unavailable(retryAfter: .seconds(45))))
        spent.resumeManually()
        XCTAssertEqual(spent.wait(at: start), .seconds(45))

        // Through the provisioner: the first press stops on the long wait;
        // pressing Retry at once sleeps it out before anything is sent.
        let stub = ControlPlaneTransportStub([
            ControlPlaneTransportStub.json(503, ["error": "unavailable"], retryAfter: "120"),
            ControlPlaneTransportStub.json(201, ["workspace": "00000000-0000-4000-8000-000000000001",
                                                 "device": "00000000-0000-4000-8000-000000000002",
                                                 "token": relayToken, "relay_url": "https://relay.example.com"]),
        ])
        let slept = ControlPlaneBox<[(Duration, Int)]>([])
        let provisioner = OfficialRelayProvisioner(
            client: client(stub), sleep: { delay in slept.mutate { $0.append((delay, stub.requests.count)) } },
            jitter: { 1 }, now: { start })
        var pressed = OfficialRelayBootstrapAttempt()
        let first = try await provisioner.provision(token: "platform", signing: "S", agreement: "A", region: nil, attempt: &pressed)
        guard case .failed(.unavailable(retryAfter: .seconds(120))) = first else { return XCTFail("\(first)") }
        XCTAssertTrue(slept.value.isEmpty, "no automatic retry for a wait over a minute")
        pressed.resumeManually()
        let second = try await provisioner.provision(token: "platform", signing: "S", agreement: "A", region: nil, attempt: &pressed)
        guard case .provisioned = second else { return XCTFail("\(second)") }
        XCTAssertEqual(slept.value.map(\.0), [.seconds(120)])
        XCTAssertEqual(slept.value.first?.1, 1, "the wait came before the second request")
        XCTAssertEqual(stub.requests.count, 2)
        XCTAssertEqual(Set(stub.bodies.compactMap { $0["request_id"] as? String }).count, 1)
    }

    func testRetryAfterHeaderForms() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(ControlPlaneClient.retryDelay("30", now: now), .seconds(30))
        XCTAssertEqual(ControlPlaneClient.retryDelay(" 7 ", now: now), .seconds(7))
        // Kept whole up to the one-day sanity ceiling.
        XCTAssertEqual(ControlPlaneClient.retryDelay("7200", now: now), .seconds(7200))
        XCTAssertEqual(ControlPlaneClient.retryDelay("86400", now: now), .seconds(86400))
        XCTAssertEqual(ControlPlaneClient.retryDelay("100000", now: now), .seconds(86400))
        XCTAssertNil(ControlPlaneClient.retryDelay("-1", now: now))
        XCTAssertNil(ControlPlaneClient.retryDelay("soon", now: now))
        XCTAssertNil(ControlPlaneClient.retryDelay(nil, now: now))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        XCTAssertEqual(ControlPlaneClient.retryDelay(formatter.string(from: now.addingTimeInterval(90)), now: now), .seconds(90))
        XCTAssertEqual(ControlPlaneClient.retryDelay(formatter.string(from: now.addingTimeInterval(-90)), now: now), .zero)
        XCTAssertEqual(ControlPlaneClient.retryDelay(formatter.string(from: now.addingTimeInterval(7200)), now: now),
                       .seconds(7200))
    }

    func testRetryAfterOverAnHourIsWaitedOutWhole() async throws {
        // `Retry-After: 7200` from the wire: no automatic retry, and the
        // person's Retry waits the full two hours, not one.
        let start = ContinuousClock.now
        let stub = ControlPlaneTransportStub([
            ControlPlaneTransportStub.json(503, ["error": "unavailable"], retryAfter: "7200"),
            ControlPlaneTransportStub.json(201, ["workspace": "00000000-0000-4000-8000-000000000001",
                                                 "device": "00000000-0000-4000-8000-000000000002",
                                                 "token": relayToken, "relay_url": "https://relay.example.com"]),
        ])
        let slept = ControlPlaneBox<[Duration]>([])
        let provisioner = OfficialRelayProvisioner(client: client(stub), sleep: { delay in slept.mutate { $0.append(delay) } },
                                                   jitter: { 1 }, now: { start })
        var attempt = OfficialRelayBootstrapAttempt()
        let first = try await provisioner.provision(token: "platform", signing: "S", agreement: "A", region: nil, attempt: &attempt)
        guard case .failed(.unavailable(retryAfter: .seconds(7200))) = first else { return XCTFail("\(first)") }
        XCTAssertTrue(slept.value.isEmpty)
        attempt.resumeManually()
        XCTAssertEqual(attempt.wait(at: start + .seconds(3601)), .seconds(3599))
        let second = try await provisioner.provision(token: "platform", signing: "S", agreement: "A", region: nil, attempt: &attempt)
        guard case .provisioned = second else { return XCTFail("\(second)") }
        XCTAssertEqual(slept.value, [.seconds(7200)])
    }

    func testEveryOtherAnswerHasItsOwnStep() {
        var attempt = OfficialRelayBootstrapAttempt()
        let id = attempt.requestID
        XCTAssertEqual(attempt.step(after: .pendingReconciliation), .confirmNewAttempt)
        XCTAssertEqual(attempt.step(after: .workspaceExists([])), .workspaceExists([]))
        XCTAssertEqual(attempt.step(after: .unauthorized), .signIn)
        for error: ControlPlaneError in [.workspaceLimit, .accessClosed, .regionMismatch("eu-west"), .rateLimited, .unknownRegion,
                                         .workspaceSuspended, .tokenConflict, .forbidden, .invalidResponse] {
            XCTAssertEqual(attempt.step(after: error), .failed(error))
        }
        XCTAssertEqual(attempt.requestID, id, "no answer changes the id by itself")
        attempt.startNewAttempt()
        XCTAssertNotEqual(attempt.requestID, id)
        XCTAssertFalse(attempt.createNew)
        let second = attempt.requestID
        attempt.startNewAttempt(createNew: true)
        XCTAssertNotEqual(attempt.requestID, second)
        XCTAssertTrue(attempt.createNew)
    }

    func testProvisionerRetriesThenReturnsTheNewestCredential() async throws {
        let workspace = "00000000-0000-4000-8000-000000000001"
        let stub = ControlPlaneTransportStub([
            .failure(URLError(.networkConnectionLost)),
            ControlPlaneTransportStub.json(503, ["error": "unavailable"], retryAfter: "3"),
            ControlPlaneTransportStub.json(201, ["workspace": workspace, "device": "00000000-0000-4000-8000-000000000002",
                                                 "token": relayToken, "relay_url": "https://relay.example.com"]),
        ])
        let slept = ControlPlaneBox<[Duration]>([])
        var attempt = OfficialRelayBootstrapAttempt()
        let outcome = try await OfficialRelayProvisioner(client: client(stub), sleep: { delay in slept.mutate { $0.append(delay) } },
                                                         jitter: { 1 })
            .provision(token: "platform", signing: "S", agreement: "A", region: "default", attempt: &attempt)
        guard case let .provisioned(first) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(first.credential.workspace, workspace)
        XCTAssertEqual(slept.value, [.milliseconds(500), .seconds(3)])
        XCTAssertEqual(Set(stub.bodies.compactMap { $0["request_id"] as? String }), [attempt.requestID.uuidString.lowercased()])
        XCTAssertEqual(stub.requests.count, 3)
    }

    func testAccessClosedIsAFinalFailureWithItsOwnMessage() async throws {
        // The relay is not open to this account yet: one request, no retry,
        // no decision, the same id kept, and the early-access sentence.
        let stub = ControlPlaneTransportStub([ControlPlaneTransportStub.json(403, ["error": "access_closed"])])
        var attempt = OfficialRelayBootstrapAttempt()
        let id = attempt.requestID
        let slept = ControlPlaneBox<[Duration]>([])
        let outcome = try await OfficialRelayProvisioner(client: client(stub), sleep: { delay in slept.mutate { $0.append(delay) } })
            .provision(token: "platform", signing: "S", agreement: "A", region: nil, attempt: &attempt)
        guard case .failed(.accessClosed) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(stub.requests.count, 1)
        XCTAssertEqual(slept.value, [])
        XCTAssertEqual(attempt.automaticRetries, 0)
        XCTAssertEqual(attempt.requestID, id)

        XCTAssertEqual(ControlPlaneError.accessClosed.message(),
                       L10n.Settings.DeviceSync.Official.Error.accessClosed)
        XCTAssertNotEqual(ControlPlaneError.accessClosed.message(),
                          L10n.Settings.DeviceSync.Official.Error.unavailable)

        var state = DeviceSyncOfficialState(account: "octocat")
        state.regions = [RelayRegionTiming(region: region("a"), latency: nil)]
        state.failure = .accessClosed
        XCTAssertFalse(state.offersRetry)
        XCTAssertNil(state.decision)
    }

    func testProvisionerStopsForADecision() async throws {
        for (answer, expected) in [(ControlPlaneTransportStub.json(503, ["error": "pending_reconciliation"]), "confirm"),
                                   (ControlPlaneTransportStub.json(409, ["error": "workspace_exists", "workspaces": []]), "exists"),
                                   (ControlPlaneTransportStub.json(403, ["error": "workspace_limit"]), "failed")] {
            var attempt = OfficialRelayBootstrapAttempt()
            let outcome = try await OfficialRelayProvisioner(client: client(.init([answer])), sleep: { _ in })
                .provision(token: "platform", signing: "S", agreement: "A", region: nil, attempt: &attempt)
            switch (outcome, expected) {
            case (.confirmNewAttempt, "confirm"), (.workspaceExists, "exists"), (.failed(.workspaceLimit), "failed"): break
            default: XCTFail("\(outcome) for \(expected)")
            }
        }
    }
}

final class ControlPlaneBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    @discardableResult
    func mutate<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&stored) } }
}

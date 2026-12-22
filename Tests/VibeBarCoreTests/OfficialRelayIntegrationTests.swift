import Darwin
import Foundation
import XCTest
@testable import VibeBarCore

/// A stand-in for the hosted control plane, bound to 127.0.0.1 and shaped
/// after `vibe-bar-web-backend`'s `docs/API-V2.md`: native GitHub sign-in
/// (the GitHub leg replaced by an immediate redirect), PKCE code exchange,
/// sign-out, regions and bootstrap, which provisions the first device on
/// the real loopback Relay through its administration API — reissuing with
/// `replace` for a request id it has already seen, as the real one does.
/// `POST /test/drop-next` makes the next bootstrap do its work and then
/// close the connection without an answer.
final class LocalControlPlane {
    private var process: Process?
    private let exited = DispatchSemaphore(value: 0)
    private(set) var port = 0

    init(relay: LocalDeviceSyncRelay, root: URL) throws {
        guard let path = ProcessInfo.processInfo.environment["VIBEBAR_RELAY_SOURCE"], !path.isEmpty else {
            throw XCTSkip("Set VIBEBAR_RELAY_SOURCE to run the loopback control plane")
        }
        let python = ProcessInfo.processInfo.environment["VIBEBAR_RELAY_PYTHON"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: path).appendingPathComponent(".venv/bin/python")
        let directory = root.appendingPathComponent("control", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let token = directory.appendingPathComponent("admin")
        try Data(relay.adminToken.utf8).write(to: token)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: token.path)
        let process = Process()
        process.executableURL = python
        process.currentDirectoryURL = directory
        process.environment = ["PYTHONDONTWRITEBYTECODE": "1", "PYTHONNOUSERSITE": "1"]
        process.arguments = ["-I", "-u", "-c", Self.script, String(relay.port), relay.workspace]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [exited] _ in exited.signal() }
        try process.run()
        self.process = process
        var output = Data()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while !output.contains(0x0a), clock.now < deadline {
            var descriptor = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&descriptor, 1, 100)
            if ready < 0 { break }
            if ready == 0 { continue }
            let chunk = pipe.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            output.append(chunk)
        }
        guard let port = Int(String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) else {
            kill()
            throw SyncProtocolError("control_plane_start_failed")
        }
        self.port = port
    }

    deinit { kill() }

    func kill() {
        guard let process else { return }
        if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
        _ = exited.wait(timeout: .now() + 10)
        self.process = nil
    }

    var origin: ControlPlaneOrigin { get throws { try ControlPlaneOrigin("http://127.0.0.1:\(port)", allowLoopback: true) } }

    func call(_ method: String, _ path: String) async throws -> Data {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        return try await URLSession(configuration: .ephemeral).data(for: request).0
    }

    /// The bootstrap request ids in arrival order.
    func bootstrapLog() async throws -> [String] {
        try JSONDecoder().decode([String].self, from: await call("GET", "/test/log"))
    }

    private static let script = #"""
import base64, hashlib, json, pathlib, secrets, sys, threading, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

RELAY = "http://127.0.0.1:" + sys.argv[1]
WORKSPACE = sys.argv[2]
ADMIN = pathlib.Path("admin").read_text()
lock = threading.Lock()
challenges, tokens, requests, log = {}, set(), {}, []
drop = [False]

def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()

def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()

def admin(path, body):
    request = urllib.request.Request(RELAY + path, data=body, method="POST", headers={
        "Authorization": "Bearer " + ADMIN, "Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=10) as response:
        return json.loads(response.read())

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, status, value=None, headers=()):
        body = b"" if value is None else json.dumps(value).encode()
        self.send_response(status)
        for key, item in headers:
            self.send_header(key, item)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        return json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}")

    def bearer(self):
        value = self.headers.get("Authorization", "")
        return value[7:] if value.startswith("Bearer ") else None

    def do_GET(self):
        url = urlparse(self.path)
        if url.path == "/api/v1/auth/github/start":
            query = {key: values[0] for key, values in parse_qs(url.query).items()}
            challenge = query.get("code_challenge", "")
            if query.get("client") != "native" or query.get("code_challenge_method") != "S256" or len(challenge) != 43:
                return self.reply(400, {"error": "invalid_request"})
            code = b64(secrets.token_bytes(32))
            with lock:
                challenges[code] = challenge
            return self.reply(302, headers=[("Location", "vibebar://auth/callback?code=" + code)])
        if url.path == "/api/v2/regions":
            return self.reply(200, [{"id": "default", "region": "loopback", "name": "Loopback",
                                     "relay_url": RELAY, "default": True}])
        if url.path == "/test/log":
            with lock:
                return self.reply(200, list(log))
        self.reply(404, {"error": "not_found"})

    def do_POST(self):
        url = urlparse(self.path)
        if url.path == "/api/v1/auth/token":
            body = self.body()
            with lock:
                challenge = challenges.pop(body.get("code", ""), None)
            verifier = body.get("code_verifier", "")
            if challenge is None or b64(hashlib.sha256(verifier.encode()).digest()) != challenge:
                return self.reply(400, {"error": "invalid_grant"})
            token = b64(secrets.token_bytes(32))
            with lock:
                tokens.add(token)
            return self.reply(200, {"token": token, "expires_at": "2030-01-01T00:00:00.000Z", "user": {
                "id": "1", "handle": "example-user", "displayName": "Example", "avatarUrl": None, "isOperator": False}})
        if url.path == "/api/v1/auth/logout":
            with lock:
                tokens.discard(self.bearer())
            return self.reply(204)
        if url.path == "/test/drop-next":
            drop[0] = True
            return self.reply(204)
        if url.path == "/api/v2/bootstrap":
            with lock:
                if self.bearer() not in tokens:
                    return self.reply(401, {"error": "unauthorized"})
            body = self.body()
            request_id = body.get("request_id")
            if body.get("region") not in (None, "default"):
                return self.reply(400, {"error": "unknown_region"})
            with lock:
                log.append(request_id)
                known = request_id in requests
            keys = {"signing": body["signing"], "agreement": body["agreement"]}
            if known:
                issued = admin("/admin/v2/workspaces/" + WORKSPACE + "/first-device", canonical(dict(keys, replace=True)))
            else:
                issued = admin("/admin/v1/v2/devices", json.dumps(dict(keys, workspace=WORKSPACE)).encode())
            with lock:
                requests[request_id] = issued
                dropping, drop[0] = drop[0], False
            if dropping:
                self.close_connection = True
                self.connection.shutdown(2)
                return
            return self.reply(201, dict(issued, relay_url=RELAY))
        self.reply(404, {"error": "not_found"})

server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
"""#
}

/// Plays the browser: requests the start page and returns where its
/// redirect points instead of following it.
private struct LoopbackAuthenticator: ControlPlaneWebAuthenticating {
    private final class Stop: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    func authenticate(_ url: URL, callbackScheme: String) async throws -> URL {
        let session = URLSession(configuration: .ephemeral, delegate: Stop(), delegateQueue: nil)
        let (_, response) = try await session.data(from: url)
        guard let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"),
              let returned = URL(string: location), returned.scheme == callbackScheme else {
            throw ControlPlaneError.signInFailed(.unknown)
        }
        return returned
    }
}

final class OfficialRelayIntegrationTests: XCTestCase {
    /// The first roster fails to publish on an ordinary network error; a
    /// later Create asks the control plane again, which re-issues the
    /// credential for the same device with a new bearer and invalidates the
    /// stored one. The engine adopts it and publishes.
    func testReissuedCredentialReplacesTheStoredOneBeforeTheRosterIsPublished() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let control = try LocalControlPlane(relay: relay, root: root)
        defer { control.kill() }

        let client = ControlPlaneClient(origin: try control.origin, allowLoopback: true)
        let session = try await ControlPlaneAccount(client: client, store: ControlPlaneMemoryStore())
            .signIn(using: LoopbackAuthenticator())
        let engine = DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent("first").path),
                                      vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend),
                                      allowLoopback: true, attempts: 1)
        let draft = try await engine.prepareBootstrap()
        let provisioner = OfficialRelayProvisioner(client: client, sleep: { _ in })
        var attempt = OfficialRelayBootstrapAttempt()
        guard case let .provisioned(first) = try await provisioner.provision(
            token: session.token, signing: draft.signingPublicKey, agreement: draft.agreementPublicKey,
            region: "default", attempt: &attempt) else { return XCTFail("not provisioned") }

        // The relay is gone while the roster goes out: the credential and the
        // roster are stored, phase still bootstrap.
        relay.kill()
        do {
            try await engine.bootstrap(draft, credential: first.credential, origin: first.relay, recoverySaved: true)
            XCTFail("published without a relay")
        } catch {}
        try relay.start()

        // The sheet asks the control plane again. The real one re-issues for
        // the account's one unpublished group whatever the id; this stand-in
        // does it for an id it has seen, through the relay's first-device
        // route with `replace`: same device, new bearer, old one invalid.
        var again = attempt
        again.resumeManually()
        guard case let .provisioned(second) = try await provisioner.provision(
            token: session.token, signing: draft.signingPublicKey, agreement: draft.agreementPublicKey,
            region: "default", attempt: &again) else { return XCTFail("not re-issued") }
        XCTAssertEqual(second.credential.device, first.credential.device)
        XCTAssertNotEqual(second.credential.token, first.credential.token)

        try await engine.bootstrap(draft, credential: second.credential, origin: second.relay, recoverySaved: true)
        let membership = await engine.membership()
        XCTAssertEqual(membership?.device, first.credential.device)
        // The roster is out: a pairing can be announced, which needs a member.
        _ = try await engine.announcePairing()
    }

    func testSignInRegionsBootstrapAndSyncAgainstLoopbackControlPlaneAndRelay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let control = try LocalControlPlane(relay: relay, root: root)
        defer { control.kill() }

        let store = ControlPlaneMemoryStore()
        let client = ControlPlaneClient(origin: try control.origin, allowLoopback: true)
        let account = ControlPlaneAccount(client: client, store: store)
        let session = try await account.signIn(using: LoopbackAuthenticator())
        XCTAssertEqual(session.handle, "example-user")
        XCTAssertEqual(try account.session()?.token, session.token)

        // The real relay's /health, timed for real.
        let regions = try await client.regions()
        let timings = await RelayRegionLatency.measure(regions, samples: 2)
        let region = try XCTUnwrap(RelayRegionLatency.preferred(timings))
        XCTAssertEqual(region.id, "default")
        XCTAssertNotNil(timings.first?.latency)

        let vault = DeviceSyncTestVault()
        let first = DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent("first").path),
                                     vault: SyncIdentityStore(backend: vault.backend), allowLoopback: true, attempts: 1)
        let draft = try await first.prepareBootstrap()
        // The first answer is lost after the relay issued a credential; the
        // retry carries the same request id and receives a replacement.
        _ = try await control.call("POST", "/test/drop-next")
        var attempt = OfficialRelayBootstrapAttempt()
        let outcome = try await OfficialRelayProvisioner(client: client, sleep: { _ in }).provision(
            token: session.token, signing: draft.signingPublicKey, agreement: draft.agreementPublicKey,
            region: region.id, attempt: &attempt)
        guard case let .provisioned(issued) = outcome else { return XCTFail("\(outcome)") }
        let log = try await control.bootstrapLog()
        XCTAssertEqual(log, [attempt.requestID.uuidString.lowercased(), attempt.requestID.uuidString.lowercased()])
        XCTAssertEqual(issued.credential.workspace, relay.workspace)
        XCTAssertEqual(issued.relay, try relay.origin)

        try await first.bootstrap(draft, credential: issued.credential, origin: issued.relay, recoverySaved: true,
                                  collections: ["device", "usage"])
        let membership = await first.membership()
        XCTAssertNotNil(membership)

        // From here it is an ordinary group: a second device pairs with a code.
        let second = DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent("second").path),
                                      vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend),
                                      allowLoopback: true, attempts: 1)
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Other")
        _ = try await first.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()
        let payload = SyncJSON.object(["schema": .int(1), "kind": .string("usage_hour"), "id": .string("-/codex/2026-12-08T03/0"),
            "harness": .string("codex"), "hour": .string("2026-12-08T03:00:00Z"), "parser": .int(1), "via": .null,
            "events": .array([.object(["id": .null, "t": .int(1_796_698_800), "m": .string("example"),
                "s": .string("example-session"), "in": .int(7), "out": .int(0), "cr": .int(0), "cw": .int(0), "cw1h": .int(0)])])])
        try await first.submit(collection: "usage", changes: [.init(identifier: "-/codex/2026-12-08T03/0", payload: payload)])
        try await second.pull()
        let records = try await second.visibleRecords(owner: try XCTUnwrap(membership?.device), collection: "usage")
        XCTAssertEqual(records.first?["events"]?.items?.first?["in"], .int(7))

        // A replay of the same id after genesis is the server's to refuse;
        // signing out forgets the token here and on the control plane.
        try await account.signOut()
        XCTAssertNil(try account.session())
        var stale = OfficialRelayBootstrapAttempt()
        let afterSignOut = try await OfficialRelayProvisioner(client: client, sleep: { _ in }).provision(
            token: session.token, signing: draft.signingPublicKey, agreement: draft.agreementPublicKey,
            region: region.id, attempt: &stale)
        guard case .needsSignIn = afterSignOut else { return XCTFail("\(afterSignOut)") }
    }
}

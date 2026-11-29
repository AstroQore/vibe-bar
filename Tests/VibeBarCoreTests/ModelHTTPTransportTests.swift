import XCTest
@testable import VibeBarCore

/// `URLSessionModelTransport`, the one transport that reaches the network,
/// exercised through a `URLProtocol` stub: nothing leaves the process.
final class ModelHTTPTransportTests: XCTestCase {
    override func setUp() {
        super.setUp()
        ModelStubURLProtocol.reset()
    }

    override func tearDown() {
        ModelStubURLProtocol.reset()
        super.tearDown()
    }

    private var transport: URLSessionModelTransport {
        URLSessionModelTransport(configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ModelStubURLProtocol.self]
            return configuration
        })
    }

    private func request(_ url: String = "https://model.example.com/v1/chat/completions") -> ModelHTTPRequest {
        ModelHTTPRequest(
            url: URL(string: url)!,
            headers: ["Authorization": "Bearer \(syntheticModelKey)", "Content-Type": "application/json"],
            body: Data(#"{"hello":"world"}"#.utf8)
        )
    }

    func testDeliversStatusHeadersAndBodyAndSendsOnlyAGenericUserAgent() async throws {
        ModelStubURLProtocol.behavior = .respond(status: 200, headers: ["Retry-After": "3", "Content-Type": "application/json"], chunks: [Data(#"{"ok":true}"#.utf8)])
        let response = try await transport.send(request(), timeout: 5, maxResponseBytes: 1024)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.headers["retry-after"], "3")
        XCTAssertEqual(response.body, Data(#"{"ok":true}"#.utf8))

        let seen = try XCTUnwrap(ModelStubURLProtocol.lastRequest)
        XCTAssertEqual(seen.value(forHTTPHeaderField: "User-Agent"), "VibeBar")
        XCTAssertNil(seen.value(forHTTPHeaderField: "Cookie"), "no cookie is ever sent")
        XCTAssertEqual(seen.httpMethod, "POST")
        let userAgent = seen.value(forHTTPHeaderField: "User-Agent") ?? ""
        XCTAssertFalse(userAgent.contains(NSUserName()), "no user name in the request")
        XCTAssertFalse(userAgent.contains(ProcessInfo.processInfo.hostName), "no host name in the request")
    }

    func testNonSuccessStatusIsAResponseNotAnError() async throws {
        ModelStubURLProtocol.behavior = .respond(status: 429, headers: ["retry-after": "9"], chunks: [Data("{}".utf8)])
        let response = try await transport.send(request(), timeout: 5, maxResponseBytes: 1024)
        XCTAssertEqual(response.status, 429)
    }

    func testBodyOverTheLimitIsCutOff() async throws {
        let chunk = Data(repeating: 0x61, count: 600)
        ModelStubURLProtocol.behavior = .respond(status: 200, headers: [:], chunks: [chunk, chunk])
        do {
            _ = try await transport.send(request(), timeout: 5, maxResponseBytes: 1000)
            XCTFail("must throw")
        } catch {
            XCTAssertEqual(error as? ModelCallError, .responseTooLarge(limit: 1000))
        }
    }

    func testDeclaredContentLengthOverTheLimitIsRefusedUpFront() async throws {
        ModelStubURLProtocol.behavior = .respond(status: 200, headers: ["Content-Length": "5000000"], chunks: [Data("{}".utf8)])
        do {
            _ = try await transport.send(request(), timeout: 5, maxResponseBytes: 1000)
            XCTFail("must throw")
        } catch {
            XCTAssertEqual(error as? ModelCallError, .responseTooLarge(limit: 1000))
        }
    }

    func testRedirectsAreNeverFollowed() async throws {
        for target in ["https://evil.example.net/steal", "https://model.example.com/v2/moved"] {
            ModelStubURLProtocol.reset()
            ModelStubURLProtocol.behavior = .redirect(to: URL(string: target)!)
            do {
                _ = try await transport.send(request(), timeout: 5, maxResponseBytes: 1024)
                XCTFail("must throw for \(target)")
            } catch {
                XCTAssertEqual(error as? ModelCallError, .redirectRefused)
            }
            XCTAssertEqual(ModelStubURLProtocol.requestCount, 1, "the redirect target is never requested")
        }
    }

    func testCancellationStopsTheRequest() async throws {
        ModelStubURLProtocol.behavior = .hang
        let transport = self.transport
        let request = self.request()
        let task = Task { try await transport.send(request, timeout: 30, maxResponseBytes: 1024) }
        try await Task.sleep(for: .milliseconds(150))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("must throw")
        } catch {
            XCTAssertEqual(error as? ModelCallError, .cancelled)
        }
    }

    func testAlreadyCancelledTaskSendsNothing() async throws {
        ModelStubURLProtocol.behavior = .respond(status: 200, headers: [:], chunks: [Data("{}".utf8)])
        let transport = self.transport
        let request = self.request()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await transport.send(request, timeout: 5, maxResponseBytes: 1024)
        }
        do {
            _ = try await task.value
            XCTFail("must throw")
        } catch {
            XCTAssertEqual(error as? ModelCallError, .cancelled)
        }
        XCTAssertEqual(ModelStubURLProtocol.requestCount, 0)
    }

    func testTimeoutIsReported() async throws {
        ModelStubURLProtocol.behavior = .fail(URLError(.timedOut))
        do {
            _ = try await transport.send(request(), timeout: 1, maxResponseBytes: 1024)
            XCTFail("must throw")
        } catch {
            XCTAssertEqual(error as? ModelCallError, .timeout)
        }
    }

    func testWallClockTimeoutFiresOnAHungServer() async throws {
        ModelStubURLProtocol.behavior = .hang
        let started = Date()
        do {
            _ = try await transport.send(request(), timeout: 1, maxResponseBytes: 1024)
            XCTFail("must throw")
        } catch {
            XCTAssertEqual(error as? ModelCallError, .timeout)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testConnectionFailureIsNetwork() async throws {
        ModelStubURLProtocol.behavior = .fail(URLError(.cannotConnectToHost))
        do {
            _ = try await transport.send(request(), timeout: 5, maxResponseBytes: 1024)
            XCTFail("must throw")
        } catch {
            XCTAssertEqual(error as? ModelCallError, .network)
        }
    }
}

/// Serves `ModelHTTPTransportTests`. Separate from other suites' stubs so
/// their state cannot interfere.
final class ModelStubURLProtocol: URLProtocol, @unchecked Sendable {
    enum Behavior {
        case respond(status: Int, headers: [String: String], chunks: [Data])
        case redirect(to: URL)
        case fail(Error)
        case hang
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _behavior: Behavior = .hang
    nonisolated(unsafe) private static var _lastRequest: URLRequest?
    nonisolated(unsafe) private static var _requestCount = 0

    static var behavior: Behavior {
        get { lock.lock(); defer { lock.unlock() }; return _behavior }
        set { lock.lock(); _behavior = newValue; lock.unlock() }
    }

    static var lastRequest: URLRequest? {
        lock.lock(); defer { lock.unlock() }; return _lastRequest
    }

    static var requestCount: Int {
        lock.lock(); defer { lock.unlock() }; return _requestCount
    }

    static func reset() {
        lock.lock()
        _behavior = .hang
        _lastRequest = nil
        _requestCount = 0
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self._lastRequest = request
        Self._requestCount += 1
        let behavior = Self._behavior
        Self.lock.unlock()

        switch behavior {
        case let .respond(status, headers, chunks):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        case let .redirect(target):
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        case let .fail(error):
            client?.urlProtocol(self, didFailWithError: error)
        case .hang:
            break
        }
    }

    override func stopLoading() {}
}

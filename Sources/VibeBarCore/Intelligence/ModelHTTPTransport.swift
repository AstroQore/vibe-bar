import Foundation

/// One HTTP request the model layer sends. Built only by the clients in this
/// directory; nothing else decides what a model endpoint receives.
public struct ModelHTTPRequest: Equatable, Sendable {
    public var url: URL
    public var method: String
    /// Header names as sent. Never logged: the auth header is in here.
    public var headers: [String: String]
    public var body: Data?

    public init(url: URL, method: String = "POST", headers: [String: String] = [:], body: Data? = nil) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
    }
}

public struct ModelHTTPResponse: Equatable, Sendable {
    public var status: Int
    /// Lowercased header names.
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        self.body = body
    }
}

/// Sends one request and returns the status, headers and a bounded body.
///
/// Implementations throw only `ModelCallError`: `.timeout`, `.cancelled`,
/// `.network`, `.responseTooLarge` or `.redirectRefused`. A non-2xx status is
/// a response, not an error — the clients map it.
public protocol ModelHTTPTransport: Sendable {
    func send(_ request: ModelHTTPRequest, timeout: TimeInterval, maxResponseBytes: Int) async throws -> ModelHTTPResponse
}

/// The one transport that reaches the network.
///
/// What it guarantees, beyond `URLSession`'s defaults:
/// - an ephemeral session per request: no cookies stored or sent, no URL
///   cache, no credential storage;
/// - no redirect is followed at all, so neither the key nor the prompt can be
///   walked to a host the user did not configure;
/// - the body is counted as it arrives and the task is cancelled the moment
///   it passes `maxResponseBytes` (`URLSession.data(for:)` would buffer the
///   whole body before anyone could look at its size);
/// - `timeout` is the wall-clock ceiling for the whole exchange, not an idle
///   timer;
/// - cancelling the calling `Task` cancels the request.
///
/// The configuration is injectable so tests can install a `URLProtocol`.
public struct URLSessionModelTransport: ModelHTTPTransport {
    public typealias ConfigurationProvider = @Sendable () -> URLSessionConfiguration

    /// The only `User-Agent` this layer sends: no version, host or user.
    public static let userAgent = "VibeBar"

    private let makeConfiguration: ConfigurationProvider

    public init(configuration: @escaping ConfigurationProvider = { .ephemeral }) {
        self.makeConfiguration = configuration
    }

    public func send(_ request: ModelHTTPRequest, timeout: TimeInterval, maxResponseBytes: Int) async throws -> ModelHTTPResponse {
        if Task.isCancelled { throw ModelCallError.cancelled }

        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        urlRequest.timeoutInterval = timeout
        urlRequest.httpShouldHandleCookies = false
        urlRequest.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        urlRequest.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        let configuration = makeConfiguration()
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil

        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let sink = Sink(maxBytes: maxResponseBytes)
        let session = URLSession(configuration: configuration, delegate: sink, delegateQueue: queue)
        defer { session.invalidateAndCancel() }

        let task = session.dataTask(with: urlRequest)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ModelHTTPResponse, Error>) in
                sink.setFinish { continuation.resume(with: $0) }
                guard !Task.isCancelled else {
                    sink.cancelByCaller()
                    sink.complete(.failure(ModelCallError.cancelled))
                    return
                }
                task.resume()
            }
        } onCancel: {
            sink.cancelByCaller()
            task.cancel()
        }
    }

    /// Owns one exchange's byte budget. Counters are touched only on the
    /// session's serial delegate queue; the continuation hand-off and the
    /// caller's cancel flag cross threads and are locked.
    private final class Sink: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let maxBytes: Int
        private var buffer = Data()
        private var response: HTTPURLResponse?
        private var failure: ModelCallError?

        private let lock = NSLock()
        private var finish: ((Result<ModelHTTPResponse, Error>) -> Void)?
        private var cancelledByCaller = false

        init(maxBytes: Int) {
            self.maxBytes = maxBytes
        }

        func setFinish(_ handler: @escaping (Result<ModelHTTPResponse, Error>) -> Void) {
            lock.lock()
            finish = handler
            lock.unlock()
        }

        func complete(_ result: Result<ModelHTTPResponse, Error>) {
            lock.lock()
            let handler = finish
            finish = nil
            lock.unlock()
            handler?(result)
        }

        func cancelByCaller() {
            lock.lock()
            cancelledByCaller = true
            lock.unlock()
        }

        private var wasCancelledByCaller: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelledByCaller
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                failure = .invalidResponse
                completionHandler(.cancel)
                return
            }
            if http.expectedContentLength > 0, http.expectedContentLength > Int64(maxBytes) {
                failure = .responseTooLarge(limit: maxBytes)
                completionHandler(.cancel)
                return
            }
            self.response = http
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard failure == nil else { return }
            guard !wasCancelledByCaller else {
                dataTask.cancel()
                return
            }
            if buffer.count + data.count > maxBytes {
                failure = .responseTooLarge(limit: maxBytes)
                buffer = Data()
                dataTask.cancel()
                return
            }
            buffer.append(data)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // No redirect is followed, same host or not: the request carries
            // the key and the prompt, and only the configured URL gets them.
            failure = .redirectRefused
            completionHandler(nil)
            task.cancel()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if wasCancelledByCaller {
                complete(.failure(ModelCallError.cancelled))
            } else if let failure {
                complete(.failure(failure))
            } else if let error {
                complete(.failure(Self.map(error)))
            } else if let response {
                var headers: [String: String] = [:]
                for (key, value) in response.allHeaderFields {
                    if let key = key as? String, let value = value as? String {
                        headers[key.lowercased()] = value
                    }
                }
                complete(.success(ModelHTTPResponse(status: response.statusCode, headers: headers, body: buffer)))
            } else {
                complete(.failure(ModelCallError.invalidResponse))
            }
        }

        static func map(_ error: Error) -> ModelCallError {
            guard let urlError = error as? URLError else { return .network }
            switch urlError.code {
            case .timedOut: return .timeout
            case .cancelled: return .cancelled
            default: return .network
            }
        }
    }
}

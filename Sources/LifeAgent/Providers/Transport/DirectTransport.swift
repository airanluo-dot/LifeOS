import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization

/// No ambient cookies, URL credentials, retries or redirects. Credentialed requests
/// get independent ephemeral sessions inside the macOS service.
enum DirectTransport {
    private static func configuration(timeout: TimeInterval) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = timeout
        configuration.timeoutIntervalForRequest = timeout
        return configuration
    }

    #if os(Linux)
    // swift-corelibs-foundation 6.2 can retain its _MultiHandle from a socket-close
    // callback while destroying an idle TLS connection pool. Use a process-lifetime
    // ephemeral session for anonymous CLI requests, with a different delegate per task.
    private static let anonymousSession = URLSession(configuration: configuration(timeout: 600),
                                                     delegate: AnonymousRouter(), delegateQueue: nil)
    #endif

    /// A POST is safe to retry only on positive evidence it never made it to the service.
    /// In particular, zero metered body bytes alone do not prove a timeout was pre-dispatch.
    static func failureKind(_ code: URLError.Code?, posting: Bool, responded: Bool, sent: Int64) -> ModelError.Kind {
        let beforeConnection: Set<URLError.Code> = [
            .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet,
            .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
            .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .appTransportSecurityRequiresSecureConnection
        ]
        if let code, beforeConnection.contains(code), !responded, sent == 0 { return .offline }
        if posting { return .outcomeUnknown }
        if code == .timedOut { return .timedOut }
        if code == .cancelled { return .cancelled }
        return .offline
    }

    static func execute(_ request: TransportRequest, consume: @escaping @Sendable (Data) throws -> Void) async throws {
        try request.check()
        guard !Task.isCancelled else { throw ModelError(.cancelled) }
        if request.operation == .probe {
            #if os(macOS) && LIFEOS_NETWORK_SERVICE
            return try consume(Data("LifeOSNetwork-v1".utf8))
            #else
            throw ModelError(.unavailable)
            #endif
        }
        let destination: URL
        var token: String?
        if request.operation == .repository {
            guard let url = URL(string: request.service) else { throw ModelError(.invalidEndpoint) }
            destination = url
        } else {
            let root = try ServiceRoot(request.service, loopbackOnly: request.loopbackOnly)
            let binding = ModelCredentials.binding(request, root: root)
            switch request.operation {
            case .saveCredential:
                return try ModelCredentials.set(binding, bytes: request.payload)
            case .deleteCredential:
                return try ModelCredentials.set(binding, bytes: nil)
            case .hasCredential:
                return try consume(Data([try ModelCredentials.token(binding) == nil ? 0 : 1]))
            case .models, .chat:
                destination = try root.url(forChat: request.operation == .chat)
                token = try ModelCredentials.token(binding)
            case .probe, .repository: throw ModelError(.invalidEndpoint)
            }
        }
        let posting = request.operation == .chat
        let seconds = TimeInterval(request.timeout)
        var message = URLRequest(url: destination, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: seconds)
        message.setValue("LifeOS/0.3", forHTTPHeaderField: "User-Agent")
        message.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let token { message.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if posting {
            message.httpMethod = "POST"
            message.httpBody = request.payload
            message.setValue(request.id.uuidString, forHTTPHeaderField: "Idempotency-Key")
            message.setValue("application/json", forHTTPHeaderField: "Content-Type")
            message.setValue("text/event-stream, application/json", forHTTPHeaderField: "Accept")
        } else {
            message.httpMethod = "GET"
            message.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        let (chunks, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let delegate = TransportDelegate(request: request, sink: continuation)
        #if os(Linux)
        // Use the task below for the actual deadline. FoundationNetworking's
        // own timer must not expire while it waits for a redirect decision.
        message.timeoutInterval = seconds + 5
        let task = anonymousSession.dataTask(with: message)
        task.delegate = delegate
        defer {
            continuation.finish()
            delegate.cancel(task)
        }
        #else
        let configuration = Self.configuration(timeout: seconds)
        #if os(macOS)
        configuration.waitsForConnectivity = false
        // A local endpoint must not become an outbound request through a configured HTTP proxy.
        if destination.host == "127.0.0.1" || destination.host == "[::1]" || destination.host == "::1" {
            configuration.connectionProxyDictionary = [
                "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
            ]
        }
        #endif
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: message)
        defer {
            continuation.finish()
            session.invalidateAndCancel()
        }
        #endif
        guard !Task.isCancelled else { throw ModelError(.cancelled) }
        task.resume()
        let timeout = Task {
            do {
                try await Task.sleep(for: .seconds(request.timeout))
                continuation.finish(throwing: ModelError(posting ? .outcomeUnknown : .timedOut))
                delegate.cancel(task)
            } catch { /* The request finished. */ }
        }
        defer { timeout.cancel() }
        let interrupted = ModelError(posting ? .outcomeUnknown : .cancelled)
        do {
            try await withTaskCancellationHandler {
                for try await data in chunks {
                    guard !Task.isCancelled else { throw interrupted }
                    try consume(data)
                }
                guard !Task.isCancelled else { throw interrupted }
            } onCancel: {
                delegate.cancel(task)
            }
        } catch let error as ModelError { throw error }
          catch { throw interrupted }
    }
}

#if os(Linux)
/// Corelibs delivers some callbacks directly to the task delegate and others to
/// the session delegate. Route the latter by task identity, never by address or order.
private final class AnonymousRouter: NSObject, URLSessionDataDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest new: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let target = task.delegate as? TransportDelegate else { completionHandler(nil); return }
        target.urlSession(session, task: task, willPerformHTTPRedirection: response,
                          newRequest: new, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let target = task.delegate as? TransportDelegate else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        target.urlSession(session, task: task, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let target = dataTask.delegate as? TransportDelegate else { completionHandler(.cancel); return }
        target.urlSession(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        (dataTask.delegate as? TransportDelegate)?.urlSession(session, dataTask: dataTask, didReceive: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        (task.delegate as? TransportDelegate)?.urlSession(session, task: task, didCompleteWithError: error)
    }
}
#endif

private final class TransportDelegate: NSObject, URLSessionDataDelegate {
    let request: TransportRequest
    let sink: AsyncThrowingStream<Data, Error>.Continuation
    let received = Mutex((bytes: 0, chunks: 0))
    #if os(Linux)
    private let cancelled = Mutex(false)
    #endif

    init(request: TransportRequest, sink: AsyncThrowingStream<Data, Error>.Continuation) {
        self.request = request
        self.sink = sink
    }

    func cancel(_ task: URLSessionTask) {
        #if os(Linux)
        guard cancelled.withLock({ already in
            guard !already else { return false }
            already = true
            return true
        }) else { return }
        #endif
        task.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest new: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // Returning nil makes the original 3xx the final response. Report it
        // from didReceive, never wake the consumer before answering this callback.
        #if os(Linux)
        // Corelibs queues the decision on the task's serial work queue. Calling
        // it after cancel() has already torn down the redirect state traps in
        // HTTPURLProtocol. Order enqueueing the denial against every cancellation.
        cancelled.withLock { stopped in
            if !stopped { completionHandler(nil) }
        }
        #else
        completionHandler(nil)
        #endif
    }

    /// The only application credential is the explicitly bound bearer token.
    /// Trust evaluation remains the operating system's job. Never supply Basic,
    /// Digest, integrated credentials or a client identity to a challenge.
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        #if os(macOS)
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        #endif
        let status = (challenge.failureResponse as? HTTPURLResponse)?.statusCode
        sink.finish(throwing: ModelError(.rejected, httpStatus: status))
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, response.url == dataTask.originalRequest?.url else {
            sink.finish(throwing: ModelError(request.operation == .chat ? .outcomeUnknown : .invalidResponse))
            completionHandler(.cancel)
            return
        }
        let status = http.statusCode
        guard status == 200 else {
            let kind: ModelError.Kind = switch status {
            case 300..<400: .redirectDenied
            case 429: .rateLimited
            // A proxy can time out while upstream generation continues. An
            // idempotency conflict may denote a previously accepted operation.
            case 408, 409: request.operation == .chat ? .outcomeUnknown : .rejected
            case 400..<500: .rejected
            default: request.operation == .chat ? .outcomeUnknown : .invalidResponse
            }
            let delay = status == 429 ? Self.retryAfter(http) : nil
            sink.finish(throwing: ModelError(kind, httpStatus: status, retryAfterSeconds: delay))
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength <= request.maxBytes else {
            sink.finish(throwing: ModelError(request.operation == .chat ? .outcomeUnknown : .tooLarge,
                                              httpStatus: status))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        let withinLimit = received.withLock {
            guard $0.bytes <= request.maxBytes - data.count, $0.chunks < 65_536 else { return false }
            $0.bytes += data.count
            $0.chunks += 1
            return true
        }
        guard withinLimit else {
            sink.finish(throwing: ModelError(request.operation == .chat ? .outcomeUnknown : .tooLarge))
            cancel(dataTask)
            return
        }
        sink.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Corelibs can omit didReceive for a redirect without a Location.
        if let status = (task.response as? HTTPURLResponse)?.statusCode, (300..<400).contains(status) {
            sink.finish(throwing: ModelError(.redirectDenied, httpStatus: status))
            return
        }
        if let error {
            let kind = DirectTransport.failureKind((error as? URLError)?.code,
                posting: request.operation == .chat, responded: task.response != nil, sent: task.countOfBytesSent)
            sink.finish(throwing: ModelError(kind))
        } else {
            sink.finish()
        }
    }

    static func retryAfter(_ response: HTTPURLResponse) -> Int? {
        let limit = 604_800 // The scheduler records up to seven days.
        guard let value = response.value(forHTTPHeaderField: "Retry-After") else {
            guard let raw = response.value(forHTTPHeaderField: "retry-after-ms"),
                  let milliseconds = Int(raw), milliseconds >= 0 else { return nil }
            return (min(milliseconds, limit * 1_000) + 999) / 1_000
        }
        guard value.utf8.count <= 128 else { return nil }
        if let seconds = Int(value), seconds >= 0 { return min(seconds, limit) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else { return nil }
        return min(max(Int(ceil(date.timeIntervalSinceNow)), 0), limit)
    }
}

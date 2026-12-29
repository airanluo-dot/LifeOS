import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization

/// One ephemeral connection per operation. No ambient cookies, URL credentials, retries or redirects.
enum DirectTransport {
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
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = seconds
        configuration.timeoutIntervalForRequest = seconds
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
        let (chunks, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let delegate = TransportDelegate(request: request, sink: continuation)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: message)
        defer {
            continuation.finish()
            session.invalidateAndCancel()
        }
        guard !Task.isCancelled else { throw ModelError(.cancelled) }
        task.resume()
        let timeout = Task {
            do {
                try await Task.sleep(for: .seconds(request.timeout))
                continuation.finish(throwing: ModelError(posting ? .outcomeUnknown : .timedOut))
                task.cancel()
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
                task.cancel()
            }
        } catch let error as ModelError { throw error }
          catch { throw interrupted }
    }
}

private final class TransportDelegate: NSObject, URLSessionDataDelegate {
    let request: TransportRequest
    let sink: AsyncThrowingStream<Data, Error>.Continuation
    let received = Mutex((bytes: 0, chunks: 0))

    init(request: TransportRequest, sink: AsyncThrowingStream<Data, Error>.Continuation) {
        self.request = request
        self.sink = sink
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest new: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        sink.finish(throwing: ModelError(.redirectDenied, httpStatus: response.statusCode))
        completionHandler(nil)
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
            sink.finish(throwing: ModelError(.invalidResponse))
            completionHandler(.cancel)
            return
        }
        let status = http.statusCode
        guard status == 200 else {
            let kind: ModelError.Kind = switch status {
            case 300..<400: .redirectDenied
            case 429: .rateLimited
            case 400..<500: .rejected
            default: request.operation == .chat ? .outcomeUnknown : .invalidResponse
            }
            let delay = status == 429 ? Self.retryAfter(http.value(forHTTPHeaderField: "Retry-After")) : nil
            sink.finish(throwing: ModelError(kind, httpStatus: status, retryAfterSeconds: delay))
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength <= request.maxBytes else {
            sink.finish(throwing: ModelError(.tooLarge))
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
            sink.finish(throwing: ModelError(.tooLarge))
            dataTask.cancel()
            return
        }
        sink.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            let issue = error as? URLError
            let beforeConnection: Set<URLError.Code> = [
                .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet,
                .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .appTransportSecurityRequiresSecureConnection
            ]
            let kind: ModelError.Kind
            if let issue, beforeConnection.contains(issue.code), task.response == nil, task.countOfBytesSent <= 0 {
                kind = .offline
            } else if request.operation == .chat {
                kind = .outcomeUnknown
            } else if issue?.code == .timedOut {
                kind = .timedOut
            } else if issue?.code == .cancelled {
                kind = .cancelled
            } else {
                kind = .offline
            }
            sink.finish(throwing: ModelError(kind))
        } else {
            sink.finish()
        }
    }

    static func retryAfter(_ value: String?) -> Int? {
        guard let value, value.utf8.count <= 128 else { return nil }
        if let seconds = Int(value), seconds >= 0 { return min(seconds, 86_400) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else { return nil }
        return min(max(Int(ceil(date.timeIntervalSinceNow)), 0), 86_400)
    }
}

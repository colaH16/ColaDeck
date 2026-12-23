import Foundation
import DeckCore

@MainActor protocol HASocket: AnyObject {
    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void)
    func send(_ text: String)
    func cancel()
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor final class LiveSocket: HASocket {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let endpoint: URL
    private var listener: Task<Void, Never>?

    init(endpoint: URL) {
        self.endpoint = endpoint
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        if endpoint.scheme == "ws" {
            // Direct numeric LAN endpoints must not use a configured HTTP proxy.
            config.connectionProxyDictionary = [
                "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
            ]
        }
        session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        task = session.webSocketTask(with: endpoint)
        task.maximumMessageSize = HAIncoming.maxFrameBytes
    }

    // Foundation reports the HTTPS upgrade request on macOS. Allow exactly
    // the original endpoint or that same request with the transport scheme.
    nonisolated static func matches(_ current: URL?, endpoint: URL) -> Bool {
        guard let current, let scheme = endpoint.scheme else { return false }
        let transport: String
        switch scheme {
        case "wss": transport = "https"
        case "ws": transport = "http"
        default: return false
        }
        return current.absoluteString == endpoint.absoluteString ||
            current.absoluteString == transport + endpoint.absoluteString.dropFirst(scheme.count)
    }

    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) {
        task.resume()
        listener = Task.detached { [task, endpoint] in
            do {
                while !Task.isCancelled {
                    let message = try await task.receive()
                    guard LiveSocket.matches(task.currentRequest?.url, endpoint: endpoint) else { break }
                    let data: Data
                    switch message {
                    case .string(let string): data = Data(string.utf8)
                    case .data(let bytes): data = bytes
                    @unknown default: throw HAWireError.malformedFrame
                    }
                    let incoming = try HAIncoming.parse(data)
                    guard !Task.isCancelled else { return }
                    await callback(incoming)
                }
            } catch { /* never log a response or an authentication payload */ }
            if !Task.isCancelled { await callback(nil) }
        }
    }

    func send(_ text: String) {
        task.send(.string(text)) { [task] error in
            if error != nil { task.cancel(with: .goingAway, reason: nil) }
        }
    }

    func cancel() {
        listener?.cancel()
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}

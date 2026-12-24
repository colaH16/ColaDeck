import CryptoKit
import Foundation

enum OBSFailure: Error, Equatable, Sendable {
    case offline, authentication, insecure, malformed, timeout, rejected(Int)
}

enum OBSRequest: String, Sendable, CaseIterable {
    case version = "GetVersion"
    case bufferStatus = "GetReplayBufferStatus"
    case recordStatus = "GetRecordStatus"
    case startBuffer = "StartReplayBuffer"
    case stopBuffer = "StopReplayBuffer"
    case saveReplay = "SaveReplayBuffer"
    case startRecord = "StartRecord"
    case stopRecord = "StopRecord"
    case split = "SplitRecordFile"
}

enum OBSData: Sendable, Equatable {
    case none
    case available(Set<String>)
    case buffer(Bool)
    case recording(active: Bool, paused: Bool)
}

enum OBSMessage: Sendable, Equatable {
    case response(id: String, request: OBSRequest, code: Int, data: OBSData)
    case buffer(Bool)
    case recording(active: Bool, paused: Bool)
    /// The output is between stable states; any cached state is invalid.
    case bufferTransition, recordTransition
    case replaySaved, fileChanged
}

@MainActor
protocol OBSWire: AnyObject {
    /// Returns once OBS has accepted authentication. The handshake is time limited.
    func open(port: UInt16, password: String) async throws
    /// Sends only. The response arrives through `receive()`; nothing is retried.
    func send(_ request: OBSRequest, id: String) async throws
    /// Supports one reader at a time. Rejected requests are still returned as `.response`.
    func receive() async throws -> OBSMessage
    func close()
}

// MARK: - Codec

struct OBSChallenge: Decodable, Equatable, Sendable {
    let challenge: String
    let salt: String
}

/// Pure obs-websocket v5 JSON encoding and strict decoding.
enum OBSCodec {
    static let subprotocol = "obswebsocket.json"
    static let rpcVersion = 1
    static let outputsSubscription = 64
    static let success = 100

    private struct Head: Decodable { let op: Int }
    fileprivate struct Envelope<Body> { let op: Int; let d: Body }
    private struct Hello: Decodable { let rpcVersion: Int; let authentication: OBSChallenge? }
    private struct Identify: Encodable {
        let rpcVersion: Int
        let authentication: String
        let eventSubscriptions: Int
    }
    private struct Identified: Decodable { let negotiatedRpcVersion: Int }
    private struct Request: Encodable { let requestType: String; let requestId: String }
    private struct EventKind: Decodable { let eventType: String }
    private struct Event: Decodable {
        struct Fields: Decodable {
            let outputActive: Bool?
            let outputState: String?
            let savedReplayPath: String?
            let newOutputPath: String?
        }
        let eventData: Fields
    }
    private struct Response: Decodable {
        struct Status: Decodable { let result: Bool; let code: Int }
        struct Fields: Decodable {
            let availableRequests: [String]?
            let outputActive: Bool?
            let outputPaused: Bool?
        }
        let requestType: String
        let requestId: String
        let requestStatus: Status
        let responseData: Fields?
    }

    static func digest(_ text: String) -> String {
        Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
    }

    static func authentication(password: String, challenge: OBSChallenge) -> String {
        digest(digest(password + challenge.salt) + challenge.challenge)
    }

    static func hello(_ text: String) throws -> OBSChallenge {
        let hello = try body(Hello.self, op: 0, in: text)
        guard hello.rpcVersion >= rpcVersion else { throw OBSFailure.malformed }
        guard let challenge = hello.authentication else { throw OBSFailure.insecure }
        guard !challenge.challenge.isEmpty, !challenge.salt.isEmpty else { throw OBSFailure.malformed }
        return challenge
    }

    static func identify(password: String, challenge: OBSChallenge) throws -> String {
        try encode(op: 1, Identify(
            rpcVersion: rpcVersion,
            authentication: authentication(password: password, challenge: challenge),
            eventSubscriptions: outputsSubscription
        ))
    }

    static func identified(_ text: String) throws {
        guard try body(Identified.self, op: 2, in: text).negotiatedRpcVersion == rpcVersion else {
            throw OBSFailure.malformed
        }
    }

    static func request(_ request: OBSRequest, id: String) throws -> String {
        try encode(op: 6, Request(requestType: request.rawValue, requestId: id))
    }

    /// Returns nil for well-formed events the app does not use.
    static func message(_ text: String) throws -> OBSMessage? {
        guard let head = try? JSONDecoder().decode(Head.self, from: Data(text.utf8)) else {
            throw OBSFailure.malformed
        }
        switch head.op {
        case 5: return try event(text)
        case 7: return try response(text)
        default: throw OBSFailure.malformed
        }
    }

    static func failure(closeCode: Int) -> OBSFailure {
        switch closeCode {
        case 4009: .authentication
        case 4010: .malformed
        default: .offline
        }
    }

    private static func event(_ text: String) throws -> OBSMessage? {
        let kind = try body(EventKind.self, op: 5, in: text).eventType
        let used = ["RecordStateChanged", "ReplayBufferStateChanged", "RecordFileChanged", "ReplayBufferSaved"]
        guard used.contains(kind) else { return nil }
        let fields = try body(Event.self, op: 5, in: text).eventData

        // Paths are checked for presence and then dropped.
        if kind == "ReplayBufferSaved" || kind == "RecordFileChanged" {
            let saved = kind == "ReplayBufferSaved"
            guard let path = saved ? fields.savedReplayPath : fields.newOutputPath, !path.isEmpty else {
                throw OBSFailure.malformed
            }
            return saved ? .replaySaved : .fileChanged
        }

        guard let active = fields.outputActive, let state = fields.outputState else {
            throw OBSFailure.malformed
        }
        let record = kind == "RecordStateChanged"
        switch (state, active) {
        case ("OBS_WEBSOCKET_OUTPUT_STARTING", _), ("OBS_WEBSOCKET_OUTPUT_STOPPING", _):
            return record ? .recordTransition : .bufferTransition
        case ("OBS_WEBSOCKET_OUTPUT_STARTED", true):
            return record ? .recording(active: true, paused: false) : .buffer(true)
        case ("OBS_WEBSOCKET_OUTPUT_STOPPED", false):
            return record ? .recording(active: false, paused: false) : .buffer(false)
        case ("OBS_WEBSOCKET_OUTPUT_RESUMED", true) where record:
            return .recording(active: true, paused: false)
        // OBS reports outputActive == false while paused, so the state name is authoritative.
        case ("OBS_WEBSOCKET_OUTPUT_PAUSED", _) where record:
            return .recording(active: true, paused: true)
        default:
            throw OBSFailure.malformed
        }
    }

    private static func response(_ text: String) throws -> OBSMessage {
        let response = try body(Response.self, op: 7, in: text)
        let status = response.requestStatus
        guard let request = OBSRequest(rawValue: response.requestType),
              !response.requestId.isEmpty,
              status.result == (status.code == success)
        else { throw OBSFailure.malformed }

        var data = OBSData.none
        if status.result {
            let fields = response.responseData
            switch request {
            case .version:
                guard let names = fields?.availableRequests, !names.isEmpty else { throw OBSFailure.malformed }
                data = .available(Set(names))
            case .bufferStatus:
                guard let active = fields?.outputActive else { throw OBSFailure.malformed }
                data = .buffer(active)
            case .recordStatus:
                guard let active = fields?.outputActive, let paused = fields?.outputPaused, active || !paused else {
                    throw OBSFailure.malformed
                }
                data = .recording(active: active, paused: paused)
            case .startBuffer, .stopBuffer, .saveReplay, .startRecord, .stopRecord, .split:
                break
            }
        }
        return .response(id: response.requestId, request: request, code: status.code, data: data)
    }

    private static func body<T: Decodable>(_ type: T.Type, op: Int, in text: String) throws -> T {
        guard let frame = try? JSONDecoder().decode(Envelope<T>.self, from: Data(text.utf8)), frame.op == op else {
            throw OBSFailure.malformed
        }
        return frame.d
    }

    private static func encode<T: Encodable>(op: Int, _ body: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try encoder.encode(Envelope(op: op, d: body)), as: UTF8.self)
    }
}

extension OBSCodec.Envelope: Decodable where Body: Decodable {}
extension OBSCodec.Envelope: Encodable where Body: Encodable {}

// MARK: - Channel

/// Minimal text channel, separated so the handshake can be tested without networking.
protocol OBSChannel: AnyObject, Sendable {
    var closeCode: Int { get }
    func send(_ text: String) async throws
    func receive() async throws -> String
    /// Must make any pending `receive()` fail.
    func close()
}

private final class OBSRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}

/// Loopback WebSocket. A bundled app needs NSAllowsLocalNetworking in its ATS settings.
final class OBSSocketChannel: OBSChannel {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCredentialStorage = nil
        config.waitsForConnectivity = false
        config.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
        ]
        // An idle OBS sends nothing for hours. OBSWebSocket enforces the handshake deadline.
        config.timeoutIntervalForRequest = 31_536_000
        config.timeoutIntervalForResource = 31_536_000
        return config
    }

    init(url: URL) {
        session = URLSession(
            configuration: Self.configuration(), delegate: OBSRedirectBlocker(), delegateQueue: nil
        )
        task = session.webSocketTask(with: url, protocols: [OBSCodec.subprotocol])
        task.maximumMessageSize = 1 << 20
        task.resume()
    }

    deinit { session.invalidateAndCancel() }

    var closeCode: Int { task.closeCode.rawValue }

    func send(_ text: String) async throws {
        try await task.send(.string(text))
    }

    func receive() async throws -> String {
        let message = try await task.receive()
        if let response = task.response as? HTTPURLResponse,
           let selected = response.value(forHTTPHeaderField: "Sec-WebSocket-Protocol"),
           selected != OBSCodec.subprotocol {
            throw OBSFailure.malformed
        }
        guard case .string(let text) = message else { throw OBSFailure.malformed }
        return text
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

// MARK: - Transport

@MainActor
final class OBSWebSocket: OBSWire {
    /// Per-connection state, so a stale operation can never affect a newer connection.
    @MainActor
    private final class Link {
        let channel: any OBSChannel
        var ready = false
        var reading = false
        var timedOut = false
        init(_ channel: any OBSChannel) { self.channel = channel }
    }

    private let timeout: Duration
    var mayAuthenticate: () -> Bool = { true }
    private let connect: @MainActor (URL) -> any OBSChannel
    private var link: Link?

    convenience init() {
        self.init(timeout: .seconds(5)) { OBSSocketChannel(url: $0) }
    }

    init(timeout: Duration, connect: @escaping @MainActor (URL) -> any OBSChannel) {
        self.timeout = timeout
        self.connect = connect
    }

    func open(port: UInt16, password: String) async throws {
        close()
        guard port != 0, !password.isEmpty, let url = URL(string: "ws://127.0.0.1:\(port)") else {
            throw OBSFailure.insecure
        }
        try Task.checkCancellation()
        let link = Link(connect(url))
        self.link = link

        // Closing the channel is what unblocks a stalled receive.
        let deadline = Task { @MainActor [weak self, timeout] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard !Task.isCancelled, let self, self.link === link else { return }
            link.timedOut = true
            self.close()
        }
        defer { deadline.cancel() }

        do {
            let challenge = try OBSCodec.hello(try await read(link))
            guard mayAuthenticate() else { throw OBSFailure.offline }
            try await write(try OBSCodec.identify(password: password, challenge: challenge), link)
            try OBSCodec.identified(try await read(link))
            link.ready = true
        } catch {
            throw fail(error, link)
        }
    }

    func send(_ request: OBSRequest, id: String) async throws {
        guard let link = self.link, link.ready else { throw OBSFailure.offline }
        guard !id.isEmpty else { throw OBSFailure.malformed }
        try Task.checkCancellation()
        do {
            try await write(try OBSCodec.request(request, id: id), link)
        } catch {
            throw fail(error, link)
        }
    }

    func receive() async throws -> OBSMessage {
        guard let link = self.link, link.ready, !link.reading else { throw OBSFailure.offline }
        link.reading = true
        defer { link.reading = false }
        do {
            while true {
                if let message = try OBSCodec.message(try await read(link)) { return message }
            }
        } catch {
            throw fail(error, link)
        }
    }

    func close() {
        let old = link
        link = nil
        old?.channel.close()
    }

    private func read(_ link: Link) async throws -> String {
        let channel = link.channel
        let text = try await withTaskCancellationHandler {
            try await channel.receive()
        } onCancel: {
            channel.close()
        }
        guard self.link === link else { throw OBSFailure.offline }
        return text
    }

    private func write(_ text: String, _ link: Link) async throws {
        let channel = link.channel
        try await withTaskCancellationHandler {
            try await channel.send(text)
        } onCancel: {
            channel.close()
        }
        guard self.link === link else { throw OBSFailure.offline }
    }

    /// Any failure ends the connection. Underlying errors are dropped, never logged.
    private func fail(_ error: any Error, _ link: Link) -> any Error {
        let code = link.channel.closeCode
        if self.link === link { close() }
        if link.timedOut { return OBSFailure.timeout }
        if Task.isCancelled || error is CancellationError { return CancellationError() }
        return (error as? OBSFailure) ?? OBSCodec.failure(closeCode: code)
    }
}

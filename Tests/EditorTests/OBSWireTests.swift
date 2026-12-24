import Foundation
import Testing
@testable import ColaDeck

private func frame(_ op: Int, _ body: String) -> String { #"{"op":\#(op),"d":\#(body)}"# }

private func event(_ type: String, _ data: String) -> String {
    frame(5, #"{"eventType":"\#(type)","eventIntent":64,"eventData":\#(data)}"#)
}

private func state(_ type: String, _ name: String, _ active: Bool) -> String {
    event(type, #"{"outputActive":\#(active),"outputState":"OBS_WEBSOCKET_OUTPUT_\#(name)"}"#)
}

private func reply(_ type: String, result: Bool = true, code: Int = 100, data: String = "null") -> String {
    frame(7, #"{"requestType":"\#(type)","requestId":"r1","requestStatus":{"result":\#(result),"code":\#(code)},"responseData":\#(data)}"#)
}

private let password = "synthetic-password"
private let hello = frame(0, #"{"rpcVersion":1,"authentication":{"challenge":"c1","salt":"s1"}}"#)
private let identified = frame(2, #"{"negotiatedRpcVersion":1}"#)

/// Scripted in-memory channel. It stalls after its frames unless told to end.
private final class FakeChannel: OBSChannel, @unchecked Sendable {
    let closeCode: Int
    private let stream: AsyncStream<String>
    private let feed: AsyncStream<String>.Continuation
    private let lock = NSLock()
    private var log: [String] = []
    private var didClose = false

    init(_ frames: [String], closeCode: Int = 0, ends: Bool = false) {
        self.closeCode = closeCode
        let pair = AsyncStream.makeStream(of: String.self)
        stream = pair.stream
        feed = pair.continuation
        for text in frames { feed.yield(text) }
        if ends { feed.finish() }
    }

    var sent: [String] { lock.withLock { log } }
    var closed: Bool { lock.withLock { didClose } }

    func send(_ text: String) async throws { lock.withLock { log.append(text) } }

    func receive() async throws -> String {
        for await text in stream { return text }
        throw URLError(.networkConnectionLost)
    }

    func close() {
        lock.withLock { didClose = true }
        feed.finish()
    }
}

@MainActor
private func wire(_ channel: FakeChannel, timeout: Duration = .seconds(5)) -> OBSWebSocket {
    OBSWebSocket(timeout: timeout) { url in
        #expect(url.absoluteString == "ws://127.0.0.1:4455")
        return channel
    }
}

private func object(_ text: String) throws -> (op: Int?, body: [String: Any]) {
    let root = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    return (root["op"] as? Int, try #require(root["d"] as? [String: Any]))
}

@Suite("OBS wire")
struct OBSWireTests {
    // MARK: Authentication

    @Test func authenticationMatchesKnownDigest() {
        let secret = "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0=" // SHA-256("abc")
        #expect(OBSCodec.digest("abc") == secret)
        let challenge = OBSChallenge(challenge: "xyz", salt: "bc")
        #expect(OBSCodec.authentication(password: "a", challenge: challenge) == OBSCodec.digest(secret + "xyz"))
    }

    @Test func helloRequiresAuthentication() throws {
        #expect(try OBSCodec.hello(hello) == OBSChallenge(challenge: "c1", salt: "s1"))
        #expect(throws: OBSFailure.insecure) { try OBSCodec.hello(frame(0, #"{"rpcVersion":1}"#)) }
    }

    @Test(arguments: [
        "", "[]", identified,
        frame(0, #"{"rpcVersion":0,"authentication":{"challenge":"c","salt":"s"}}"#),
        frame(0, #"{"rpcVersion":1,"authentication":{"challenge":"","salt":"s"}}"#),
        frame(0, #"{"rpcVersion":1,"authentication":{"challenge":"c"}}"#),
    ])
    func malformedHello(_ text: String) {
        #expect(throws: OBSFailure.malformed) { try OBSCodec.hello(text) }
    }

    @Test func rejectsOtherNegotiatedVersion() {
        #expect(throws: OBSFailure.malformed) {
            try OBSCodec.identified(frame(2, #"{"negotiatedRpcVersion":2}"#))
        }
    }

    // MARK: Transport

    @Test @MainActor func handshakeSendAndFilteredReceive() async throws {
        let channel = FakeChannel([
            hello, identified,
            event("VirtualcamStateChanged", #"{"outputActive":true}"#),
            event("ReplayBufferSaved", #"{"savedReplayPath":"/synthetic/a.mkv"}"#),
        ])
        let wire = wire(channel)
        try await wire.open(port: 4455, password: password)
        #expect(try await wire.receive() == .replaySaved)
        try await wire.send(.split, id: "r9")

        #expect(channel.sent.count == 2)
        #expect(!channel.sent.joined().contains(password))
        let identify = try object(channel.sent[0])
        #expect(identify.op == 1)
        #expect(identify.body["rpcVersion"] as? Int == 1)
        #expect(identify.body["eventSubscriptions"] as? Int == 64)
        #expect(identify.body["authentication"] as? String == OBSCodec.authentication(
            password: password, challenge: OBSChallenge(challenge: "c1", salt: "s1")
        ))
        let request = try object(channel.sent[1])
        #expect(request.op == 6)
        #expect(request.body["requestType"] as? String == "SplitRecordFile")
        #expect(request.body["requestId"] as? String == "r9")
    }

    @Test @MainActor func lockedAfterHelloDoesNotIdentify() async {
        let channel = FakeChannel([hello, identified])
        let wire = wire(channel)
        wire.mayAuthenticate = { false }
        await #expect(throws: OBSFailure.offline) { try await wire.open(port: 4455, password: password) }
        #expect(channel.sent.isEmpty)
    }

    @Test @MainActor func refusesUnsafeSettingsBeforeConnecting() async {
        let wire = OBSWebSocket(timeout: .seconds(5)) { _ in
            Issue.record("must not connect")
            return FakeChannel([])
        }
        await #expect(throws: OBSFailure.insecure) { try await wire.open(port: 0, password: password) }
        await #expect(throws: OBSFailure.insecure) { try await wire.open(port: 4455, password: "") }
    }

    @Test @MainActor func unauthenticatedServerReceivesNothing() async {
        let channel = FakeChannel([frame(0, #"{"rpcVersion":1}"#)])
        let wire = wire(channel)
        await #expect(throws: OBSFailure.insecure) { try await wire.open(port: 4455, password: password) }
        #expect(channel.sent.isEmpty)
        #expect(channel.closed)
    }

    @Test(arguments: [[], [hello]])
    @MainActor func stalledHandshakeTimesOut(_ frames: [String]) async {
        let channel = FakeChannel(frames)
        let wire = wire(channel, timeout: .milliseconds(20))
        await #expect(throws: OBSFailure.timeout) { try await wire.open(port: 4455, password: password) }
        #expect(channel.closed)
        await #expect(throws: OBSFailure.offline) { try await wire.send(.version, id: "r1") }
    }

    @Test(arguments: [(4009, OBSFailure.authentication), (4010, .malformed), (1006, .offline)])
    @MainActor func closeCodesMapToFailures(_ code: Int, _ expected: OBSFailure) async {
        let wire = wire(FakeChannel([hello], closeCode: code, ends: true))
        await #expect(throws: expected) { try await wire.open(port: 4455, password: password) }
    }

    @Test @MainActor func closeEndsPendingReceive() async throws {
        let wire = wire(FakeChannel([hello, identified]))
        try await wire.open(port: 4455, password: password)
        let pending = Task { try await wire.receive() }
        await Task.yield()
        wire.close()
        await #expect(throws: OBSFailure.offline) { try await pending.value }
    }

    @Test func sessionKeepsNoSharedState() {
        let config = OBSSocketChannel.configuration()
        #expect(config.httpCookieStorage == nil)
        #expect(config.urlCache == nil)
        #expect(config.urlCredentialStorage == nil)
        #expect(config.connectionProxyDictionary?["HTTPEnable"] as? Int == 0)
        #expect(config.connectionProxyDictionary?["SOCKSEnable"] as? Int == 0)
    }

    // MARK: Parsing

    @Test(arguments: [
        (state("ReplayBufferStateChanged", "STARTED", true), OBSMessage.buffer(true)),
        (state("ReplayBufferStateChanged", "STOPPED", false), .buffer(false)),
        (state("ReplayBufferStateChanged", "STARTING", true), .bufferTransition),
        (state("ReplayBufferStateChanged", "STOPPING", false), .bufferTransition),
        (state("RecordStateChanged", "STARTED", true), .recording(active: true, paused: false)),
        (state("RecordStateChanged", "PAUSED", false), .recording(active: true, paused: true)),
        (state("RecordStateChanged", "RESUMED", true), .recording(active: true, paused: false)),
        (state("RecordStateChanged", "STOPPED", false), .recording(active: false, paused: false)),
        (state("RecordStateChanged", "STARTING", false), .recordTransition),
        (state("RecordStateChanged", "STOPPING", true), .recordTransition),
        (event("RecordFileChanged", #"{"newOutputPath":"/synthetic/b.mkv"}"#), .fileChanged),
    ])
    func parsesEvents(_ text: String, _ expected: OBSMessage) throws {
        #expect(try OBSCodec.message(text) == expected)
    }

    @Test(arguments: [
        (reply("GetVersion", data: #"{"availableRequests":["GetVersion","SplitRecordFile"]}"#),
         OBSRequest.version, 100, OBSData.available(["GetVersion", "SplitRecordFile"])),
        (reply("GetReplayBufferStatus", data: #"{"outputActive":true}"#), .bufferStatus, 100, .buffer(true)),
        (reply("GetReplayBufferStatus", result: false, code: 504), .bufferStatus, 504, .none),
        (reply("GetRecordStatus", data: #"{"outputActive":true,"outputPaused":true}"#),
         .recordStatus, 100, .recording(active: true, paused: true)),
        (reply("StopRecord", data: #"{"outputPath":"/synthetic/c.mkv"}"#), .stopRecord, 100, .none),
        (reply("SaveReplayBuffer", result: false, code: 501), .saveReplay, 501, .none),
    ] as [(String, OBSRequest, Int, OBSData)])
    func parsesResponses(_ sample: (String, OBSRequest, Int, OBSData)) throws {
        let (text, request, code, data) = sample
        #expect(try OBSCodec.message(text) == .response(id: "r1", request: request, code: code, data: data))
    }

    @Test(arguments: [
        "not json", hello, identified, frame(9, "{}"),
        reply("SaveReplayBuffer", result: true, code: 500),
        reply("SaveReplayBuffer", result: false, code: 100),
        reply("UnknownRequest"),
        reply("GetVersion"),
        reply("GetVersion", data: #"{"availableRequests":[]}"#),
        reply("GetReplayBufferStatus"),
        reply("GetReplayBufferStatus", data: #"{"outputActive":1}"#),
        reply("GetRecordStatus", data: #"{"outputActive":true}"#),
        reply("GetRecordStatus", data: #"{"outputActive":false,"outputPaused":true}"#),
        frame(7, #"{"requestType":"StartRecord","requestId":"r1"}"#),
        frame(7, #"{"requestType":"StartRecord","requestId":"","requestStatus":{"result":true,"code":100}}"#),
        event("ReplayBufferSaved", #"{"savedReplayPath":""}"#),
        event("RecordFileChanged", "{}"),
        event("RecordStateChanged", #"{"outputActive":true}"#),
        state("RecordStateChanged", "STARTED", false),
        state("RecordStateChanged", "OTHER", true),
        state("ReplayBufferStateChanged", "PAUSED", false),
    ])
    func rejectsMalformedMessages(_ text: String) {
        #expect(throws: OBSFailure.malformed) { try OBSCodec.message(text) }
    }
}

import Darwin
import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Answers voice commands over a socketpair. No Discord, keychain or devices.
@MainActor
private final class FakeVoice {
    /// How a settings write is answered.
    var reply = RequestFeedbackTests.Reply.normal
    var mute = false
    private(set) var controls: [String] = []
    private var mode = "VOICE_ACTIVITY"
    private var peer: DiscordSocket?
    private var loop: Task<Void, Never>?

    init() {
        loop = Task { [weak self] in
            while !Task.isCancelled {
                self?.poll()
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
    }

    func client() -> DiscordClient {
        DiscordClient(session: { .unlocked }, open: { try self.open() }, load: {
            DiscordGrant(appID: "12345678901234567", access: "synthetic", refresh: nil,
                         expires: Date().addingTimeInterval(3600))
        })
    }

    func stop() {
        loop?.cancel()
        peer?.close()
        peer = nil
    }

    private func open() throws -> DiscordRPC {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw DiscordSocketError.closed }
        for fd in fds {
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        peer?.close()
        peer = try DiscordSocket(testingFD: fds[1])
        return DiscordRPC(socket: try DiscordSocket(testingFD: fds[0]))
    }

    private func send(_ body: [String: Any]) throws {
        try peer?.send(1, JSONSerialization.data(withJSONObject: body), timeout: 0)
    }

    private func poll() {
        do {
            while let (op, body) = try peer?.receive(timeout: 0) { try handle(op, body) }
        } catch {
            peer?.close()
            peer = nil
        }
    }

    private func handle(_ op: UInt32, _ body: Data) throws {
        if op == 0 { return try send(["cmd": "DISPATCH", "evt": "READY", "data": [String: Any]()]) }
        let parsed = try JSONSerialization.jsonObject(with: body)
        let object = try #require(parsed as? [String: Any])
        let command = try #require(object["cmd"] as? String)
        let nonce = try #require(object["nonce"] as? String)
        let args = object["args"] as? [String: Any] ?? [:]
        var data: Any = [String: Any]()
        switch command {
        case "AUTHENTICATE": data = ["scopes": DiscordRPC.scopes, "user": ["id": "1"]] as [String: Any]
        case "PUSH_TO_TALK":
            controls.append("ptt:\(args["active"] as? Bool ?? false)")
            data = NSNull()
        case "SET_VOICE_SETTINGS":
            if let value = args["mode"] as? [String: String], let type = value["type"] {
                controls.append("mode")
                mode = type
            }
            if let value = args["mute"] as? Bool {
                controls.append("mute:\(value)")
                mute = value
            }
            switch reply {
            case .normal: break
            case .missing: return
            case .refused:
                return try send(["cmd": command, "nonce": nonce, "evt": "ERROR", "data": [String: Any]()])
            }
            data = settings
        case "GET_VOICE_SETTINGS": data = settings
        default: break
        }
        try send(["cmd": command, "nonce": nonce, "data": data])
    }

    private var settings: [String: Any] { ["mute": mute, "deaf": false, "mode": ["type": mode]] }
}

// AC-024. A key shows a request only after its first Discord command was sent.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct RequestFeedbackTests {
    enum Reply: CaseIterable, Sendable { case normal, missing, refused }

    private struct Sent: Equatable {
        let key: Int
        let started: TimeInterval
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(4))
        }
    }

    /// Long enough for a late or repeated report.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(100)) }

    private func entries(_ action: DiscordAction) -> [Entry?] {
        var entry = Entry(tile: Tile(title: "Test", symbol: "mic", colorIndex: 0), visible: true)
        entry.discord = DiscordBinding(action)
        return [entry]
    }

    @Test(arguments: Reply.allCases)
    func customActionReportsTheKeyDownOnce(_ reply: Reply) async throws {
        let voice = FakeVoice(), client = voice.client()
        defer { client.disconnect(); voice.stop() }
        voice.reply = reply
        var sent: [Sent] = []
        client.onRequestSent = { sent.append(Sent(key: $0, started: $1)) }
        client.restore()
        try await waitUntil { client.ready }
        try await settle()
        #expect(sent.isEmpty)

        let pressed = HIDReport.now
        try await Task.sleep(for: .milliseconds(30))
        let accepted = client.run(DiscordBinding(.mute), key: 3, visible: true, screen: .unlocked,
                                  pressed: pressed, time: HIDReport.now)
        #expect(accepted && sent.isEmpty)
        // Sent is not confirmed: a missing or negative reply does not hide the request.
        try await waitUntil { !sent.isEmpty }
        try await settle()
        #expect(sent == [Sent(key: 3, started: pressed)])
        #expect(voice.controls == ["mute:true"])
    }

    @Test func staleCustomPressIsNotReported() async throws {
        let voice = FakeVoice(), client = voice.client()
        defer { client.disconnect(); voice.stop() }
        var sent: [Sent] = []
        client.onRequestSent = { sent.append(Sent(key: $0, started: $1)) }
        let beforeConnection = HIDReport.now
        client.restore()
        try await waitUntil { client.ready }
        let accepted = client.run(DiscordBinding(.mute), key: 3, visible: true, screen: .unlocked,
                                  pressed: beforeConnection, time: HIDReport.now)
        #expect(!accepted)
        try await settle()
        #expect(sent.isEmpty && voice.controls.isEmpty)
    }

    @Test func talkReportsOnceAndNotForItsRelease() async throws {
        let voice = FakeVoice(), client = voice.client(), entries = self.entries(.talk)
        defer { client.disconnect(); voice.stop() }
        voice.mute = true
        var sent: [Sent] = []
        client.onRequestSent = { sent.append(Sent(key: $0, started: $1)) }
        client.restore()
        try await waitUntil { client.ready }
        let pressed = HIDReport.now
        client.input(down: [0], held: [0], entries: entries, screen: .unlocked, time: pressed)
        try await waitUntil { client.voice?.mute == false }
        #expect(voice.controls == ["mode", "ptt:true", "mute:false"])
        client.input(down: [], held: [], entries: entries, screen: .unlocked, time: HIDReport.now)
        try await waitUntil { !client.hasPress }
        try await settle()
        #expect(voice.controls == ["mode", "ptt:true", "mute:false", "ptt:false", "mute:true"])
        #expect(sent == [Sent(key: 0, started: pressed)])
    }

    // Already muted, so the press needs no command. Only its release sends one.
    @Test func cleanupOfAPressWithoutACommandIsNotReported() async throws {
        let voice = FakeVoice(), client = voice.client(), entries = self.entries(.silence)
        defer { client.disconnect(); voice.stop() }
        voice.mute = true
        var sent: [Sent] = []
        client.onRequestSent = { sent.append(Sent(key: $0, started: $1)) }
        client.restore()
        try await waitUntil { client.ready }
        client.input(down: [0], held: [0], entries: entries, screen: .unlocked, time: HIDReport.now)
        try await waitUntil { client.needsShutdown }
        #expect(voice.controls.isEmpty)
        client.input(down: [], held: [], entries: entries, screen: .unlocked, time: HIDReport.now)
        try await waitUntil { !client.hasPress }
        try await settle()
        #expect(voice.controls == ["mute:false"])
        #expect(sent.isEmpty)
    }
}

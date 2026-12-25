import Darwin
import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// In-memory PTB over a socketpair. No Discord, keychain, network or devices.
@MainActor
private final class VoicePTB {
    var session = ConsoleSession.unlocked
    var available = true
    var mute = false
    var deaf = false
    var mode = "VOICE_ACTIVITY"
    /// Undeafening also opens the microphone, whatever else the command asks for.
    var undeafenUnmutes = false
    /// Refuses every settings write without applying it.
    var refuses = false
    /// Applies writes but never answers them.
    var dropsReplies = false
    /// Keeps settings reads unanswered until `answerReads`.
    var holdsReads = false
    private(set) var handshakes = 0
    /// The fields of every settings write, in order.
    private(set) var writes: [[String: Bool]] = []
    private var heldReads: [String] = []
    private var peer: DiscordSocket?
    private var loop: Task<Void, Never>?
    var isHoldingRead: Bool { !heldReads.isEmpty }
    private var settings: [String: Any] { ["mute": mute, "deaf": deaf, "mode": ["type": mode]] }

    init() {
        loop = Task { [weak self] in
            while !Task.isCancelled {
                self?.poll()
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
    }

    func client() -> DiscordClient {
        DiscordClient(session: { self.session }, open: { try self.open() }, load: {
            DiscordGrant(appID: "12345678901234567", access: "synthetic", refresh: nil,
                         expires: Date().addingTimeInterval(3600))
        }, saveGrant: { _ in }, deleteGrant: {})
    }

    private func open() throws -> DiscordRPC {
        guard available else { throw DiscordSocketError.closed }
        var fds: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        peer?.close()
        heldReads = []
        peer = try DiscordSocket(testingFD: fds[1])
        return DiscordRPC(socket: try DiscordSocket(testingFD: fds[0]))
    }

    func quit() {
        available = false
        peer?.close()
        peer = nil
    }

    func stop() {
        loop?.cancel()
        quit()
    }

    func answerReads() throws {
        holdsReads = false
        let nonces = heldReads
        heldReads = []
        for nonce in nonces { try reply("GET_VOICE_SETTINGS", nonce, settings) }
    }

    private func reply(_ cmd: String, _ nonce: String, _ data: [String: Any], error: Bool = false) throws {
        var body: [String: Any] = ["cmd": cmd, "nonce": nonce, "data": data]
        if error { body["evt"] = "ERROR" }
        try send(body)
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
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        if op == 0 {
            handshakes += 1
            return try send(["cmd": "DISPATCH", "evt": "READY", "data": [String: Any]()])
        }
        let cmd = try #require(object["cmd"] as? String)
        let nonce = try #require(object["nonce"] as? String)
        switch cmd {
        case "AUTHENTICATE":
            try reply(cmd, nonce, ["scopes": DiscordRPC.scopes, "user": ["id": "1"]])
        case "SUBSCRIBE":
            try reply(cmd, nonce, [:])
        case "GET_VOICE_SETTINGS":
            if holdsReads { heldReads.append(nonce) } else { try reply(cmd, nonce, settings) }
        case "SET_VOICE_SETTINGS":
            let args = try #require(object["args"] as? [String: Bool])
            writes.append(args)
            if refuses { return try reply(cmd, nonce, [:], error: true) }
            if let value = args["mute"] { mute = value }
            if let value = args["deaf"] {
                deaf = value
                if !value && undeafenUnmutes { mute = false }
            }
            if dropsReplies { return }
            try reply(cmd, nonce, settings)
            try send(["cmd": "DISPATCH", "evt": "VOICE_SETTINGS_UPDATE", "data": settings])
        default: Issue.record("Unexpected command \(cmd)")
        }
    }
}

@MainActor
private final class Permit {
    var isValid = true
}

@Suite struct MultiVoicePlanTests {
    private func voice(mute: Bool, deaf: Bool, mode: String = "VOICE_ACTIVITY") -> DiscordVoice {
        DiscordVoice(["mute": mute, "deaf": deaf, "mode": ["type": mode]])!
    }

    private func plan(_ command: MultiVoice, _ now: DiscordVoice, before: DiscordVoice? = nil) -> DiscordMultiPlan {
        DiscordMultiPlan(command, before: before ?? now, now: now)
    }

    @Test func namesTheWantedState() {
        let open = voice(mute: false, deaf: false), muted = voice(mute: true, deaf: false)
        #expect(plan(.mute, open) == .send([.mute(true)]))
        #expect(plan(.unmute, muted) == .send([.mute(false)]))
        #expect(plan(.deafen, open) == .send([.deaf(true)]))
        #expect(plan(.undeafen, voice(mute: false, deaf: true)) == .send([.deaf(false)]))
        #expect(plan(.undeafen, voice(mute: true, deaf: true)) == .send([.deaf(false), .mute(true)]))
    }

    @Test func sendsNothingForAReachedState() {
        let open = voice(mute: false, deaf: false)
        #expect(plan(.mute, voice(mute: true, deaf: false)) == .finish(.done))
        #expect(plan(.unmute, open) == .finish(.done))
        #expect(plan(.deafen, voice(mute: false, deaf: true)) == .finish(.done))
        #expect(plan(.undeafen, open) == .finish(.done))
    }

    @Test(arguments: [false, true])
    func neverUnmutesWhileDeafened(mute: Bool) {
        #expect(plan(.unmute, voice(mute: mute, deaf: true)) == .finish(.blocked(DiscordMulti.deafened)))
    }

    @Test func onlyOpeningGivesWayToAManualChange() {
        let ptt = "PUSH_TO_TALK"
        let changed = DiscordMultiPlan.finish(.blocked(DiscordMulti.changed))
        #expect(plan(.unmute, voice(mute: true, deaf: false), before: voice(mute: true, deaf: false, mode: ptt)) == changed)
        #expect(plan(.undeafen, voice(mute: true, deaf: true), before: voice(mute: false, deaf: true)) == changed)
        let open = voice(mute: false, deaf: false), other = voice(mute: false, deaf: false, mode: ptt)
        #expect(plan(.mute, open, before: other) == .send([.mute(true)]))
        #expect(plan(.deafen, open, before: other) == .send([.deaf(true)]))
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MultiVoiceTests {
    private struct Timeout: Error {}

    private func eventually(_ what: String, at location: SourceLocation = #_sourceLocation,
                            _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < end else {
                Issue.record("Timed out: \(what)", sourceLocation: location)
                throw Timeout()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func connected(_ ptb: VoicePTB, mute: Bool = false, deaf: Bool = false) async throws -> DiscordClient {
        ptb.mute = mute
        ptb.deaf = deaf
        let client = ptb.client()
        client.restore()
        try await eventually("connection") { client.multiReady }
        return client
    }

    private func run(_ command: MultiVoice, _ client: DiscordClient) async -> MultiResult {
        await client.multiVoice(command, isValid: { true })
    }

    private func input(_ down: Set<Int>, _ action: DiscordAction, _ client: DiscordClient) {
        var entry = Entry(tile: Tile(title: "Test", symbol: "mic", colorIndex: 0), visible: true)
        entry.discord = DiscordBinding(action)
        client.input(down: down, held: down, entries: [entry], screen: .unlocked, time: HIDReport.now)
    }

    @Test(arguments: MultiVoice.allCases)
    func reachesTheStateOnceAndConfirmsIt(command: MultiVoice) async throws {
        let ptb = VoicePTB()
        let client = try await connected(ptb, mute: command == .unmute, deaf: command == .undeafen)
        defer { client.disconnect(); ptb.stop() }
        let expected: [String: Bool] = switch command {
        case .mute: ["mute": true]
        case .unmute: ["mute": false]
        case .deafen: ["deaf": true]
        case .undeafen: ["deaf": false]
        }
        let first = await run(command, client)
        #expect(first == .done)
        #expect(client.voice.map(command.isSatisfied) == true)
        let second = await run(command, client)
        #expect(second == .done)
        #expect(ptb.writes == [expected] && !client.warning && !client.needsShutdown)
    }

    @Test(arguments: [false, true])
    func undeafenKeepsTheMicrophoneMuted(discordReopensIt: Bool) async throws {
        let ptb = VoicePTB()
        ptb.undeafenUnmutes = discordReopensIt
        let client = try await connected(ptb, mute: true, deaf: true)
        defer { client.disconnect(); ptb.stop() }
        let result = await run(.undeafen, client)
        #expect(result == .done)
        #expect(ptb.mute && !ptb.deaf && !client.warning)
        #expect(ptb.writes == [["deaf": false, "mute": true]] + (discordReopensIt ? [["mute": true]] : []))
    }

    @Test func unmuteIsBlockedWhileDeafened() async throws {
        let ptb = VoicePTB()
        let client = try await connected(ptb, mute: true, deaf: true)
        defer { client.disconnect(); ptb.stop() }
        let result = await run(.unmute, client)
        #expect(result == .blocked(DiscordMulti.deafened))
        #expect(ptb.writes.isEmpty && ptb.mute)
    }

    // The client has not heard of the change yet; only the read before the write shows it.
    @Test func manualChangeBeforeTheWriteWins() async throws {
        let ptb = VoicePTB()
        let client = try await connected(ptb, mute: true)
        defer { client.disconnect(); ptb.stop() }
        ptb.mode = "PUSH_TO_TALK"
        let result = await run(.unmute, client)
        #expect(result == .blocked(DiscordMulti.changed))
        #expect(ptb.writes.isEmpty && ptb.mute)
    }

    @Test func refusalFailsOnlyThisStep() async throws {
        let ptb = VoicePTB()
        let client = try await connected(ptb)
        defer { client.disconnect(); ptb.stop() }
        ptb.refuses = true
        let refused = await run(.mute, client)
        #expect(refused == .failed(DiscordMulti.refused))
        #expect(client.multiReady && client.voice?.mute == false)
        ptb.refuses = false
        let next = await run(.mute, client)
        #expect(next == .done)
        #expect(ptb.writes.count == 2)
    }

    @Test(arguments: [false, true])
    func missingAcknowledgementIsUnknownAndNotReplayed(cancelled: Bool) async throws {
        let ptb = VoicePTB()
        let client = try await connected(ptb, mute: true)
        defer { client.disconnect(); ptb.stop() }
        ptb.dropsReplies = true
        if !cancelled { client.multiLimit = .milliseconds(300) }
        let task = Task { await client.multiVoice(.unmute, isValid: { true }) }
        try await eventually("write") { ptb.writes.count == 1 }
        #expect(client.needsShutdown)
        if cancelled { task.cancel() }
        let result = await task.value
        #expect(result == .unknown(DiscordMulti.unconfirmed))

        ptb.quit()
        try await eventually("connection loss") { client.voice == nil }
        #expect(client.warning)
        ptb.dropsReplies = false
        ptb.available = true
        try await eventually("reconnection") { client.voice != nil }
        #expect(ptb.handshakes == 2 && ptb.writes == [["mute": false]] && !client.multiReady)
        let next = await run(.mute, client)
        #expect(next == .blocked(DiscordMulti.unconfirmed))
    }

    // The RPC deadline closes the connection. A mute that was in place is restated before that.
    @Test func unansweredUndeafenEndsMuted() async throws {
        let ptb = VoicePTB()
        ptb.undeafenUnmutes = true
        let client = try await connected(ptb, mute: true, deaf: true)
        defer { client.disconnect(); ptb.stop() }
        ptb.dropsReplies = true
        let result = await run(.undeafen, client)
        #expect(result == .unknown(DiscordMulti.unconfirmed))
        try await eventually("mute restated") { ptb.mute }
        #expect(ptb.writes == [["deaf": false, "mute": true], ["mute": true]] && client.warning)
    }

    @Test func connectionLossBeforeTheWriteBlocks() async throws {
        let ptb = VoicePTB()
        let client = try await connected(ptb)
        defer { client.disconnect(); ptb.stop() }
        ptb.holdsReads = true
        let task = Task { await client.multiVoice(.mute, isValid: { true }) }
        try await eventually("read") { ptb.isHoldingRead }
        ptb.quit()
        let result = await task.value
        #expect(result == .blocked(DiscordMulti.lost))
        ptb.holdsReads = false
        ptb.available = true
        try await eventually("reconnection") { client.multiReady }
        let next = await run(.undeafen, client)
        #expect(next == .done)
        #expect(ptb.writes.isEmpty && !client.warning)
    }

    @Test(arguments: ["invalid", "cancel", "lock", "sleep"])
    func nothingIsSentOnceNoLongerAllowed(reason: String) async throws {
        let ptb = VoicePTB(), permit = Permit()
        let client = try await connected(ptb, mute: true)
        defer { client.disconnect(); ptb.stop() }
        ptb.holdsReads = true
        let task = Task { await client.multiVoice(.unmute, isValid: { permit.isValid }) }
        try await eventually("read") { ptb.isHoldingRead }
        switch reason {
        case "invalid": permit.isValid = false
        case "cancel": task.cancel()
        case "lock": ptb.session = .locked
        default: client.sleep(true)
        }
        // The first two release the waiter even though Discord has not answered.
        if ["invalid", "cancel"].contains(reason) {
            let result = await task.value
            #expect(result == .blocked(DiscordMulti.stopped))
            #expect(ptb.isHoldingRead)
        }
        try ptb.answerReads()
        let result = await task.value
        // A sleeping client also closes its connection, which may end the step first.
        #expect(result == .blocked(DiscordMulti.stopped) || result == .blocked(DiscordMulti.lost))
        permit.isValid = true
        ptb.session = .unlocked
        client.sleep(false)
        try await eventually("ready again") { client.multiReady }
        // The abandoned step has to finish its read before another one is accepted.
        var next = await run(.undeafen, client)
        while next == .blocked(DiscordMulti.busy) {
            try await Task.sleep(for: .milliseconds(5))
            next = await run(.undeafen, client)
        }
        #expect(next == .done)
        #expect(ptb.writes.isEmpty && ptb.mute)
    }

    @Test func keepsApartFromAHeldKey() async throws {
        let ptb = VoicePTB()
        let client = try await connected(ptb)
        defer { client.disconnect(); ptb.stop() }
        input([0], .silence, client)
        try await eventually("held mute") { client.voice?.mute == true }
        let blocked = await run(.unmute, client)
        #expect(blocked == .blocked(DiscordMulti.busy))
        #expect(client.hasPress && ptb.mute)
        input([], .silence, client)
        try await eventually("released") { !client.hasPress && !ptb.mute }
        #expect(ptb.writes == [["mute": true], ["mute": false]])
    }

    @Test func ignoresKeysAndOtherStepsWhileRunning() async throws {
        let ptb = VoicePTB()
        let client = try await connected(ptb)
        defer { client.disconnect(); ptb.stop() }
        ptb.holdsReads = true
        let task = Task { await client.multiVoice(.mute, isValid: { true }) }
        try await eventually("read") { ptb.isHoldingRead }
        input([0], .deafen, client)
        #expect(!client.hasPress)
        let now = HIDReport.now
        let accepted = client.run(DiscordBinding(.deafen), key: 0, visible: true, screen: .unlocked,
                                  pressed: now, time: now)
        #expect(!accepted)
        let other = await run(.deafen, client)
        #expect(other == .blocked(DiscordMulti.busy))
        // Redrawing keys cancels held input, but not this step.
        client.cancelInput()
        try ptb.answerReads()
        let result = await task.value
        #expect(result == .done)
        #expect(ptb.writes == [["mute": true]])
    }

    @Test func needsAnUnlockedReadyConnection() async throws {
        let ptb = VoicePTB()
        let idle = ptb.client()
        #expect(!idle.multiReady)
        let offline = await run(.mute, idle)
        #expect(offline == .blocked(DiscordMulti.offline))

        let client = try await connected(ptb)
        defer { client.disconnect(); ptb.stop() }
        let refused = await client.multiVoice(.mute, isValid: { false })
        #expect(refused == .blocked(DiscordMulti.stopped))
        for session in [ConsoleSession.locked, .unknown] {
            ptb.session = session
            #expect(!client.multiReady)
            let result = await run(.mute, client)
            #expect(result == .blocked(DiscordMulti.stopped))
        }
        #expect(ptb.writes.isEmpty)
    }
}

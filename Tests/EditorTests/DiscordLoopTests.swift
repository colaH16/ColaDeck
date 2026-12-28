import Darwin
import DeckCore
import Foundation
import os
import Testing
@testable import ColaDeck

/// In-memory PTB: real DiscordSocket framing over a socketpair, no Discord, keychain or devices.
@MainActor
private final class FakePTB {
    static let appID = "12345678901234567"
    var dropAuthentication = false
    var available = true
    var session = ConsoleSession.unlocked
    var mode = "VOICE_ACTIVITY"
    var active = false
    var refusePTT = false
    var delayStart = false
    var delayUnmute = false
    var delayedNonce: String?

    func resumeStart(_ command: String = "PUSH_TO_TALK") throws {
        let nonce = try #require(delayedNonce)
        delayedNonce = nil
        try send(["cmd": command, "nonce": nonce, "data": NSNull()])
    }
    var commands: [String] = []
    var mute = false
    var deaf = false
    var channel: String? = "A"
    private(set) var attempts = 0
    private(set) var trace: [String] = []
    private(set) var writes: [DiscordChange] = []
    private var peer: DiscordSocket?
    private var loop: Task<Void, Never>?
    var handshakes: Int { trace.filter { $0 == "HANDSHAKE" }.count }
    var reads: Int { trace.filter { $0 == "GET_VOICE_SETTINGS" }.count }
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
        })
    }

    func open() throws -> DiscordRPC {
        attempts += 1
        guard available else { throw DiscordSocketError.closed }
        var fds: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        for fd in fds {
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        peer?.close()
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

    func announceSettings() throws { try dispatch("VOICE_SETTINGS_UPDATE", settings) }

    func move(to id: String) throws {
        channel = id
        try dispatch("VOICE_CHANNEL_SELECT", ["channel_id": id])
    }

    func leave() throws {
        channel = nil
        try dispatch("VOICE_CHANNEL_SELECT", ["channel_id": NSNull()])
    }

    private func dispatch(_ event: String, _ data: [String: Any]) throws {
        try send(["cmd": "DISPATCH", "evt": event, "data": data])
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
            trace.append("HANDSHAKE")
            #expect(object["v"] as? Int == 1)
            #expect(object["client_id"] as? String == Self.appID)
            return try dispatch("READY", [:])
        }
        #expect(op == 1)
        let cmd = try #require(object["cmd"] as? String)
        let nonce = try #require(object["nonce"] as? String)
        let args = object["args"] as? [String: Any] ?? [:]
        let event = object["evt"] as? String
        trace.append(event.map { "\(cmd):\($0)" } ?? cmd)
        var data: [String: Any] = [:]
        switch cmd {
        case "AUTHENTICATE":
            if dropAuthentication {
                dropAuthentication = false
                peer?.close()
                peer = nil
                return
            }
            #expect(args["access_token"] as? String == "synthetic")
            data = ["scopes": DiscordRPC.scopes, "user": ["id": "1"]]
        case "SUBSCRIBE": data = ["evt": event ?? ""]
        case "GET_SELECTED_VOICE_CHANNEL":
            guard let channel else {
                try send(["cmd": cmd, "nonce": nonce, "data": NSNull()])
                return
            }
            data = ["id": channel]
        case "GET_VOICE_SETTINGS": data = settings
        case "PUSH_TO_TALK":
            let value = try #require(args["active"] as? Bool)
            commands.append("active:\(value)")
            if refusePTT {
                try send(["cmd": cmd, "nonce": nonce, "evt": "ERROR", "data": [:]])
            } else {
                active = value
                if delayStart && value {
                    delayedNonce = nonce
                    return
                }
                try send(["cmd": cmd, "nonce": nonce, "data": NSNull()])
            }
            return
        case "SET_VOICE_SETTINGS":
            #expect(args.count == 1)
            if let value = args["mode"] as? [String: String] {
                mode = try #require(value["type"])
                #expect(value.count == 1)
                commands.append("mode:\(mode)")
            }
            if let value = args["mute"] as? Bool {
                mute = value
                writes.append(.mute(value))
                if delayUnmute && !value {
                    delayedNonce = nonce
                    return
                }
                commands.append("mute:\(value)")
            }
            if let value = args["deaf"] as? Bool { deaf = value; writes.append(.deaf(value)) }
            data = settings
        default: Issue.record("Unexpected command \(cmd)")
        }
        try send(["cmd": cmd, "nonce": nonce, "data": data])
        if cmd == "SET_VOICE_SETTINGS" { try announceSettings() }
    }
}

@MainActor
private final class Deletion {
    var isDone = false
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct DiscordLoopTests {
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

    private func entry(_ action: DiscordAction, locked: Bool = false, visible: Bool = true) -> Entry {
        var result = Entry(tile: Tile(title: "Test", symbol: "mic", colorIndex: 0), visible: visible)
        result.discord = DiscordBinding(action, muteWhileLocked: locked)
        return result
    }

    private func press(_ key: Int, _ entries: [Entry?], _ client: DiscordClient, _ ptb: FakePTB) {
        client.input(down: [key], held: [key], entries: entries, screen: ptb.session, time: HIDReport.now)
    }

    private func release(_ entries: [Entry?], _ client: DiscordClient, _ ptb: FakePTB) {
        client.input(down: [], held: [], entries: entries, screen: ptb.session, time: HIDReport.now)
    }

    /// An event forces a full sync; any pending press would be written before it.
    private func settle(_ ptb: FakePTB) async throws {
        let reads = ptb.reads
        try ptb.announceSettings()
        try await eventually("sync after event") { ptb.reads > reads }
    }

    // AC-009: start before PTB, connect automatically, follow events, toggle, survive a PTB restart.
    @Test func connectsTogglesAndReconnects() async throws {
        let ptb = FakePTB(), client = ptb.client(), entries: [Entry?] = [entry(.mute)]
        defer { client.disconnect(); ptb.stop() }
        ptb.available = false
        client.restore()
        try await eventually("first failed attempt") { ptb.attempts > 0 }
        #expect(client.active && !client.ready && ptb.trace.isEmpty)

        ptb.available = true
        try await eventually("automatic connection") { client.ready }
        #expect(Array(ptb.trace.prefix(5)) == [
            "HANDSHAKE", "AUTHENTICATE", "SUBSCRIBE:VOICE_SETTINGS_UPDATE",
            "SUBSCRIBE:VOICE_CHANNEL_SELECT", "GET_VOICE_SETTINGS"
        ])
        ptb.mute = true
        try ptb.announceSettings()
        try await eventually("external mute event") { client.voice?.mute == true }

        press(0, entries, client, ptb)
        #expect(client.hasPress)
        try await eventually("toggle confirmed") { !client.hasPress && client.voice?.mute == false }
        release(entries, client, ptb)
        #expect(ptb.writes == [.mute(false)])

        ptb.quit()
        try await eventually("connection loss") { client.voice == nil }
        ptb.available = true
        try await eventually("reconnection") { client.ready && ptb.handshakes == 2 }
        try await settle(ptb)
        #expect(ptb.writes == [.mute(false)]) // The completed toggle is not replayed.
        client.disconnect()
        try await eventually("clean disconnect") { !client.active }
    }

    // AC-012/AC-014: a hold survives a channel move, key-up restores mute, and a lost hold is never replayed.
    @Test func talkAcrossChannelsWithoutReplay() async throws {
        let ptb = FakePTB(), client = ptb.client(), entries: [Entry?] = [entry(.talk)]
        defer { client.disconnect(); ptb.stop() }
        ptb.mute = true
        client.restore()
        try await eventually("connection") { client.ready }
        press(0, entries, client, ptb)
        try await eventually("talk open") { client.voice?.mute == false }

        let reads = ptb.reads
        try ptb.move(to: "B")
        try await eventually("channel move sync") { ptb.reads > reads }
        #expect(client.hasPress && ptb.writes == [.mute(false)])
        release(entries, client, ptb)
        try await eventually("mute restored") { !client.hasPress && client.voice?.mute == true }
        #expect(ptb.writes == [.mute(false), .mute(true)] && !client.warning)

        press(0, entries, client, ptb)
        try await eventually("second hold") { client.voice?.mute == false }
        let written = ptb.writes
        ptb.quit()
        try await eventually("lost hold warning") { client.voice == nil && client.warning }
        #expect(client.uncertainHold)
        ptb.available = true
        try await eventually("reconnection") { client.voice != nil && ptb.handshakes == 2 }
        release(entries, client, ptb)
        try await settle(ptb)
        #expect(ptb.writes == written && !client.hasPress && !client.ready)
        client.cancelInput()
        #expect(client.uncertainHold)
        client.recheck()
        try await eventually("explicit recheck") { client.ready }
        #expect(!client.uncertainHold)
        #expect(ptb.writes == written)
    }

    // AC-012/AC-014: while locked, only a visible opted-in mute key works, and it can never unmute.
    @Test func lockedAllowsOnlyMute() async throws {
        let ptb = FakePTB(), client = ptb.client()
        let entries: [Entry?] = [
            entry(.mute, locked: true), entry(.mute), entry(.deafen, locked: true),
            entry(.talk, locked: true), entry(.silence, locked: true), entry(.mute, locked: true, visible: false)
        ]
        defer { client.disconnect(); ptb.stop() }
        client.restore()
        try await eventually("connection") { client.ready }
        ptb.session = .locked
        for key in 1..<entries.count {
            press(key, entries, client, ptb)
            #expect(!client.hasPress, "Key \(key) must be ignored while locked")
            release(entries, client, ptb)
        }
        press(0, entries, client, ptb)
        try await eventually("locked mute") { !client.hasPress && client.voice?.mute == true }
        release(entries, client, ptb)
        press(0, entries, client, ptb)
        #expect(!client.hasPress)
        try await settle(ptb)
        #expect(ptb.writes == [.mute(true)] && ptb.mute)
    }

    // AC-011, AC-012: leaving and rejoining without a disconnect preserves a continuous press.
    @Test(arguments: [false, true])
    func releaseAfterMove(leaving: Bool) async throws {
        let ptb = FakePTB(), client = ptb.client(), entries: [Entry?] = [entry(.silence)]
        defer { client.disconnect(); ptb.stop() }
        client.restore()
        try await eventually("connected") { client.ready }
        press(0, entries, client, ptb)
        try await eventually("muted") { client.voice?.mute == true }
        if leaving { try ptb.leave() }
        try ptb.move(to: "B")
        release(entries, client, ptb)
        try await eventually("release completed") { !client.hasPress }
        #expect(ptb.writes == [.mute(true), .mute(false)])
        #expect(!client.warning)
    }

    // AC-012: keep running until an owned microphone is muted before disconnect.
    @Test(arguments: [false, true])
    func stopWhileTalking(afterLeaving: Bool) async throws {
        let ptb = FakePTB(), client = ptb.client(), entries: [Entry?] = [entry(.talk)]
        defer { client.disconnect(); ptb.stop() }
        ptb.mute = true
        client.restore()
        try await eventually("connected") { client.ready }
        press(0, entries, client, ptb)
        try await eventually("speaking") { client.voice?.mute == false }
        if afterLeaving { try ptb.leave() }
        #expect(client.needsShutdown)
        client.disconnect()
        try await eventually("stopped") { !client.active }
        #expect(ptb.writes == [.mute(false), .mute(true)])
    }

    // AC-009, AC-015: a rotated token stays pending if PTB closes before authentication.
    @Test func renewalSurvivesAuthenticationDisconnect() async throws {
        let ptb = FakePTB()
        ptb.dropAuthentication = true
        let grant = DiscordGrant(appID: FakePTB.appID, access: "expired", refresh: "mock",
                                 expires: Date.distantPast)
        let saved = AsyncStream<DiscordGrant>.makeStream()
        let client = DiscordClient(session: { .unlocked }, open: { try ptb.open() }, load: { grant },
            renew: { old in
                #expect(old.refresh == "mock")
                return DiscordGrant(appID: old.appID, access: "synthetic", refresh: "rotated",
                                    expires: Date().addingTimeInterval(3600))
            }, saveGrant: { stored in saved.continuation.yield(stored) })
        defer { client.disconnect(); ptb.stop() }
        client.restore()
        try await eventually("retry and save") { client.ready }
        saved.continuation.finish()
        var iterator = saved.stream.makeAsyncIterator()
        let first = await iterator.next()
        let second = await iterator.next()
        #expect(first?.refresh == "rotated")
        #expect(second == nil)
        #expect(ptb.handshakes == 2 && ptb.writes.isEmpty)
    }

    // Only a confirmed deletion ends a live connection.
    @Test(arguments: [false, true])
    func deletingTheLoginOfALiveConnection(fails: Bool) async throws {
        let ptb = FakePTB()
        let client = DiscordClient(session: { .unlocked }, open: { try ptb.open() }, load: {
            DiscordGrant(appID: "12345678901234567", access: "synthetic", refresh: nil,
                         expires: Date().addingTimeInterval(3600))
        }, saveGrant: { _ in }, deleteGrant: { if fails { throw DiscordAuthError.storage } })
        defer { client.disconnect(); ptb.stop() }
        client.restore()
        try await eventually("connection") { client.ready }
        let deletion = Deletion()
        client.forget { deletion.isDone = true }
        #expect(client.vaultBusy && client.ready)
        try await eventually("deletion") { !client.vaultBusy }
        #expect(deletion.isDone == !fails && !client.vaultNotice.isEmpty)
        if fails {
            try await settle(ptb)
            #expect(client.ready)
        } else {
            try await eventually("disconnect") { !client.active }
        }
        #expect(ptb.handshakes == 1 && ptb.writes.isEmpty)
    }

    // A renewed token must not bring back a login that is being deleted.
    @Test func renewalDoesNotUndoADeletion() async throws {
        let ptb = FakePTB(), gate = DispatchSemaphore(value: 0)
        let saves = OSAllocatedUnfairLock(initialState: 0)
        ptb.available = false
        let client = DiscordClient(session: { .unlocked }, open: { try ptb.open() }, load: {
            DiscordGrant(appID: "12345678901234567", access: "expired", refresh: "mock", expires: .distantPast)
        }, renew: { old in
            DiscordGrant(appID: old.appID, access: "synthetic", refresh: "rotated",
                         expires: Date().addingTimeInterval(3600))
        }, saveGrant: { _ in saves.withLock { $0 += 1 } }, deleteGrant: { gate.wait() })
        defer { gate.signal(); client.disconnect(); ptb.stop() }
        client.restore()
        try await eventually("first attempt") { ptb.attempts > 0 }
        client.forget()
        ptb.available = true
        try await eventually("authentication") { ptb.trace.contains("SUBSCRIBE:VOICE_CHANNEL_SELECT") }
        try await Task.sleep(for: .milliseconds(80))
        #expect(client.vaultBusy && client.active && saves.withLock { $0 } == 0)
        gate.signal()
        try await eventually("stopped") { !client.active }
        #expect(!client.vaultBusy && saves.withLock { $0 } == 0)
    }

    // AC-010, AC-011: no channel is different from a closed connection.
    @Test(arguments: [DiscordAction.talk, .silence])
    func outsideVoice(action: DiscordAction) async throws {
        let ptb = FakePTB(), client = ptb.client(), entries: [Entry?] = [entry(action)]
        defer { client.disconnect(); ptb.stop() }
        ptb.mute = action == .talk
        ptb.channel = nil
        client.restore()
        try await eventually("connected") { client.ready }
        press(0, entries, client, ptb)
        try await eventually("hold without channel") { client.voice?.mute == (action == .silence) }
        release(entries, client, ptb)
        try await eventually("released") { !client.hasPress }
        #expect(ptb.writes == [.mute(action == .silence), .mute(action == .talk)])
    }

    // AC-012: a lock after a move or leave closes only a mic opened by our active hold.
    @Test(arguments: [DiscordAction.talk, .silence], [false, true])
    func lockAfterChannelChange(action: DiscordAction, leave: Bool) async throws {
        let ptb = FakePTB(), client = ptb.client(), entries: [Entry?] = [entry(action)]
        defer { client.disconnect(); ptb.stop() }
        ptb.mute = action == .talk
        client.restore()
        try await eventually("connected") { client.ready }
        press(0, entries, client, ptb)
        try await eventually("held") { client.voice?.mute == (action == .silence) }
        if leave { try ptb.leave() } else { try ptb.move(to: "B") }
        try await settle(ptb)
        #expect(ptb.writes.count == 1)
        ptb.session = .locked
        try await eventually("cancelled") { !client.hasPress }
        #expect(ptb.mute)
        #expect(ptb.writes == (action == .talk ? [.mute(false), .mute(true)] : [.mute(true)]))
    }

    private func ready(_ action: DiscordAction, mode: String, muted: Bool,
                       _ ptb: FakePTB) async throws -> (DiscordClient, [Entry?]) {
        ptb.mode = mode
        ptb.mute = muted
        let client = ptb.client(), entries: [Entry?] = [entry(action)]
        client.restore()
        try await eventually("initial sync") { client.ready }
        return (client, entries)
    }

    @Test(arguments: ["VOICE_ACTIVITY", "PUSH_TO_TALK"], [false, true])
    func talkOrdersCommandsAndEndsMuted(mode: String, muted: Bool) async throws {
        let ptb = FakePTB()
        let (client, entries) = try await ready(.talk, mode: mode, muted: muted, ptb)
        defer { client.disconnect(); ptb.stop() }
        press(0, entries, client, ptb)
        try await eventually("talking") { ptb.active && !ptb.mute }
        try await settle(ptb)
        #expect(ptb.mode == "PUSH_TO_TALK")
        let sent = ptb.commands
        #expect(sent == (mode == "PUSH_TO_TALK" ? [] : ["mode:PUSH_TO_TALK"])
            + ["active:true"] + (muted ? ["mute:false"] : []))
        let count = ptb.commands.count
        release(entries, client, ptb)
        try await eventually("silent") { !ptb.active && ptb.mute }
        try await settle(ptb)
        #expect(Array(ptb.commands.dropFirst(count)) == ["active:false", "mute:true"])
        #expect(ptb.mute && !ptb.active && ptb.mode == "PUSH_TO_TALK")
    }

    @Test(arguments: ["VOICE_ACTIVITY", "PUSH_TO_TALK"], [false, true])
    func temporaryMutePrecedesModeAndReleaseUnmutes(mode: String, muted: Bool) async throws {
        let ptb = FakePTB()
        let (client, entries) = try await ready(.silence, mode: mode, muted: muted, ptb)
        defer { client.disconnect(); ptb.stop() }
        press(0, entries, client, ptb)
        try await eventually("muted in voice activity") { client.voice?.mute == true && client.voice?.mode == "VOICE_ACTIVITY" && client.hasPress }
        try await settle(ptb)
        #expect(!ptb.commands.contains("mute:false"))
        if !muted { #expect(ptb.commands.first == "mute:true") }
        if mode == "PUSH_TO_TALK" { #expect(ptb.commands.last == "mode:VOICE_ACTIVITY") }
        release(entries, client, ptb)
        try await eventually("unmuted") { !ptb.mute }
        try await settle(ptb)
        #expect(ptb.commands.last == "mute:false")
        #expect(!ptb.mute && ptb.mode == "VOICE_ACTIVITY")
    }

    @Test(arguments: ["mute", "mode"], [false, true])
    func interruptionKeepsTemporaryMute(change: String, muted: Bool) async throws {
        let ptb = FakePTB()
        let (client, entries) = try await ready(.silence, mode: "PUSH_TO_TALK", muted: muted, ptb)
        defer { client.disconnect(); ptb.stop() }
        press(0, entries, client, ptb)
        try await eventually("muted in voice activity") { client.voice?.mute == true && client.voice?.mode == "VOICE_ACTIVITY" && client.hasPress }
        try await settle(ptb)
        switch change {
        case "mute":
            ptb.mute = false
            try await settle(ptb)
            ptb.mute = true
        default: ptb.mode = "PUSH_TO_TALK"
        }
        try await settle(ptb)
        release(entries, client, ptb)
        try await settle(ptb)
        #expect(ptb.mute && !ptb.commands.contains("mute:false"))
    }

    @Test(arguments: [false, true])
    func refusedPTTWarnsWithoutUnmuting(muted: Bool) async throws {
        let ptb = FakePTB()
        ptb.refusePTT = true
        let (client, entries) = try await ready(.talk, mode: "VOICE_ACTIVITY", muted: muted, ptb)
        defer { client.disconnect(); ptb.stop() }
        press(0, entries, client, ptb)
        try await eventually("warning") { client.warning && ptb.mute && !ptb.active }
        #expect(!ptb.active && ptb.mute && ptb.mode == "PUSH_TO_TALK")
        #expect(ptb.commands.contains("active:true") && !ptb.commands.contains("mute:false"))
    }

    @Test(arguments: ["release", "cancel", "lock"], [false, true])
    func stopPreemptsDelayedStart(reason: String, muted: Bool) async throws {
        let ptb = FakePTB()
        ptb.delayStart = true
        let (client, entries) = try await ready(.talk, mode: "PUSH_TO_TALK", muted: muted, ptb)
        defer { client.disconnect(); ptb.stop() }
        press(0, entries, client, ptb)
        try await eventually("PTB applied down without replying") { ptb.active && ptb.delayedNonce != nil }
        switch reason {
        case "release": release(entries, client, ptb)
        case "cancel": client.cancelInput()
        default: ptb.session = .locked
        }
        let deadline = ContinuousClock.now + .seconds(1)
        while ptb.active && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!ptb.active && ptb.commands == ["active:true", "active:false"])
        try ptb.resumeStart()
        try await eventually("late reply handled") { !client.hasPress && ptb.mute }
        #expect(!client.warning && !ptb.commands.contains("mute:false"))
        #expect(ptb.commands.filter { $0 == "active:false" }.count == 1)
    }

    @Test func cancellationStillSendsEmergencyStop() async throws {
        let ptb = FakePTB()
        defer { ptb.stop() }
        let rpc = try ptb.open()
        ptb.active = true
        let task = Task { @MainActor in
            while !Task.isCancelled { await Task.yield() }
            rpc.emergencyStop(releasePTT: true, mute: true)
        }
        task.cancel()
        await task.value
        try await eventually("cancelled task still sends cleanup") { ptb.mute && !ptb.active }
        #expect(ptb.commands == ["active:false", "mute:true"])
    }

    @Test func stopPreemptsDelayedUnmute() async throws {
        let ptb = FakePTB()
        ptb.delayUnmute = true
        let (client, entries) = try await ready(.talk, mode: "VOICE_ACTIVITY", muted: true, ptb)
        defer { client.disconnect(); ptb.stop() }
        press(0, entries, client, ptb)
        try await eventually("PTB opened mic without replying") { ptb.active && !ptb.mute && ptb.delayedNonce != nil }
        release(entries, client, ptb)
        let deadline = ContinuousClock.now + .seconds(1)
        while ptb.active && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!ptb.active && ptb.commands.last == "active:false")
        try ptb.resumeStart("SET_VOICE_SETTINGS")
        try await eventually("mic muted") { !client.hasPress && ptb.mute }
        #expect(!client.warning && ptb.commands.filter { $0 == "active:false" }.count == 1)
    }
}

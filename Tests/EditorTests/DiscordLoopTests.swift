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
    var refuseMute = false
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
                if refuseMute && value {
                    return try send(["cmd": cmd, "nonce": nonce, "evt": "ERROR", "data": [:]])
                }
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

// MARK: - Overlapping holds

/// Turns full key snapshots into input exactly as the USB worker does.
/// Keys 0-2 talk, 3-5 silence, 6 toggles the mute.
@MainActor
private final class HoldDeck {
    private let client: DiscordClient
    private let ptb: FakePTB
    private let device: HoldDevice
    private let entries: [Entry?]
    private var gate = KeyGate()

    init(_ client: DiscordClient, _ ptb: FakePTB, device: HoldDevice = .mk2(1)) {
        self.client = client
        self.ptb = ptb
        self.device = device
        let actions = [DiscordAction.talk, .talk, .talk, .silence, .silence, .silence, .mute]
        entries = actions.map { action in
            var entry = Entry(tile: Tile(title: "Test", symbol: "mic", colorIndex: 0), visible: true)
            entry.discord = DiscordBinding(action)
            return entry
        }
    }

    /// `others` are held on the second device.
    func hold(_ keys: Set<Int>, others: Set<Int> = []) {
        let visible = Set(entries.indices)
        let down = gate.accept(keys, visible: visible)
        client.input(down: down, held: gate.highlighted.intersection(visible), others: others, entries: entries,
                     screen: ptb.session, time: HIDReport.now, from: device)
    }
}

extension DiscordLoopTests {
    private static let start = ["mode:PUSH_TO_TALK", "active:true", "mute:false"]
    private static let stop = ["active:false", "mute:true"]

    private func connect(_ ptb: FakePTB, muted: Bool, mode: String = "VOICE_ACTIVITY") async throws -> DiscordClient {
        ptb.mute = muted
        ptb.mode = mode
        let client = ptb.client()
        client.restore()
        try await eventually("connection") { client.ready }
        return client
    }

    private func talking(_ client: DiscordClient, _ ptb: FakePTB) async throws {
        try await eventually("talking") { ptb.active && client.voice?.mute == false && client.hasPress }
        try await settle(ptb)
    }

    private func silenced(_ client: DiscordClient, _ ptb: FakePTB) async throws {
        try await eventually("silenced") {
            !ptb.active && client.hasPress && client.voice?.mute == true && client.voice?.mode == "VOICE_ACTIVITY"
        }
        try await settle(ptb)
    }

    private func ended(_ client: DiscordClient, _ ptb: FakePTB) async throws {
        try await eventually("ended") { !client.hasPress }
        try await settle(ptb)
    }

    @Test(arguments: [DiscordAction.talk, .silence], [[0, 1, 2], [2, 1, 0], [1, 2, 0]])
    func threeKeysStartAndEndOnce(action: DiscordAction, releases: [Int]) async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: action == .talk), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        let base = action == .talk ? 0 : 3
        // The second key arrives before the first command could be sent.
        deck.hold([base])
        deck.hold([base, base + 1])
        if action == .talk { try await talking(client, ptb) } else { try await silenced(client, ptb) }
        var held: Set<Int> = [base, base + 1, base + 2]
        deck.hold(held)
        let started = action == .talk ? Self.start : ["mute:true"]
        for key in releases.dropLast() {
            held.remove(base + key)
            deck.hold(held)
            try await settle(ptb)
            #expect(client.hasPress && ptb.commands == started)
        }
        deck.hold([])
        try await ended(client, ptb)
        #expect(ptb.commands == started + (action == .talk ? Self.stop : ["mute:false"]))
        #expect(!client.warning)
    }

    @Test(arguments: [false, true])
    func silenceReplacesTalk(oldReleasedFirst: Bool) async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: true), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        deck.hold([0, 1])
        try await talking(client, ptb)
        deck.hold([0, 1, 3])
        try await silenced(client, ptb)
        let expected = Self.start + Self.stop + ["mode:VOICE_ACTIVITY"]
        #expect(ptb.commands == expected)
        deck.hold(oldReleasedFirst ? [3] : [0, 1])
        if oldReleasedFirst {
            try await settle(ptb)
            #expect(client.hasPress)
        } else {
            try await ended(client, ptb)
        }
        deck.hold([])
        try await ended(client, ptb)
        #expect(ptb.commands == expected && ptb.mute && !ptb.active && !client.warning)
    }

    @Test(arguments: [false, true])
    func talkReplacesSilence(oldReleasedFirst: Bool) async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: false), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        deck.hold([3, 4])
        try await silenced(client, ptb)
        deck.hold([0, 3, 4])
        try await talking(client, ptb)
        #expect(ptb.commands == ["mute:true"] + Self.start)
        if oldReleasedFirst {
            deck.hold([0])
            try await settle(ptb)
            #expect(client.hasPress && ptb.active)
        } else {
            deck.hold([3, 4])
            try await ended(client, ptb)
            #expect(ptb.mute)
        }
        deck.hold([])
        try await ended(client, ptb)
        #expect(ptb.commands == ["mute:true"] + Self.start + Self.stop)
        #expect(ptb.mute && !ptb.active && !client.warning)
    }

    @Test func anOldKeyWorksOnlyAfterANewPress() async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: true), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        deck.hold([0])
        try await talking(client, ptb)
        deck.hold([0, 3])
        try await silenced(client, ptb)
        deck.hold([3])
        deck.hold([0, 3])
        try await talking(client, ptb)
        #expect(ptb.commands.filter { $0 == "active:true" }.count == 2)
        deck.hold([3])
        try await ended(client, ptb)
        #expect(ptb.mute && !ptb.active)
    }

    @Test(arguments: [false, true])
    func oppositesInOneReportNeverTalk(muted: Bool) async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: muted), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        deck.hold([0, 3])
        try await silenced(client, ptb)
        deck.hold([0])
        try await ended(client, ptb)
        deck.hold([])
        try await settle(ptb)
        #expect(ptb.commands == (muted ? [] : ["mute:true"]) && ptb.mute)
    }

    @Test func releasedRetapDuringOverlapCleanupStaysMuted() async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: false), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        deck.hold([0, 3])
        try await silenced(client, ptb)
        deck.hold([3])
        deck.hold([])
        deck.hold([3])
        deck.hold([])
        try await ended(client, ptb)
        try await settle(ptb)
        #expect(ptb.commands == ["mute:true"] && ptb.mute)
    }

    // All three reports arrive before anything was sent.
    @Test(arguments: [(0, 3), (3, 0)])
    func quickOverlapEndsMuted(first: Int, second: Int) async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: false), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        deck.hold([first])
        deck.hold([first, second])
        deck.hold([first])
        try await ended(client, ptb)
        deck.hold([])
        try await settle(ptb)
        #expect(ptb.commands == ["mute:true"] && ptb.mute && !client.warning)
    }

    @Test func replacementPreemptsAPendingStart() async throws {
        let ptb = FakePTB()
        ptb.delayStart = true
        let client = try await connect(ptb, muted: false, mode: "PUSH_TO_TALK"), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        deck.hold([0])
        try await eventually("start without a reply") { ptb.active && ptb.delayedNonce != nil }
        deck.hold([0, 3])
        try await eventually("release before the reply") { !ptb.active }
        #expect(ptb.commands == ["active:true", "active:false"])
        try ptb.resumeStart()
        try await silenced(client, ptb)
        deck.hold([])
        try await ended(client, ptb)
        #expect(ptb.commands == ["active:true"] + Self.stop + ["mode:VOICE_ACTIVITY"] && !client.warning)
    }

    @Test func pressDuringTheCleanupStartsAfterIt() async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: true), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        deck.hold([0])
        try await talking(client, ptb)
        deck.hold([])
        deck.hold([1])
        try await eventually("second start") { ptb.commands.count == 7 }
        try await talking(client, ptb)
        deck.hold([])
        try await ended(client, ptb)
        #expect(ptb.commands == Self.start + Self.stop + ["active:true", "mute:false"] + Self.stop)
    }

    // The new mute is known before the old one unmutes, so the microphone never opens in between.
    @Test(arguments: [[3], [4], [0, 3]] as [Set<Int>])
    func muteDuringTheCleanupSuppressesTheUnmute(next: Set<Int>) async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: false), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        deck.hold([3])
        try await silenced(client, ptb)
        deck.hold([])
        deck.hold(next)
        try await silenced(client, ptb)
        try await settle(ptb)
        #expect(client.hasPress && ptb.writes == [.mute(true)])
        deck.hold([])
        try await ended(client, ptb)
        // An overlap ends muted, a plain temporary mute ends open.
        let overlap = next.contains(0)
        #expect(ptb.writes == (overlap ? [.mute(true)] : [.mute(true), .mute(false)]))
        #expect(ptb.mute == overlap && !ptb.commands.contains("active:true") && !client.warning)
    }

    /// A released temporary mute whose unmute was applied, but not answered yet.
    private func unmuting(_ client: DiscordClient, _ deck: HoldDeck, _ ptb: FakePTB) async throws {
        ptb.delayUnmute = true
        deck.hold([3])
        try await silenced(client, ptb)
        deck.hold([])
        try await eventually("unmute without a reply") { !ptb.mute && ptb.delayedNonce != nil }
        ptb.delayUnmute = false
    }

    @Test(arguments: [[3], [0, 3]] as [Set<Int>])
    func muteDuringASlowUnmuteMutesAgain(next: Set<Int>) async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: false), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        try await unmuting(client, deck, ptb)
        deck.hold(next)
        // Longer than a press may normally wait.
        try await Task.sleep(for: .milliseconds(600))
        try ptb.resumeStart("SET_VOICE_SETTINGS")
        try await eventually("muted again") { ptb.writes.count == 3 }
        try await silenced(client, ptb)
        try await settle(ptb)
        #expect(client.hasPress && ptb.writes == [.mute(true), .mute(false), .mute(true)])
        deck.hold([])
        try await ended(client, ptb)
        let overlap = next.contains(0)
        #expect(ptb.writes.count == (overlap ? 3 : 4) && ptb.mute == overlap)
        #expect(!ptb.commands.contains("active:true") && !client.warning)
    }

    @Test func tapDuringASlowUnmuteEndsOpen() async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: false), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        try await unmuting(client, deck, ptb)
        deck.hold([3])
        deck.hold([])
        try ptb.resumeStart("SET_VOICE_SETTINGS")
        try await ended(client, ptb)
        #expect(ptb.writes == [.mute(true), .mute(false)] && !ptb.mute && !client.warning)
    }

    @Test(arguments: ["cancel", "lock"])
    func interruptionDuringASlowUnmuteMutesAgain(reason: String) async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: false), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        try await unmuting(client, deck, ptb)
        if reason == "lock" { ptb.session = .locked } else { client.cancelInput() }
        try ptb.resumeStart("SET_VOICE_SETTINGS")
        try await ended(client, ptb)
        #expect(ptb.writes == [.mute(true), .mute(false), .mute(true)] && ptb.mute && !client.warning)
    }

    @Test func externalChangeDuringASlowUnmuteIsKept() async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: false), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        try await unmuting(client, deck, ptb)
        ptb.mode = "PUSH_TO_TALK"
        try ptb.announceSettings()
        client.cancelInput()
        try ptb.resumeStart("SET_VOICE_SETTINGS")
        try await ended(client, ptb)
        #expect(ptb.writes == [.mute(true), .mute(false)] && !ptb.mute && ptb.mode == "PUSH_TO_TALK")
    }

    @Test func refusedMuteAfterASlowUnmuteWarns() async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: false), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        try await unmuting(client, deck, ptb)
        ptb.refuseMute = true
        deck.hold([3])
        try ptb.resumeStart("SET_VOICE_SETTINGS")
        try await eventually("warning") { client.warning && !client.hasPress }
        #expect(!ptb.mute && !client.ready)
    }

    @Test(arguments: [0, 3])
    func anotherActionStillCancelsAllHolds(key: Int) async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: key == 0), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        deck.hold([key, key + 1])
        if key == 0 { try await talking(client, ptb) } else { try await silenced(client, ptb) }
        deck.hold([key, key + 1, 6])
        try await ended(client, ptb)
        let commands = ptb.commands
        deck.hold([key, key + 1])
        deck.hold([])
        try await settle(ptb)
        #expect(ptb.mute && !ptb.active && !client.hasPress && ptb.commands == commands)
        #expect(commands == (key == 0 ? Self.start + Self.stop : ["mute:true"]))
    }

    @Test(arguments: ["lock", "cancel", "manual"])
    func anInterruptionLeavesAllKeysInert(reason: String) async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: true), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        deck.hold([0, 1])
        try await talking(client, ptb)
        switch reason {
        case "lock": ptb.session = .locked
        case "cancel": client.cancelInput()
        default:
            ptb.mute = true
            try ptb.announceSettings()
        }
        try await eventually("ended") { !client.hasPress && ptb.mute && !ptb.active }
        ptb.session = .unlocked
        deck.hold([1])
        deck.hold([])
        try await settle(ptb)
        #expect(!client.hasPress && ptb.mute && !ptb.active)
        #expect(ptb.commands.filter { $0 == "active:true" || $0 == "mute:false" }.count == 2)
    }

    // The waiting key must not start on what may be another state after the cancellation.
    @Test func cancellationDropsAWaitingTalk() async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: false), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        deck.hold([3])
        try await silenced(client, ptb)
        deck.hold([0, 3])
        client.cancelInput()
        try await ended(client, ptb)
        #expect(ptb.commands == ["mute:true"] && ptb.mute)
    }

    @Test func aLostConnectionReplaysNeitherAction() async throws {
        let ptb = FakePTB()
        ptb.delayStart = true
        let client = try await connect(ptb, muted: false, mode: "PUSH_TO_TALK"), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        deck.hold([0])
        try await eventually("pending start") { ptb.delayedNonce != nil }
        deck.hold([0, 3])
        ptb.quit()
        try await eventually("loss") { client.voice == nil && client.warning }
        #expect(client.uncertainHold && !client.hasPress)
        let commands = ptb.commands
        ptb.available = true
        try await eventually("reconnection") { client.voice != nil }
        deck.hold([3])
        deck.hold([0, 3])
        try await settle(ptb)
        #expect(ptb.commands == commands && !client.hasPress && client.warning)
    }

    @Test func refusedTalkAfterSilenceStaysMuted() async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: false), deck = HoldDeck(client, ptb)
        defer { client.disconnect(); ptb.stop() }
        deck.hold([3])
        try await silenced(client, ptb)
        ptb.refusePTT = true
        deck.hold([0, 3])
        try await eventually("warning") { client.warning && !client.hasPress }
        deck.hold([3])
        deck.hold([0, 3])
        deck.hold([])
        try await settle(ptb)
        #expect(ptb.mute && !ptb.active && !client.hasPress && !ptb.commands.contains("mute:false"))
    }

    @Test func twoDevicesHoldTogether() async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: true)
        defer { client.disconnect(); ptb.stop() }
        let other = HoldDevice(id: "other", connection: 1)
        let first = HoldDeck(client, ptb), second = HoldDeck(client, ptb, device: other)
        first.hold([0])
        try await talking(client, ptb)
        second.hold([0])
        first.hold([])
        try await settle(ptb)
        #expect(client.hasPress && ptb.commands == Self.start)
        client.cancelHolds(from: other)
        try await ended(client, ptb)
        #expect(ptb.commands == Self.start + Self.stop && ptb.mute)
    }

    @Test func aRefreshedDeckDoesNotEndTheHoldOfAnother() async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: true)
        defer { client.disconnect(); ptb.stop() }
        let stream = HoldDeck(client, ptb), first = HoldDeck(client, ptb, device: .d200(0, 0))
        stream.hold([0])
        try await talking(client, ptb)
        first.hold([0])
        client.cancelInput(from: ["d200.0"])
        // Holds nothing and took no part.
        client.cancelInput(from: ["d200.1"])
        try await settle(ptb)
        #expect(client.hasPress && ptb.commands == Self.start)
        #expect(client.isPressed(by: ["mk2"]) && !client.isPressed(by: ["d200.1"]))
        client.cancelInput(from: ["mk2", "mk2.shared"])
        try await ended(client, ptb)
        #expect(ptb.commands == Self.start + Self.stop && ptb.mute && !client.isPressed(by: ["mk2"]))
    }

    @Test func theLastOfTwoD200EndsTheHold() async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: true)
        defer { client.disconnect(); ptb.stop() }
        let first = HoldDeck(client, ptb, device: .d200(0, 0)), second = HoldDeck(client, ptb, device: .d200(1, 0))
        first.hold([0])
        try await talking(client, ptb)
        second.hold([1])
        first.hold([])
        try await settle(ptb)
        #expect(client.hasPress && ptb.commands == Self.start)
        second.hold([])
        try await ended(client, ptb)
        #expect(ptb.commands == Self.start + Self.stop && ptb.mute)
    }

    @Test func oppositeOnTheOtherDeviceReplacesForGood() async throws {
        let ptb = FakePTB(), client = try await connect(ptb, muted: true)
        defer { client.disconnect(); ptb.stop() }
        let first = HoldDeck(client, ptb), second = HoldDeck(client, ptb, device: .mk2Shared(1))
        first.hold([0])
        try await talking(client, ptb)
        second.hold([3], others: [0])
        try await silenced(client, ptb)
        second.hold([], others: [0])
        try await ended(client, ptb)
        let expected = Self.start + Self.stop + ["mode:VOICE_ACTIVITY"]
        #expect(ptb.commands == expected && ptb.mute && !ptb.active)
        // The talk key is still down, so another temporary mute must not open the microphone either.
        second.hold([3], others: [0])
        try await silenced(client, ptb)
        second.hold([], others: [0])
        try await ended(client, ptb)
        first.hold([])
        try await settle(ptb)
        #expect(ptb.commands == expected && ptb.mute && !client.hasPress && !client.warning)
    }
}

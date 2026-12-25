import Foundation

/// A single reader serializes requests. Only a PTT release can preempt a
/// request. Its separate nonce lets the two replies arrive in either order.
/// Main-actor code only performs nonblocking, immediate writes. Blocking I/O
/// runs on a worker and never overlaps another call on the same descriptor.
@MainActor
final class DiscordRPC {
    enum Failure: Error { case denied, protocolError, refused }
    typealias Object = [String: Any]
    static let scopes = ["rpc", "rpc.voice.read", "rpc.voice.write"]
    private let socket: DiscordSocket
    var onVoiceChange: ((Object) -> Void)?
    var needsSync = false
    var shouldReleasePTT: (() -> Bool)?
    private enum Release { case pending(String), accepted, rejected }
    private var release: Release?

    init(socket: DiscordSocket) { self.socket = socket }

    static func open() async throws -> DiscordRPC {
        let socket = try await background { try DiscordSocket() }
        try Task.checkCancellation()
        return DiscordRPC(socket: socket)
    }

    static func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    func handshake(_ appID: String) async throws {
        try send(0, ["v": 1, "client_id": appID])
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if let obj = try await packet(timeout: 0.1) {
                guard obj["evt"] as? String == "READY" else { throw Failure.protocolError }
                return
            }
        }
        throw DiscordSocketError.timedOut
    }

    func authorize(_ appID: String, challenge: String) async throws -> String {
        let reply = try await request("AUTHORIZE", args: [
            "client_id": appID, "scopes": Self.scopes,
            "code_challenge": challenge, "code_challenge_method": "S256"
        ])
        guard let code = reply?["code"] as? String, !code.isEmpty else { throw Failure.denied }
        return code
    }

    func authenticate(_ grant: DiscordGrant) async throws {
        let reply = try await request("AUTHENTICATE", args: ["access_token": grant.access])
        guard let scopes = reply?["scopes"] as? [String], Set(Self.scopes).isSubset(of: scopes),
              let user = reply?["user"] as? Object, user["id"] is String else { throw Failure.denied }
        for event in ["VOICE_SETTINGS_UPDATE", "VOICE_CHANNEL_SELECT"] {
            _ = try await request("SUBSCRIBE", event: event)
        }
    }

    func settings() async throws -> DiscordVoice {
        guard let data = try await request("GET_VOICE_SETTINGS"),
              let voice = DiscordVoice(data) else { throw Failure.protocolError }
        return voice
    }

    func change(_ change: DiscordChange) async throws {
        _ = try await request("SET_VOICE_SETTINGS", args: [change.field: change.value])
    }

    /// One command for all of them, so that no state between them can be seen or heard.
    func change(_ changes: [DiscordChange]) async throws {
        var args: Object = [:]
        for change in changes { args[change.field] = change.value }
        _ = try await request("SET_VOICE_SETTINGS", args: args)
    }

    func setMode(_ type: String) async throws {
        _ = try await request("SET_VOICE_SETTINGS", args: ["mode": ["type": type]])
    }

    func pushToTalk(_ active: Bool) async throws {
        if active {
            _ = try await request("PUSH_TO_TALK", args: ["active": true])
            return
        }
        try sendRelease()
        let deadline = ContinuousClock.now + .seconds(3)
        while case .pending = release {
            guard ContinuousClock.now < deadline else { throw DiscordSocketError.timedOut }
            _ = try await packet(timeout: 0.035)
        }
        guard case .accepted = release else { throw Failure.refused }
        release = nil
    }

    private func sendRelease() throws {
        guard release == nil else { return }
        let nonce = UUID().uuidString
        try send(1, ["cmd": "PUSH_TO_TALK", "nonce": nonce, "args": ["active": false]])
        release = .pending(nonce)
    }

    // Closing a failed hold must not await another round trip or use a new connection.
    func emergencyStop(releasePTT: Bool, mute: Bool) {
        func attempt(_ command: String, _ args: Object) {
            // A cancelled control task still owns this connection until cleanup returns.
            let body: Object = ["cmd": command, "nonce": UUID().uuidString, "args": args]
            guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
            try? socket.send(1, data, timeout: 0)
        }
        if releasePTT && release == nil { attempt("PUSH_TO_TALK", ["active": false]) }
        release = nil
        if mute { attempt("SET_VOICE_SETTINGS", ["mute": true]) }
    }

    private func send(_ op: UInt32, _ body: Object) throws {
        try Task.checkCancellation()
        try socket.send(op, JSONSerialization.data(withJSONObject: body), timeout: 0)
    }

    private func request(_ cmd: String, args: Object = [:], event: String? = nil) async throws -> Object? {
        let nonce = UUID().uuidString
        var body: Object = ["cmd": cmd, "nonce": nonce, "args": args]
        body["evt"] = event
        try send(1, body)
        let deadline = Date().addingTimeInterval(cmd == "AUTHORIZE" ? 150 : 3)
        while Date() < deadline {
            guard let reply = try await packet(timeout: 0.035),
                  reply["nonce"] as? String == nonce else { continue }
            if reply["evt"] as? String == "ERROR" {
                if ["AUTHORIZE", "AUTHENTICATE", "SUBSCRIBE"].contains(cmd) { throw Failure.denied }
                throw Failure.refused
            }
            guard reply["cmd"] as? String == cmd, let data = reply["data"] else { throw Failure.protocolError }
            if data is NSNull { return nil }
            guard let result = data as? Object else { throw Failure.protocolError }
            return result
        }
        throw DiscordSocketError.timedOut
    }

    @discardableResult
    func packet(timeout: Double) async throws -> Object? {
        try Task.checkCancellation()
        let frame = try await Self.background { [socket] in try socket.receive(timeout: timeout) }
        try Task.checkCancellation()
        // Only touch the socket once the background receive has returned.
        // A down ACK, a settings write or a sync read may still be pending.
        if release == nil && shouldReleasePTT?() == true { try sendRelease() }
        guard let (op, body) = frame else { return nil }
        switch op {
        case 3:
            try socket.send(4, body, timeout: 0)
            return nil
        case 4: return nil
        case 1: break
        default: throw DiscordSocketError.closed
        }
        guard let obj = try JSONSerialization.jsonObject(with: body) as? Object else {
            throw Failure.protocolError
        }
        if case .pending(let nonce) = release, obj["nonce"] as? String == nonce {
            guard obj["cmd"] as? String == "PUSH_TO_TALK", obj["evt"] as? String != "ERROR",
                  obj["data"] != nil else {
                release = .rejected
                throw Failure.refused
            }
            release = .accepted
            return nil
        }
        if obj["cmd"] as? String == "DISPATCH" {
            switch obj["evt"] as? String {
            case "VOICE_SETTINGS_UPDATE":
                needsSync = true
                onVoiceChange?(obj["data"] as? Object ?? [:])
            case "VOICE_CHANNEL_SELECT":
                needsSync = true
            default: break
            }
        }
        return obj
    }
}

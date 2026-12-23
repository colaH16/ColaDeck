import Foundation
import DeckCore

struct DiscordVoice: Equatable {
    let mute: Bool
    let deaf: Bool
    let mode: String

    init?(_ data: [String: Any]) {
        func flag(_ name: String) -> Bool? {
            guard let value = data[name] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID()
            else { return nil }
            return value.boolValue
        }
        guard let mute = flag("mute"), let deaf = flag("deaf"),
              let mode = (data["mode"] as? [String: Any])?["type"] as? String, !mode.isEmpty else { return nil }
        self.mute = mute
        self.deaf = deaf
        self.mode = mode
    }

    static let ptt = "PUSH_TO_TALK"
    static let activity = "VOICE_ACTIVITY"
    var supported: Bool { mode == Self.ptt || mode == Self.activity }

    func changingMode(to value: String) -> Self {
        Self(mute: mute, deaf: deaf, mode: value)
    }

    func changingMute(to value: Bool) -> Self {
        Self(mute: value, deaf: deaf, mode: mode)
    }

    private init(mute: Bool, deaf: Bool, mode: String) {
        self.mute = mute
        self.deaf = deaf
        self.mode = mode
    }
}

enum DiscordChange: Equatable {
    case mute(Bool), deaf(Bool)
    var field: String {
        if case .mute = self { return "mute" }
        return "deaf"
    }
    var value: Bool {
        switch self { case .mute(let flag), .deaf(let flag): flag }
    }
    func matches(_ voice: DiscordVoice) -> Bool {
        switch self {
        case .mute(let flag): voice.mute == flag
        case .deaf(let flag): voice.deaf == flag
        }
    }
}

/// One press, never a queue. A release received while the write is being
/// confirmed is remembered. A release before a temporary write cancels it.
struct DiscordKeys {
    struct Press {
        let key: Int
        let action: DiscordAction
        let session: ConsoleSession
        let before: DiscordVoice
        let change: DiscordChange
        let time: Double
    }

    private(set) var press: Press?
    private(set) var sent = false
    private(set) var released = false
    private(set) var cancelled = false
    private(set) var external = false
    private(set) var expected: DiscordVoice?
    var busy: Bool { press != nil }
    var finishing: Bool { released || cancelled || external }

    mutating func begin(_ binding: DiscordBinding, key: Int, visible: Bool,
                        session: ConsoleSession, voice: DiscordVoice, time: Double) {
        guard !busy, session != .unknown,
              binding.permits(locked: session == .locked, visible: visible) else { return }
        let action = binding.action
        if session == .locked && voice.mute { return }
        if action.temporary {
            guard session == .unlocked, voice.supported, !voice.deaf else { return }
        }
        let change: DiscordChange = switch action {
        case .talk: .mute(false)
        case .silence: .mute(true)
        case .deafen: .deaf(!voice.deaf)
        case .mute: .mute(!voice.mute)
        }
        expected = voice
        press = Press(key: key, action: action, session: session, before: voice, change: change, time: time)
    }

    mutating func updateHeld(_ held: Set<Int>) {
        guard let press, press.action.temporary else { return }
        if held.isEmpty { released = true }
        else if held != [press.key] { cancelled = true }
    }

    mutating func cancel() {
        if busy { cancelled = true }
    }

    // Advance before sending, so an event arriving before the reply is recognized.
    mutating func expect(_ voice: DiscordVoice) { expected = voice }

    mutating func observe(_ voice: DiscordVoice?) {
        guard let press else { return }
        if !sent {
            if voice != press.before { external = true }
        } else if press.action.temporary, voice != expected {
            // Even if the user subsequently returns to the old value, ownership was lost.
            external = true
        }
    }

    mutating func startWrite(voice: DiscordVoice, session: ConsoleSession,
                             now: Double) -> DiscordChange? {
        guard let press, !sent, !finishing, press.before == voice, press.session == session,
              now >= press.time, now - press.time < 0.5 else { return nil }
        sent = true
        return press.change
    }

    enum End: Equatable { case none, restore(DiscordChange), uncertain }

    func end(voice: DiscordVoice, session: ConsoleSession) -> End {
        guard let press, press.action.temporary, sent, finishing else { return .none }
        guard !external, voice == expected else {
            return press.action == .talk && !voice.mute ? .uncertain : .none
        }
        guard session != .unknown else { return .uncertain }
        if press.action == .talk {
            return voice.mute ? .none : .restore(.mute(true))
        }
        guard !cancelled, session == .unlocked, voice.mode == DiscordVoice.activity,
              voice.mute, !voice.deaf else { return .none }
        // A normal PTM release explicitly enables voice activity even if muted at key-down.
        return .restore(.mute(false))
    }
}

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
    var busy: Bool { press != nil }
    var finishing: Bool { released || cancelled || external }

    mutating func begin(_ binding: DiscordBinding, key: Int, visible: Bool,
                        session: ConsoleSession, voice: DiscordVoice, time: Double) {
        guard !busy, session != .unknown,
              binding.permits(locked: session == .locked, visible: visible) else { return }
        let action = binding.action
        if session == .locked && voice.mute { return }
        if action.temporary {
            guard voice.mode == "VOICE_ACTIVITY", !voice.deaf, voice.mute == (action == .talk) else { return }
        }
        let change: DiscordChange = action == .deafen ? .deaf(!voice.deaf) : .mute(!voice.mute)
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

    mutating func observe(_ voice: DiscordVoice?) {
        guard let press else { return }
        if !sent {
            if voice != press.before { external = true }
        } else if press.action.temporary, voice != press.before.changingMute(to: press.change.value) {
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
        guard !external, voice == press.before.changingMute(to: press.change.value) else {
            return press.action == .talk && !voice.mute ? .uncertain : .none
        }
        guard session != .unknown else { return .uncertain }
        if cancelled || session != .unlocked {
            guard press.action == .talk else { return .none }
            // Only a continuous authenticated hold can reach here. Channel
            // presence is irrelevant to a client-wide mute setting.
            return .restore(.mute(true))
        }
        // The physical key-up ends a continuous hold, including after a move.
        return .restore(.mute(press.before.mute))
    }
}

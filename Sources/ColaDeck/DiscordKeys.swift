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
/// `DiscordHolds` decides when the keys of a temporary press count as released.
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
    /// Opposite temporary actions overlapped, so the end never unmutes.
    private(set) var keepsMuted = false
    /// This temporary mute took over from another one, whose unmute may have been left to it.
    private(set) var continuesMute = false
    private(set) var expected: DiscordVoice?
    var busy: Bool { press != nil }
    var finishing: Bool { released || cancelled || external }
    /// Ownership was lost, so keys pressed meanwhile must not continue from here.
    var interrupted: Bool { cancelled || external }
    /// A talk press that never started, although its overlap has to end muted.
    var lacksMute: Bool { keepsMuted && !sent && !interrupted && press?.action == .talk }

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

    /// The last key of a temporary press went up.
    mutating func release() {
        if press?.action.temporary == true { released = true }
    }

    mutating func keepMuted() {
        if press?.action.temporary == true { keepsMuted = true }
    }

    mutating func continueMute() {
        if press?.action == .silence { continuesMute = true }
    }

    /// The opposite action takes over.
    mutating func replace() {
        keepMuted()
        release()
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
        guard let press, !sent, !interrupted, press.before == voice, press.session == session,
              now >= press.time else { return nil }
        // The mute of an overlap is still due after a quick release or a slow cleanup.
        let mutesOverlap = keepsMuted && press.action == .silence
        // A mute that waited for a cleanup is never too old. If it is already released, it still
        // has to run when the microphone was left muted for it, because its end unmutes.
        let continues = continuesMute && (!released || voice.mute)
        guard mutesOverlap || continues || (!released && now - press.time < 0.5) else { return nil }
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
        guard !cancelled, !keepsMuted, session == .unlocked, voice.mode == DiscordVoice.activity,
              voice.mute, !voice.deaf else { return .none }
        // A normal PTM release explicitly enables voice activity even if muted at key-down.
        return .restore(.mute(false))
    }
}

import DeckCore
import os

extension MultiVoice {
    /// While deafened nobody hears the microphone, so an unmute never counts as reached then.
    func isSatisfied(by voice: DiscordVoice) -> Bool {
        switch self {
        case .mute: voice.mute
        case .unmute: !voice.mute && !voice.deaf
        case .deafen: voice.deaf
        case .undeafen: !voice.deaf
        }
    }
}

/// What one voice step has to do, decided from a state read directly before it. Never a toggle.
enum DiscordMultiPlan: Equatable {
    case finish(MultiResult)
    case send([DiscordChange])

    /// `before` is the state known when the step started. A step that opens the microphone or the
    /// hearing gives way to any change since then. One that closes them is always safe to send.
    init(_ command: MultiVoice, before: DiscordVoice, now: DiscordVoice) {
        if command == .unmute && now.deaf {
            self = .finish(.blocked(DiscordMulti.deafened))
        } else if command.isSatisfied(by: now) {
            self = .finish(.done)
        } else {
            switch command {
            case .mute: self = .send([.mute(true)])
            case .deafen: self = .send([.deaf(true)])
            case .unmute, .undeafen:
                guard now == before else {
                    self = .finish(.blocked(DiscordMulti.changed))
                    return
                }
                if command == .unmute {
                    self = .send([.mute(false)])
                } else {
                    // Restates a mute, since Discord may otherwise reopen the microphone.
                    self = .send(now.mute ? [.deaf(false), .mute(true)] : [.deaf(false)])
                }
            }
        }
    }
}

/// One voice step, never queued or replayed. The first result wins, so a late reply cannot change it.
@MainActor
final class DiscordMulti {
    nonisolated static let stopped = "실행 조건이 바뀌어 중지했습니다."
    nonisolated static let offline = "Discord 연결을 확인하세요."
    nonisolated static let lost = "Discord 연결이 끊겼습니다."
    nonisolated static let busy = "다른 Discord 동작이 진행 중입니다."
    nonisolated static let deafened = "듣기 차단 중에는 마이크를 켤 수 없습니다."
    nonisolated static let changed = "Discord 음성 상태가 바뀌어 중지했습니다."
    nonisolated static let refused = "Discord가 요청을 거부했습니다."
    nonisolated static let unconfirmed = "Discord 음성 상태를 확인하지 못했습니다."

    let command: MultiVoice
    let before: DiscordVoice
    private(set) var result: MultiResult?
    private(set) var sent = false
    /// The microphone was muted before an undeafen was sent, and has to stay so.
    private(set) var keepsMuted = false
    private var isValid: (@MainActor () -> Bool)?
    // Set by the cancellation itself, so nothing can be sent before the waiter notices it.
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    init(_ command: MultiVoice, before: DiscordVoice, isValid: @escaping @MainActor () -> Bool) {
        self.command = command
        self.before = before
        self.isValid = isValid
    }

    var isWanted: Bool {
        result == nil && !cancelled.withLock { $0 } && isValid?() == true
    }

    nonisolated func cancel() { cancelled.withLock { $0 = true } }

    func markSent(_ changes: [DiscordChange]) {
        sent = true
        keepsMuted = command == .undeafen && changes.contains(.mute(true))
    }

    func finish(_ value: MultiResult) {
        guard result == nil else { return }
        result = value
        isValid = nil
    }

    /// Ends the wait. A command that was already sent is still checked by the connection.
    func abandon() { finish(sent ? .unknown(Self.unconfirmed) : .blocked(Self.stopped)) }

    func loseConnection() { finish(sent ? .unknown(Self.unconfirmed) : .blocked(Self.lost)) }
}

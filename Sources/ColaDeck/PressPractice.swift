import DeckCore
import Foundation

/// Judges practice presses with the settings being edited. It only reports what a key would do.
/// Times are seconds of system uptime, so changes to the wall clock have no effect.
struct PressPractice: Equatable {
    enum Stage: Equatable {
        case idle
        /// Releasing now runs the short action.
        case short
        /// Releasing now runs the long action.
        case armed
        /// The long action already ran while the button was held.
        case ran
        case cancelled
    }

    enum Outcome: Equatable {
        case short, long, immediateLong, cancelled, interrupted
    }

    struct Attempt: Equatable, Identifiable {
        let id: Int
        /// The settings this attempt was judged by.
        let settings: LongPressSettings
        let outcome: Outcome
        /// Time from press to release. Nil if the press was interrupted.
        let released: TimeInterval?
    }

    private struct Press: Equatable {
        let settings: LongPressSettings
        let timing: PressTiming
        let started: TimeInterval
    }

    static let maxAttempts = 5

    /// Newest first.
    private(set) var attempts: [Attempt] = []
    private var press: Press?
    private var nextID = 0

    var isPressed: Bool { press != nil }

    func elapsed(at now: TimeInterval) -> TimeInterval {
        guard let press, now.isFinite else { return 0 }
        return max(0, now - press.started)
    }

    /// Derived from the time alone, so no timer is needed to move between stages.
    func stage(at now: TimeInterval) -> Stage {
        guard let press, now.isFinite else { return .idle }
        if now >= press.started + press.timing.cancel { return .cancelled }
        guard now >= press.started + press.timing.long else { return .short }
        return press.timing.actsWhileHeld ? .ran : .armed
    }

    /// Returns false, and starts nothing, for invalid settings.
    @discardableResult
    mutating func begin(at now: TimeInterval, settings: LongPressSettings) -> Bool {
        interrupt(at: now) // The release of an earlier press was lost.
        guard now.isFinite, settings.isValid else { return false }
        press = Press(settings: settings, timing: .configured(settings), started: now)
        return true
    }

    mutating func release(at now: TimeInterval) {
        guard let press else { return }
        guard now.isFinite, now >= press.started else {
            interrupt(at: now)
            return
        }
        let outcome: Outcome
        switch stage(at: now) {
        case .idle: outcome = .interrupted
        case .short: outcome = .short
        case .armed: outcome = .long
        case .ran: outcome = .immediateLong
        case .cancelled: outcome = .cancelled
        }
        finish(press, outcome, released: now - press.started)
    }

    /// Ends the press without a release. What had already happened by then still counts.
    mutating func interrupt(at now: TimeInterval) {
        guard let press else { return }
        let outcome: Outcome
        switch stage(at: now) {
        case .idle, .short, .armed: outcome = .interrupted
        case .ran: outcome = .immediateLong
        case .cancelled: outcome = .cancelled
        }
        finish(press, outcome, released: nil)
    }

    private mutating func finish(_ press: Press, _ outcome: Outcome, released: TimeInterval?) {
        self.press = nil
        attempts.insert(Attempt(id: nextID, settings: press.settings, outcome: outcome, released: released), at: 0)
        if attempts.count > Self.maxAttempts { attempts.removeLast() }
        nextID += 1
    }

    /// Rounds down, so a press never appears to have reached a limit it did not reach.
    static func text(_ elapsed: TimeInterval) -> String {
        // The tolerance absorbs the rounding error of subtracting two uptimes.
        String(format: "%.2f초", (elapsed * 100 + 0.000_1).rounded(.down) / 100)
    }
}

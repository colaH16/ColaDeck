import DeckCore
import Foundation

/// AC-023. Only a fresh, unambiguous release can issue a recording or replay command.
struct OBSKeys {
    static let warningDelay: TimeInterval = 1.5
    static let cancelDelay: TimeInterval = 4

    struct Snapshot {
        var recording: OBSRecording?
        var buffer: Bool?
        var recordRevision: UInt64
        var ready: Bool
        var recordBusy: Bool
        var bufferBusy: Bool
        var bufferRevision: UInt64 = 0
    }

    /// The revision catches a stop/restart even if the output looks unchanged.
    private struct Target: Equatable {
        let output: OBSOutput
        let revision: UInt64
    }

    private struct Press {
        let key: Int
        let started: TimeInterval
        let action: OBSAction
        let target: Target
    }

    private var press: Press?
    private var lastAction: OBSAction?
    enum Hint: String {
        case cancelled = "취소"
        case warning = "떼면 종료"
        case paused = "분할 불가"
    }
    private(set) var indication: Hint?
    var hint: String? { indication?.rawValue }
    var pressedKey: Int? { press?.key }
    private(set) var expiredOnRelease = false
    var hasPress: Bool { press != nil }

    /// The output that feedback belongs to: `.record`, or `.buffer` for both replay actions.
    var feedbackAction: OBSAction? {
        hasPress || indication != nil ? lastAction : nil
    }

    mutating func cancel() {
        press = nil
        indication = nil
    }

    /// Timers can warn or disarm, never send. A lost release expires here too.
    mutating func elapsed(now: TimeInterval) {
        guard let press else { return }
        if now >= press.started + Self.cancelDelay {
            self.press = nil
            indication = .cancelled
        } else if now >= press.started + Self.warningDelay {
            indication = press.target.output.longRequest == nil ? .cancelled : .warning
        }
    }

    mutating func input(down: Set<Int>, held: Set<Int>, entries: [Entry?],
                        state: OBSState, now: TimeInterval) -> OBSRequest? {
        let snapshot = Snapshot(recording: state.recording, buffer: state.buffer,
                                recordRevision: state.recordRevision, ready: state.ready,
                                recordBusy: state.recordBusy, bufferBusy: state.bufferBusy,
                                bufferRevision: state.bufferRevision)
        return input(down: down, held: held, entries: entries, snapshot: snapshot, now: now)
    }

    mutating func input(down: Set<Int>, held: Set<Int>, entries: [Entry?],
                        snapshot: Snapshot, now: TimeInterval) -> OBSRequest? {
        expiredOnRelease = false
        guard snapshot.ready, now.isFinite else {
            cancel()
            return nil
        }
        if let press {
            guard down.isEmpty, held.isSubset(of: [press.key]), now > press.started,
                  Self.action(at: press.key, in: entries) == press.action,
                  Self.target(of: press.action, in: snapshot) == press.target else {
                cancel()
                return nil
            }
            guard held.isEmpty else {
                elapsed(now: now)
                return nil
            }
            cancel()
            guard now < press.started + Self.cancelDelay else {
                // The HID release can reach the main actor just before the timer.
                expiredOnRelease = true
                return nil
            }
            let output = press.target.output
            if now >= press.started + Self.warningDelay { return output.longRequest }
            // Only a paused recording has no short command.
            if output == .recording(.paused) { indication = .paused }
            return output.shortRequest
        }

        if held.isEmpty || !down.isEmpty { indication = nil }
        guard down.count == 1, down == held, let key = down.first,
              let action = Self.action(at: key, in: entries),
              let target = Self.target(of: action, in: snapshot) else { return nil }
        press = Press(key: key, started: now, action: action, target: target)
        lastAction = action.unified
        return nil
    }

    private static func action(at key: Int, in entries: [Entry?]) -> OBSAction? {
        guard entries.indices.contains(key), let entry = entries[key],
              entry.kind == .regular else { return nil }
        return entry.obs
    }

    /// Reads only the selected output, so changes to the other one cannot disarm a press.
    private static func target(of action: OBSAction, in snapshot: Snapshot) -> Target? {
        switch action {
        case .launch: return nil // Handled separately by ServiceLauncher.
        case .record:
            guard !snapshot.recordBusy, let recording = snapshot.recording else { return nil }
            return Target(output: .recording(recording), revision: snapshot.recordRevision)
        case .buffer, .saveReplay:
            guard !snapshot.bufferBusy, let active = snapshot.buffer else { return nil }
            return Target(output: .buffer(active), revision: snapshot.bufferRevision)
        }
    }
}

private extension OBSOutput {
    var shortRequest: OBSRequest? {
        switch self {
        case .recording(.idle): return .startRecord
        case .recording(.recording): return .split
        case .recording(.paused): return nil
        case .buffer(false): return .startBuffer
        case .buffer(true): return .saveReplay
        }
    }

    var longRequest: OBSRequest? {
        switch self {
        case .recording(.idle), .buffer(false): return nil
        case .recording: return .stopRecord
        case .buffer: return .stopBuffer
        }
    }
}

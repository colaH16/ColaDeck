import DeckCore
import Foundation

extension Entry {
    /// The output this key controls with the built-in short and stop gestures.
    var integratedOBS: OBSAction? {
        guard kind == .regular, longAction == nil, !suppressDefaultLong, obs != .launch else { return nil }
        return obs
    }
}

/// AC-023. Only a fresh, unambiguous release can issue a recording or replay command. The one
/// exception is a key without cancellation, which stops the output once while it is held.
struct OBSKeys {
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
    struct Target: Equatable {
        let output: OBSOutput
        let revision: UInt64
    }

    /// The outputs that could be controlled when a custom key went down.
    struct Targets: Equatable {
        var record: Target?
        var buffer: Target?

        subscript(action: OBSAction) -> Target? {
            switch action {
            case .launch: nil
            case .record: record
            case .buffer: buffer
            }
        }
    }

    private struct Press {
        let key: Int
        let started: TimeInterval
        let action: OBSAction
        let target: Target
        let timing: PressTiming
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
    var pressStarted: TimeInterval? { press?.started }
    /// The timing the current press started with.
    var pressTiming: PressTiming? { press?.timing }
    private(set) var expiredOnRelease = false
    var hasPress: Bool { press != nil }

    /// The output that feedback belongs to: `.record` or `.buffer`.
    var feedbackAction: OBSAction? {
        hasPress || indication != nil ? lastAction : nil
    }

    mutating func cancel() {
        press = nil
        indication = nil
    }

    /// A cancelled hint with no press left. Its key-up may never arrive.
    var hasLeftoverHint: Bool { press == nil && indication == .cancelled }

    /// Leaves the hints of a held key alone.
    mutating func clearLeftoverHint() {
        if hasLeftoverHint { indication = nil }
    }

    /// A custom key has no short command while recording is paused.
    mutating func showPaused() {
        cancel()
        lastAction = .record
        indication = .paused
    }

    /// With cancellation, timers can warn or disarm, never send. A lost release expires here too.
    /// Without it, this returns the stop command once, if the output is still the one at key-down.
    @discardableResult
    mutating func elapsed(now: TimeInterval, snapshot: Snapshot) -> OBSRequest? {
        guard let press, now.isFinite else { return nil }
        if now >= press.started + press.timing.cancel {
            self.press = nil
            indication = .cancelled
            return nil
        }
        guard now >= press.started + press.timing.long else { return nil }
        let request = press.target.output.longRequest
        guard press.timing.actsWhileHeld else {
            indication = request == nil ? .cancelled : .warning
            return nil
        }
        cancel()
        guard snapshot.ready, Self.target(of: press.action, in: snapshot) == press.target else { return nil }
        if request == nil { indication = .cancelled }
        return request
    }

    mutating func input(down: Set<Int>, held: Set<Int>, entries: [Entry?], state: OBSState,
                        commonTiming: Bool, settings: LongPressSettings, now: TimeInterval) -> OBSRequest? {
        input(down: down, held: held, entries: entries, snapshot: Snapshot(state),
              commonTiming: commonTiming, settings: settings, now: now)
    }

    mutating func input(down: Set<Int>, held: Set<Int>, entries: [Entry?], snapshot: Snapshot,
                        commonTiming: Bool = false, settings: LongPressSettings = LongPressSettings(),
                        now: TimeInterval) -> OBSRequest? {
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
            guard held.isEmpty else { return elapsed(now: now, snapshot: snapshot) }
            cancel()
            guard now < press.started + press.timing.cancel else {
                // The HID release can reach the main actor just before the timer.
                expiredOnRelease = true
                return nil
            }
            let output = press.target.output
            if now >= press.started + press.timing.long { return output.longRequest }
            // Only a paused recording has no short command.
            if output == .recording(.paused) { indication = .paused }
            return output.shortRequest
        }

        // A custom key shows the paused hint at key-down, so its own release must not clear it.
        if !down.isEmpty || (held.isEmpty && indication != .paused) { indication = nil }
        guard down.count == 1, down == held, let key = down.first,
              entries.indices.contains(key), let entry = entries[key], let action = entry.integratedOBS,
              let target = Self.target(of: action, in: snapshot) else { return nil }
        press = Press(key: key, started: now, action: action, target: target,
                      timing: .integratedOBS(entry, common: commonTiming, settings: settings))
        lastAction = action
        return nil
    }

    private static func action(at key: Int, in entries: [Entry?]) -> OBSAction? {
        entries.indices.contains(key) ? entries[key]?.integratedOBS : nil
    }

    /// Reads only the selected output, so changes to the other one cannot disarm a press.
    static func target(of action: OBSAction, in snapshot: Snapshot) -> Target? {
        switch action {
        case .launch: return nil // Handled separately by ServiceLauncher.
        case .record:
            guard !snapshot.recordBusy, let recording = snapshot.recording else { return nil }
            return Target(output: .recording(recording), revision: snapshot.recordRevision)
        case .buffer:
            guard !snapshot.bufferBusy, let active = snapshot.buffer else { return nil }
            return Target(output: .buffer(active), revision: snapshot.bufferRevision)
        }
    }
}

extension OBSKeys.Snapshot {
    init(_ state: OBSState) {
        self.init(recording: state.recording, buffer: state.buffer, recordRevision: state.recordRevision,
                  ready: state.ready, recordBusy: state.recordBusy, bufferBusy: state.bufferBusy,
                  bufferRevision: state.bufferRevision)
    }
}

extension OBSOutput {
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

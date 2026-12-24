import DeckCore
import Foundation

/// AC-023. Only a fresh, unambiguous release can issue a recording command.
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
    }

    private struct Press {
        let key: Int
        let started: TimeInterval
        let recording: OBSRecording
        let revision: UInt64
    }

    private var press: Press?
    private(set) var hint: String?
    var hasPress: Bool { press != nil }

    mutating func cancel() {
        press = nil
        hint = nil
    }

    /// Timers can warn or disarm, never send. A lost release expires here too.
    mutating func elapsed(now: TimeInterval) {
        guard let press else { return }
        if now >= press.started + Self.cancelDelay {
            self.press = nil
            hint = "취소"
        } else if now >= press.started + Self.warningDelay {
            hint = press.recording == .idle ? "취소" : "떼면 종료"
        }
    }

    mutating func input(down: Set<Int>, held: Set<Int>, entries: [Entry?],
                        state: OBSState, now: TimeInterval) -> OBSRequest? {
        let snapshot = Snapshot(recording: state.recording, buffer: state.buffer,
                                recordRevision: state.recordRevision, ready: state.ready,
                                recordBusy: state.recordBusy, bufferBusy: state.bufferBusy)
        return input(down: down, held: held, entries: entries, snapshot: snapshot, now: now)
    }

    mutating func input(down: Set<Int>, held: Set<Int>, entries: [Entry?],
                        snapshot: Snapshot, now: TimeInterval) -> OBSRequest? {
        guard snapshot.ready, now.isFinite else {
            cancel()
            return nil
        }
        if let press {
            // The revision catches a stop/restart even if recording looks unchanged.
            guard down.isEmpty, held.isSubset(of: [press.key]), now > press.started,
                  entries.indices.contains(press.key), entries[press.key]?.obs == .record,
                  !snapshot.recordBusy, snapshot.recording == press.recording,
                  snapshot.recordRevision == press.revision else {
                cancel()
                return nil
            }
            guard held.isEmpty else {
                elapsed(now: now)
                return nil
            }
            cancel()
            guard now < press.started + Self.cancelDelay else { return nil }
            if now >= press.started + Self.warningDelay {
                return press.recording == .idle ? nil : .stopRecord
            }
            switch press.recording {
            case .idle: return .startRecord
            case .recording: return .split
            case .paused:
                hint = "분할 불가"
                return nil
            }
        }

        if held.isEmpty || !down.isEmpty { hint = nil }
        guard down.count == 1, down == held, let key = down.first,
              entries.indices.contains(key), let entry = entries[key],
              entry.kind == .regular, let action = entry.obs else { return nil }
        switch action {
        case .launch: return nil // Handled separately by ServiceLauncher.
        case .record:
            guard !snapshot.recordBusy, let recording = snapshot.recording else { return nil }
            press = Press(key: key, started: now, recording: recording, revision: snapshot.recordRevision)
            return nil
        case .buffer, .saveReplay:
            guard !snapshot.bufferBusy, let active = snapshot.buffer else { return nil }
            if action == .buffer { return active ? .stopBuffer : .startBuffer }
            guard active else {
                hint = "버퍼 꺼짐"
                return nil
            }
            return .saveReplay
        }
    }
}

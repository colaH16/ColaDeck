import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-023, AC-024. Synthetic, monotonic HID timestamps. No real OBS or USB device.
struct OBSKeysTests {
    private func rows(_ actions: OBSAction...) -> [Entry?] {
        actions.map { action in
            var entry = Entry(tile: Tile(title: "OBS", symbol: "video.fill", colorIndex: 0))
            entry.obs = action
            return entry
        }
    }

    private func snapshot(_ recording: OBSRecording? = .recording, buffer: Bool? = true,
                          revision: UInt64 = 7, ready: Bool = true, recordBusy: Bool = false,
                          bufferBusy: Bool = false, bufferRevision: UInt64 = 0) -> OBSKeys.Snapshot {
        OBSKeys.Snapshot(recording: recording, buffer: buffer, recordRevision: revision,
                         ready: ready, recordBusy: recordBusy, bufferBusy: bufferBusy,
                         bufferRevision: bufferRevision)
    }

    @Test func releaseBoundaries() {
        let entries = rows(.record)
        let states: [(OBSRecording, OBSRequest?, OBSRequest?)] = [
            (.idle, .startRecord, nil), (.recording, .split, .stopRecord), (.paused, nil, .stopRecord)
        ]
        for (recording, short, long) in states {
            let state = snapshot(recording)
            let cases: [(TimeInterval, OBSRequest?)] = [
                (11.5.nextDown, short), (11.5, long), (14.0.nextDown, long), (14, nil), (14.1, nil)
            ]
            for (end, expected) in cases {
                var keys = OBSKeys()
                #expect(keys.input(down: [0], held: [0], entries: entries, snapshot: state, now: 10) == nil)
                #expect(keys.hasPress)
                let result = keys.input(down: [], held: [], entries: entries, snapshot: state, now: end)
                #expect(result == expected)
                #expect(!keys.hasPress)
                if recording == .paused && end < 11.5 { #expect(keys.hint == "분할 불가") }
                #expect(keys.input(down: [], held: [], entries: entries, snapshot: state, now: end + 1) == nil)
            }
        }
    }

    @Test func timerOnlyWarnsThenDisarmsEvenWithoutRelease() {
        let entries = rows(.record)
        for state in [snapshot(.idle), snapshot(.recording), snapshot(.paused)] {
            var keys = OBSKeys()
            #expect(!keys.hasPress && keys.hint == nil)
            #expect(keys.input(down: [0], held: [0], entries: entries, snapshot: state, now: 10) == nil)
            #expect(keys.elapsed(now: 11.5.nextDown, snapshot: state) == nil)
            #expect(keys.hint == nil)
            #expect(keys.elapsed(now: 11.5, snapshot: state) == nil)
            #expect(keys.hint == (state.recording == .idle ? "취소" : "떼면 종료"))
            #expect(keys.feedbackAction == .record)
            #expect(keys.input(down: [], held: [0], entries: entries, snapshot: state, now: 14.0.nextDown) == nil)
            #expect(keys.hasPress)
            #expect(keys.elapsed(now: 14, snapshot: state) == nil)
            #expect(!keys.hasPress && keys.hint == "취소")
            #expect(keys.elapsed(now: 15, snapshot: state) == nil)
            #expect(keys.input(down: [], held: [], entries: entries, snapshot: state, now: 16) == nil)
            #expect(keys.hint == nil)
        }
    }

    @Test func unreadyDownCannotArmOnRecovery() {
        let entries = rows(.record)
        for initial in [snapshot(nil), snapshot(ready: false), snapshot(recordBusy: true)] {
            var keys = OBSKeys()
            #expect(keys.input(down: [0], held: [0], entries: entries, snapshot: initial, now: 1) == nil)
            #expect(!keys.hasPress)
            #expect(keys.input(down: [], held: [0], entries: entries, snapshot: snapshot(), now: 2) == nil)
            #expect(keys.input(down: [], held: [], entries: entries, snapshot: snapshot(), now: 3) == nil)
        }
    }

    @Test func interruptionsDiscardBothShortAndLongActions() {
        let entries = rows(.record)
        // Same reported mode with a different revision includes external stop then restart.
        for changed in [snapshot(.idle), snapshot(.paused), snapshot(nil), snapshot(revision: 9),
                        snapshot(ready: false), snapshot(recordBusy: true)] {
            for end in [1.4, 3.0] {
                var keys = OBSKeys()
                #expect(keys.input(down: [0], held: [0], entries: entries, snapshot: snapshot(), now: 1) == nil)
                #expect(keys.input(down: [], held: [], entries: entries, snapshot: changed, now: end) == nil)
                #expect(!keys.hasPress)
            }
        }
        var keys = OBSKeys()
        #expect(keys.input(down: [0], held: [0], entries: entries, snapshot: snapshot(), now: 1) == nil)
        #expect(keys.input(down: [], held: [0], entries: entries, snapshot: snapshot(.idle), now: 2) == nil)
        #expect(keys.input(down: [], held: [], entries: entries, snapshot: snapshot(), now: 3) == nil)
    }

    @Test func cancelOnSessionScreenOrConnectionChange() {
        var keys = OBSKeys()
        let entries = rows(.record)
        #expect(keys.input(down: [0], held: [0], entries: entries, snapshot: snapshot(), now: 1) == nil)
        keys.elapsed(now: 2.5, snapshot: snapshot())
        keys.cancel()
        keys.elapsed(now: 2.6, snapshot: snapshot())
        #expect(!keys.hasPress && keys.hint == nil)
        #expect(keys.input(down: [], held: [], entries: entries, snapshot: snapshot(), now: 3) == nil)
        #expect(keys.input(down: [0], held: [0], entries: entries, snapshot: snapshot(), now: 4) == nil)
        #expect(keys.input(down: [], held: [], entries: rows(.launch), snapshot: snapshot(), now: 6) == nil)
    }

    @Test func chordsAndAmbiguousTimeCannotTriggerCommands() {
        let entries = rows(.record, .buffer)
        var keys = OBSKeys()
        #expect(keys.input(down: [0, 1], held: [0, 1], entries: entries, snapshot: snapshot(), now: 1) == nil)
        #expect(!keys.hasPress)
        #expect(keys.input(down: [0], held: [0], entries: entries, snapshot: snapshot(), now: 2) == nil)
        #expect(keys.input(down: [1], held: [0, 1], entries: entries, snapshot: snapshot(), now: 3) == nil)
        #expect(keys.input(down: [], held: [], entries: entries, snapshot: snapshot(), now: 4) == nil)
        for end in [4.9, 5.0, Double.nan, Double.infinity] {
            #expect(keys.input(down: [0], held: [0], entries: entries, snapshot: snapshot(), now: 5) == nil)
            #expect(keys.input(down: [], held: [], entries: entries, snapshot: snapshot(), now: end) == nil)
            #expect(!keys.hasPress)
        }
    }

    // AC-023. Boards may hold two replay keys. Each position uses the same release-only gesture.
    @Test(arguments: [0, 1], [false, true])
    func replayReleaseBoundaries(_ key: Int, active: Bool) {
        let entries = rows(.buffer, .buffer)
        let state = snapshot(buffer: active, bufferRevision: 12)
        let short: OBSRequest = active ? .saveReplay : .startBuffer
        let long: OBSRequest? = active ? .stopBuffer : nil
        let cases: [(TimeInterval, OBSRequest?)] = [
            (11.5.nextDown, short), (11.5, long), (14.0.nextDown, long), (14, nil), (14.1, nil)
        ]
        for (end, expected) in cases {
            var keys = OBSKeys()
            #expect(keys.input(down: [key], held: [key], entries: entries, snapshot: state, now: 10) == nil)
            #expect(keys.hasPress && keys.pressedKey == key)
            #expect(keys.input(down: [], held: [key], entries: entries, snapshot: state, now: 11) == nil)
            let result = keys.input(down: [], held: [], entries: entries, snapshot: state, now: end)
            #expect(result == expected)
            #expect(!keys.hasPress)
            #expect(keys.expiredOnRelease == (end >= 14))
            #expect(keys.input(down: [], held: [], entries: entries, snapshot: state, now: end + 1) == nil)
        }
    }

    // AC-024. The timer can warn or cancel, but never issue a command on its own.
    @Test(arguments: [1, 2], [false, true])
    func replayWarningAndMissingRelease(_ key: Int, active: Bool) {
        let entries = rows(.record, .buffer, .buffer)
        let state = snapshot(buffer: active)
        var keys = OBSKeys()
        #expect(keys.input(down: [key], held: [key], entries: entries, snapshot: state, now: 10) == nil)
        #expect(keys.elapsed(now: 11.5.nextDown, snapshot: state) == nil)
        #expect(keys.indication == nil)
        #expect(keys.elapsed(now: 11.5, snapshot: state) == nil)
        #expect(keys.feedbackAction == .buffer && keys.pressedKey == key)
        #expect(keys.indication == (active ? .warning : .cancelled))
        #expect(keys.input(down: [], held: [key], entries: entries, snapshot: state, now: 14.0.nextDown) == nil)
        #expect(keys.hasPress)
        #expect(keys.elapsed(now: 14, snapshot: state) == nil)
        #expect(!keys.hasPress && keys.indication == .cancelled)
        #expect(keys.input(down: [], held: [], entries: entries, snapshot: state, now: 15) == nil)
        #expect(keys.indication == nil)
    }

    @Test(arguments: [0, 1])
    func unavailableReplayNeverArmsOnRecovery(_ key: Int) {
        let entries = rows(.buffer, .buffer)
        for initial in [snapshot(buffer: nil), snapshot(ready: false), snapshot(bufferBusy: true)] {
            var keys = OBSKeys()
            #expect(keys.input(down: [key], held: [key], entries: entries, snapshot: initial, now: 1) == nil)
            #expect(!keys.hasPress)
            #expect(keys.input(down: [], held: [key], entries: entries, snapshot: snapshot(), now: 2) == nil)
            #expect(keys.input(down: [], held: [], entries: entries, snapshot: snapshot(), now: 3) == nil)
        }
    }

    @Test(arguments: [0, 1], [false, true])
    func replayInterruptionsDiscardBothActions(_ key: Int, active: Bool) {
        let entries = rows(.buffer, .buffer)
        let initial = snapshot(buffer: active)
        // A matching value with a new revision still indicates an observed transition.
        let changes = [
            snapshot(buffer: !active), snapshot(buffer: active, bufferRevision: 2), snapshot(buffer: nil),
            snapshot(buffer: active, ready: false), snapshot(buffer: active, bufferBusy: true)
        ]
        for changed in changes {
            for end in [1.4, 3.0] {
                var keys = OBSKeys()
                #expect(keys.input(down: [key], held: [key], entries: entries, snapshot: initial, now: 1) == nil)
                #expect(keys.input(down: [], held: [], entries: entries, snapshot: changed, now: end) == nil)
                #expect(!keys.hasPress)
            }
        }
        var keys = OBSKeys()
        #expect(keys.input(down: [key], held: [key], entries: entries, snapshot: initial, now: 1) == nil)
        keys.elapsed(now: 2.5, snapshot: initial)
        keys.cancel()
        #expect(keys.indication == nil && !keys.hasPress)
        #expect(keys.input(down: [], held: [], entries: entries, snapshot: initial, now: 3) == nil)
    }

    @Test func commonTimingMovesBothBoundaries() {
        let entries = rows(.record)
        let cases: [(TimeInterval, OBSRequest?)] = [
            ((10 + 0.30).nextDown, .split), (10 + 0.30, .stopRecord), (11.0.nextDown, .stopRecord), (11, nil)
        ]
        for (end, expected) in cases {
            var keys = OBSKeys()
            #expect(keys.input(down: [0], held: [0], entries: entries, snapshot: snapshot(),
                               commonTiming: true, now: 10) == nil)
            #expect(keys.input(down: [], held: [], entries: entries, snapshot: snapshot(), now: end) == expected)
        }
    }

    /// Presses key 0 at 10.
    private func pressed(_ entries: [Entry?], _ state: OBSKeys.Snapshot, common: Bool = true,
                         _ settings: LongPressSettings) -> OBSKeys {
        var keys = OBSKeys()
        #expect(keys.input(down: [0], held: [0], entries: entries, snapshot: state, commonTiming: common,
                           settings: settings, now: 10) == nil)
        #expect(keys.hasPress)
        return keys
    }

    @Test(arguments: [(10, 50), (20, 50), (27, 50), (30, 100), (49, 50), (70, 200), (150, 300)])
    func configuredReleaseBoundaries(_ recognition: Int, _ cancellation: Int) {
        let settings = LongPressSettings(recognition: recognition, cancellation: cancellation)
        let entries = rows(.record)
        let long = 10 + Double(recognition) / 100, limit = 10 + Double(cancellation) / 100
        let cases: [(TimeInterval, OBSRequest?)] = [
            (long.nextDown, .split), (long, .stopRecord), (limit.nextDown, .stopRecord), (limit, nil)
        ]
        for (end, expected) in cases {
            var keys = pressed(entries, snapshot(), settings)
            #expect(keys.input(down: [], held: [], entries: entries, snapshot: snapshot(), now: end) == expected)
            #expect(keys.expiredOnRelease == (end == limit))
        }
        var held = pressed(entries, snapshot(), settings)
        for time in [long.nextDown, long, limit.nextDown, limit, limit + 1] {
            #expect(held.elapsed(now: time, snapshot: snapshot()) == nil)
        }
        #expect(!held.hasPress && held.indication == .cancelled)
    }

    @Test(arguments: [10, 20, 27, 30, 49, 70, 150])
    func withoutCancellationStopsOnceAtRecognition(_ recognition: Int) {
        let settings = LongPressSettings(recognition: recognition, cancellation: 300, cancellationEnabled: false)
        let long = 10 + Double(recognition) / 100
        let cases: [([Entry?], OBSKeys.Snapshot, OBSRequest, OBSRequest)] = [
            (rows(.record), snapshot(), .split, .stopRecord),
            (rows(.buffer), snapshot(), .saveReplay, .stopBuffer)
        ]
        for (entries, state, short, stop) in cases {
            var held = pressed(entries, state, settings)
            #expect(held.elapsed(now: long.nextDown, snapshot: state) == nil)
            #expect(held.elapsed(now: long, snapshot: state) == stop)
            #expect(!held.hasPress && held.indication == nil)
            #expect(held.elapsed(now: long + 1, snapshot: state) == nil)
            #expect(held.input(down: [], held: [0], entries: entries, snapshot: state, now: long + 2) == nil)
            #expect(held.input(down: [], held: [], entries: entries, snapshot: state, now: long + 3) == nil)

            // The release can arrive before the timer. There is no upper limit.
            for (end, expected) in [(long.nextDown, short), (long, stop), (60, stop)] {
                var keys = pressed(entries, state, settings)
                #expect(keys.input(down: [], held: [], entries: entries, snapshot: state, now: end) == expected)
                #expect(keys.elapsed(now: end + 1, snapshot: state) == nil)
            }
        }
    }

    @Test func withoutCancellationNeverStopsAnotherOutput() {
        let settings = LongPressSettings(cancellationEnabled: false)
        let entries = rows(.record)
        for changed in [snapshot(.idle), snapshot(.paused), snapshot(nil), snapshot(revision: 9),
                        snapshot(ready: false), snapshot(recordBusy: true)] {
            var keys = pressed(entries, snapshot(), settings)
            #expect(keys.elapsed(now: 11, snapshot: changed) == nil)
            #expect(!keys.hasPress)
            #expect(keys.elapsed(now: 12, snapshot: snapshot()) == nil)
        }
        // Nothing to stop, and holding must not start it either.
        var idle = pressed(entries, snapshot(.idle), settings)
        #expect(idle.elapsed(now: 11, snapshot: snapshot(.idle)) == nil)
        #expect(!idle.hasPress && idle.indication == .cancelled)
        #expect(idle.input(down: [], held: [], entries: entries, snapshot: snapshot(.idle), now: 12) == nil)
        // A chord or an invalid clock never stops anything.
        var chord = pressed(rows(.record, .buffer), snapshot(), settings)
        #expect(chord.input(down: [1], held: [0, 1], entries: rows(.record, .buffer), snapshot: snapshot(),
                            now: 10.5) == nil)
        #expect(chord.elapsed(now: 11, snapshot: snapshot()) == nil)
        var invalid = pressed(entries, snapshot(), settings)
        #expect(invalid.elapsed(now: .infinity, snapshot: snapshot()) == nil)
    }

    @Test func overridesApplyOnlyWithCommonTiming() {
        var entries = rows(.record)
        entries[0]?.cancelOverride = false
        var off = pressed(entries, snapshot(), LongPressSettings())
        #expect(off.elapsed(now: 10 + 0.30, snapshot: snapshot()) == .stopRecord)
        var legacy = pressed(entries, snapshot(), common: false,
                             LongPressSettings(recognition: 20, cancellation: 50, cancellationEnabled: false))
        #expect(legacy.elapsed(now: 11.5, snapshot: snapshot()) == nil)
        #expect(legacy.indication == .warning)
        entries[0]?.cancelOverride = true
        var on = pressed(entries, snapshot(), LongPressSettings(cancellationEnabled: false))
        #expect(on.elapsed(now: 10.5, snapshot: snapshot()) == nil)
        #expect(on.indication == .warning)
        #expect(on.elapsed(now: 11, snapshot: snapshot()) == nil)
        #expect(!on.hasPress)
    }

    @Test func customKeysNeverUseTheBuiltInGesture() {
        var suppressed = rows(.record)
        suppressed[0]?.suppressDefaultLong = true
        var paired = rows(.buffer)
        paired[0]?.longAction = .folder(UUID())
        for entries in [suppressed, paired] {
            var keys = OBSKeys()
            #expect(keys.input(down: [0], held: [0], entries: entries, snapshot: snapshot(), now: 10) == nil)
            #expect(!keys.hasPress)
            #expect(keys.input(down: [], held: [], entries: entries, snapshot: snapshot(), now: 12) == nil)
        }
    }

    @Test func pausedHintOfCustomKeyLastsUntilTheNextDown() {
        var entries = rows(.record, .buffer)
        entries[0]?.suppressDefaultLong = true
        let state = snapshot(.paused)
        var keys = OBSKeys()
        #expect(keys.input(down: [0], held: [0], entries: entries, snapshot: state, now: 10) == nil)
        keys.showPaused()
        for (held, time) in [(Set([0]), 10.1), (Set<Int>(), 10.2), (Set<Int>(), 10.3)] {
            #expect(keys.input(down: [], held: held, entries: entries, snapshot: state, now: time) == nil)
            #expect(keys.indication == .paused && keys.feedbackAction == .record && !keys.hasPress)
        }
        #expect(keys.input(down: [1], held: [1], entries: entries, snapshot: state, now: 11) == nil)
        #expect(keys.indication == nil && keys.hasPress)
    }

    @Test func onlyTheHintOfAnEndedPressIsLeftover() {
        let entries = rows(.record)
        for recording in [OBSRecording.idle, .recording] {
            let state = snapshot(recording)
            var keys = pressed(entries, state, LongPressSettings(recognition: 70, cancellation: 200))
            #expect(keys.elapsed(now: 11, snapshot: state) == nil)
            let hint: OBSKeys.Hint = recording == .idle ? .cancelled : .warning
            keys.clearLeftoverHint()
            #expect(keys.hasPress && keys.indication == hint)
            #expect(keys.elapsed(now: 12, snapshot: state) == nil)
            #expect(keys.hasLeftoverHint)
            keys.clearLeftoverHint()
            #expect(keys.indication == nil)
        }
        var paused = OBSKeys()
        paused.showPaused()
        paused.clearLeftoverHint()
        #expect(paused.indication == .paused)
    }

    @Test func independentOutputsAndLaunchOnlyKey() {
        let entries = rows(.record, .buffer, .launch)
        var keys = OBSKeys()
        #expect(keys.input(down: [2], held: [2], entries: entries, snapshot: snapshot(), now: 1) == nil)
        #expect(!keys.hasPress)
        #expect(keys.input(down: [], held: [], entries: entries, snapshot: snapshot(), now: 1.2) == nil)
        #expect(keys.input(down: [1], held: [1], entries: entries, snapshot: snapshot(), now: 2) == nil)
        let recordChanged = snapshot(.idle, revision: 8)
        #expect(keys.input(down: [], held: [], entries: entries, snapshot: recordChanged, now: 2.2) == .saveReplay)
        #expect(keys.input(down: [0], held: [0], entries: entries, snapshot: recordChanged, now: 3) == nil)
        let bufferChanged = snapshot(.idle, buffer: false, revision: 8, bufferRevision: 1)
        #expect(keys.input(down: [], held: [], entries: entries, snapshot: bufferChanged, now: 3.2) == .startRecord)
    }
}

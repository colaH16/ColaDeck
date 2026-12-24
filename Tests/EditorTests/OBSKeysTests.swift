import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-023. Synthetic, monotonic HID timestamps. No real OBS or USB device.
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
                          bufferBusy: Bool = false) -> OBSKeys.Snapshot {
        OBSKeys.Snapshot(recording: recording, buffer: buffer, recordRevision: revision,
                         ready: ready, recordBusy: recordBusy, bufferBusy: bufferBusy)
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
            keys.elapsed(now: 11.5.nextDown)
            #expect(keys.hint == nil)
            keys.elapsed(now: 11.5)
            #expect(keys.hint == (state.recording == .idle ? "취소" : "떼면 종료"))
            #expect(keys.input(down: [], held: [0], entries: entries, snapshot: state, now: 14.0.nextDown) == nil)
            #expect(keys.hasPress)
            keys.elapsed(now: 14)
            #expect(!keys.hasPress && keys.hint == "취소")
            keys.elapsed(now: 15)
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
        keys.elapsed(now: 2.5)
        keys.cancel()
        keys.elapsed(now: 2.6)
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

    @Test func bufferCommandsUseSingleDownOnly() {
        let entries = rows(.buffer, .saveReplay, .launch)
        let cases: [(Int, OBSKeys.Snapshot, OBSRequest?)] = [
            (0, snapshot(buffer: false), .startBuffer), (0, snapshot(), .stopBuffer),
            (1, snapshot(), .saveReplay), (1, snapshot(buffer: false), nil), (2, snapshot(), nil),
            (0, snapshot(buffer: nil), nil), (1, snapshot(buffer: nil), nil),
            (0, snapshot(ready: false), nil), (1, snapshot(ready: false), nil),
            (0, snapshot(bufferBusy: true), nil), (1, snapshot(bufferBusy: true), nil)
        ]
        for (key, state, expected) in cases {
            var keys = OBSKeys()
            let result = keys.input(down: [key], held: [key], entries: entries, snapshot: state, now: 1)
            #expect(result == expected)
            #expect(!keys.hasPress)
            if key == 1 && state.buffer == false { #expect(keys.hint == "버퍼 꺼짐") }
            #expect(keys.input(down: [], held: [key], entries: entries, snapshot: snapshot(), now: 2) == nil)
            #expect(keys.input(down: [], held: [], entries: entries, snapshot: snapshot(), now: 3) == nil)
        }
    }
}

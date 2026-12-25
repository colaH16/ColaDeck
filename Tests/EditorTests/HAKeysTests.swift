import Foundation
import Testing
import DeckCore
@testable import ColaDeck

// AC-002, AC-006: one decision per press, on synthetic monotonic timestamps.
struct HAKeysTests {
    private let folder = UUID()
    private let climate = HABinding(serverID: UUID(), entityID: "climate.room")
    private let prior = LongPressSettings(recognition: 70, cancellation: 200)

    /// Tap and long actions of keys that follow the common timing in the same way.
    private var pairs: [(KeyAction, KeyAction)] {
        [(.ha(climate), .folder(folder)), (.obs(.record), .obs(.launch))]
    }

    private func entry(_ tap: KeyAction?, long: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: Tile(title: "방", symbol: "star", colorIndex: 1), visible: true)
        entry.action = tap
        entry.longAction = long
        return entry
    }

    private func input(_ keys: inout HAKeys, _ entry: Entry, down: Bool, at time: TimeInterval,
                       common: Bool = true, settings: LongPressSettings = LongPressSettings()) -> HAKeys.Outcome {
        let set: Set<Int> = down ? [0] : []
        return keys.input(down: set, held: set, physical: set, entries: [entry], commonTiming: common,
                          settings: settings, generation: 1, outputs: OBSKeys.Targets(), now: time)
    }

    /// The outcome of a release at `end` for a press at 10.
    private func release(_ entry: Entry, at end: TimeInterval, common: Bool = true,
                         settings: LongPressSettings = LongPressSettings()) -> HAKeys.Outcome {
        var keys = HAKeys()
        #expect(input(&keys, entry, down: true, at: 10, common: common, settings: settings) == .none)
        #expect(keys.press?.key == 0)
        let outcome = input(&keys, entry, down: false, at: end, common: common, settings: settings)
        #expect(keys.press == nil)
        #expect(input(&keys, entry, down: false, at: end + 1, common: common, settings: settings) == .none)
        return outcome
    }

    @Test func effectiveTiming() {
        let off = LongPressSettings(recognition: 27, cancellation: 50, cancellationEnabled: false)
        let on = LongPressSettings(recognition: 27, cancellation: 50)
        let immediate = PressTiming(long: 0.27, cancel: .infinity, actsWhileHeld: true)
        let limited = PressTiming(long: 0.27, cancel: 0.5)
        #expect(PressTiming.configured(LongPressSettings()) == .common)
        #expect(PressTiming.common == PressTiming(long: 0.30, cancel: 1.00))
        #expect(PressTiming.configured(on) == limited && PressTiming.configured(off) == immediate)
        #expect(PressTiming.configured(on, override: false) == immediate)
        #expect(PressTiming.configured(off, override: true) == limited)
        // No timer may ever wait for an infinite delay.
        #expect(immediate.steps == [0.27] && limited.steps == [0.27, 0.5])
        #expect(PressTiming.legacyClimate.steps == [HAKeys.threshold])
        var key = entry(.ha(climate), long: .folder(folder))
        key.cancelOverride = true
        #expect(PressTiming.custom(key, common: false, settings: off) == .legacyClimate)
        #expect(PressTiming.integratedOBS(key, common: false, settings: off) == .legacyOBS)
        #expect(PressTiming.custom(key, common: true, settings: off) == limited)
        // Other long actions keep 0.70 and 2.00 seconds until the board switches.
        let other = entry(.nextPage, long: .previousPage)
        #expect(PressTiming.custom(other, common: false) == PressTiming(long: 0.70, cancel: 2.00))
        #expect(PressTiming.custom(other, common: true) == .common)
    }

    @Test(arguments: [(10, 50), (20, 50), (27, 50), (30, 100), (49, 50), (70, 200), (150, 300)])
    func configuredBoundaries(_ recognition: Int, _ cancellation: Int) {
        let settings = LongPressSettings(recognition: recognition, cancellation: cancellation)
        let long = 10 + Double(recognition) / 100, limit = 10 + Double(cancellation) / 100
        for (tap, held) in pairs {
            let key = entry(tap, long: held)
            #expect(action(release(key, at: long.nextDown, settings: settings)) == tap)
            #expect(action(release(key, at: long, settings: settings)) == held)
            #expect(action(release(key, at: limit.nextDown, settings: settings)) == held)
            #expect(release(key, at: limit, settings: settings) == .cancelled(0))
        }
    }

    @Test(arguments: [10, 20, 27, 30, 49, 70, 150])
    func withoutCancellationRunsOnce(_ recognition: Int) {
        let settings = LongPressSettings(recognition: recognition, cancellation: 300, cancellationEnabled: false)
        let long = 10 + Double(recognition) / 100
        for (tap, held) in pairs {
            let key = entry(tap, long: held)
            var keys = HAKeys()
            #expect(input(&keys, key, down: true, at: 10, settings: settings) == .none)
            #expect(keys.elapsed(now: long.nextDown) == .none)
            #expect(action(keys.elapsed(now: long)) == held)
            #expect(keys.elapsed(now: long + 1) == .none)
            #expect(input(&keys, key, down: false, at: long + 2, settings: settings) == .none)
            // A release that arrives before the timer decides instead of it.
            #expect(action(release(key, at: long.nextDown, settings: settings)) == tap)
            #expect(action(release(key, at: long, settings: settings)) == held)
            #expect(action(release(key, at: 60, settings: settings)) == held)
        }
    }

    @Test func settingsNeverDelayTapOnlyKeys() {
        let settings = LongPressSettings(recognition: 150, cancellation: 300, cancellationEnabled: false)
        var keys = HAKeys()
        let key = entry(.ha(climate))
        #expect(action(input(&keys, key, down: true, at: 10, settings: settings)) == .ha(climate))
        #expect(keys.press == nil && keys.elapsed(now: 20) == .none)
    }

    private func action(_ outcome: HAKeys.Outcome) -> KeyAction? {
        guard case .run(let press, let longPress) = outcome else { return nil }
        return press.action(longPress: longPress)
    }

    @Test func commonReleaseBoundaries() {
        let key = entry(.ha(climate), long: .folder(folder))
        #expect(action(release(key, at: 10.1)) == .ha(climate))
        #expect(action(release(key, at: (10 + 0.30).nextDown)) == .ha(climate))
        #expect(action(release(key, at: 10 + 0.30)) == .folder(folder))
        #expect(action(release(key, at: 11.0.nextDown)) == .folder(folder))
        #expect(release(key, at: 11) == .cancelled(0))
        #expect(release(key, at: 30) == .cancelled(0))
        #expect(release(key, at: 10) == .interrupted)
    }

    @Test func timerArmsThenCancelsButNeverRuns() {
        var keys = HAKeys()
        let key = entry(.ha(climate), long: .folder(folder))
        #expect(input(&keys, key, down: true, at: 10, settings: prior) == .none)
        #expect(keys.elapsed(now: 10.5) == .none)
        #expect(keys.elapsed(now: 10.8) == .armed(0))
        #expect(keys.elapsed(now: 10.9) == .none)
        #expect(keys.elapsed(now: 12) == .cancelled(0))
        #expect(input(&keys, key, down: false, at: 12.1) == .none)
        // A timer that is late for both steps must not offer the long action.
        #expect(input(&keys, key, down: true, at: 20, settings: prior) == .none)
        #expect(keys.elapsed(now: 23) == .cancelled(0))
    }

    @Test func legacyClimateFolderOpensWhileHeld() {
        let key = entry(.ha(climate), long: .folder(folder))
        #expect(action(release(key, at: 10.6, common: false)) == .ha(climate))
        #expect(action(release(key, at: 15, common: false)) == .folder(folder))
        var keys = HAKeys()
        #expect(input(&keys, key, down: true, at: 10, common: false) == .none)
        #expect(keys.elapsed(now: 10.6) == .none)
        #expect(action(keys.elapsed(now: 10 + HAKeys.threshold)) == .folder(folder))
        #expect(keys.press == nil)
        #expect(input(&keys, key, down: false, at: 11, common: false) == .none)
    }

    @Test func legacyOBSPairKeepsItsDelays() {
        let key = entry(.obs(.record), long: .folder(folder))
        #expect(action(release(key, at: 11, common: false)) == .obs(.record))
        #expect(action(release(key, at: 11.5, common: false)) == .folder(folder))
        #expect(action(release(key, at: 13.9, common: false)) == .folder(folder))
        #expect(release(key, at: 14, common: false) == .cancelled(0))
        #expect(action(release(key, at: 11, settings: prior)) == .folder(folder))
    }

    @Test func longOnlyKeyIgnoresShortRelease() {
        let key = entry(nil, long: .obs(.launch))
        #expect(action(release(key, at: 10.3, settings: prior)) == nil)
        #expect(action(release(key, at: 11, settings: prior)) == .obs(.launch))
    }

    @Test func tapOnlyKeysActOnceOnDown() {
        var suppressed = entry(.obs(.record))
        suppressed.suppressDefaultLong = true
        for key in [entry(.ha(climate)), suppressed] {
            var keys = HAKeys()
            #expect(action(input(&keys, key, down: true, at: 10)) == key.action)
            #expect(keys.press == nil)
            #expect(input(&keys, key, down: false, at: 13) == .none)
        }
        // These belong to OBSClient, DiscordClient and DeviceScreen.
        for tap in [KeyAction.obs(.record), .obs(.buffer), .discord(DiscordBinding(.talk)), .folder(folder), .nextPage] {
            var keys = HAKeys()
            #expect(input(&keys, entry(tap), down: true, at: 10) == .none)
            #expect(keys.press == nil)
        }
    }

    @Test func interruptedPressIsNeverReplayed() {
        let key = entry(.ha(climate), long: .folder(folder))
        func start() -> HAKeys {
            var keys = HAKeys()
            #expect(input(&keys, key, down: true, at: 10) == .none)
            return keys
        }
        // A second key, even one the current frame does not accept.
        for down in [Set([1]), []] {
            var keys = start()
            let outcome = keys.input(down: down, held: [0], physical: [0, 1], entries: [key, key], commonTiming: true,
                                     generation: 1, outputs: OBSKeys.Targets(), now: 10.3)
            #expect(outcome == .interrupted)
            #expect(input(&keys, key, down: false, at: 11) == .none)
        }
        var edited = start()
        #expect(input(&edited, entry(.ha(climate)), down: false, at: 10.3) == .interrupted)
        var cancelled = start()
        cancelled.cancel()
        #expect(cancelled.elapsed(now: 11) == .none)
        #expect(input(&cancelled, key, down: false, at: 11) == .none)
        var invalid = start()
        #expect(input(&invalid, key, down: false, at: .nan) == .interrupted)
    }
}

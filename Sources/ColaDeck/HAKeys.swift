import DeckCore
import Foundation

/// When a held key turns into a long press, and when it is given up.
struct PressTiming: Equatable {
    let long: TimeInterval
    let cancel: TimeInterval
    /// Acts at `long` while the key is still down, instead of on release.
    var actsWhileHeld = false

    static let common = configured(LongPressSettings())
    /// Boards from before common timing keep the delays they were used with.
    static let legacyOBS = PressTiming(long: 1.5, cancel: 4)
    static let legacyClimate = PressTiming(long: HAKeys.threshold, cancel: .infinity, actsWhileHeld: true)
    /// Any other long action on such a board. Does not follow later changes of the defaults.
    static let legacyCustom = PressTiming(long: 0.70, cancel: 2.00)

    /// Without cancellation there is nothing to wait for, so the long action runs once at `long`.
    static func configured(_ settings: LongPressSettings, override: Bool? = nil) -> PressTiming {
        let long = TimeInterval(settings.recognition) / 100
        guard settings.allowsCancellation(override) else {
            return PressTiming(long: long, cancel: .infinity, actsWhileHeld: true)
        }
        return PressTiming(long: long, cancel: TimeInterval(settings.cancellation) / 100)
    }

    /// When a timer has something to do. Never contains an infinite delay.
    var steps: [TimeInterval] { [long, cancel].filter(\.isFinite) }

    /// How late a timer may still act on a held key. After a longer stall the key may have been
    /// released without a report yet, so only a real release can decide.
    static let maxTimerDelay: TimeInterval = 0.5

    static func integratedOBS(common: Bool) -> PressTiming { common ? .common : .legacyOBS }

    /// Settings and overrides apply only once the board uses common timing.
    static func integratedOBS(_ entry: Entry, common: Bool, settings: LongPressSettings) -> PressTiming {
        common ? .configured(settings, override: entry.cancelOverride) : .legacyOBS
    }

    /// For a key with its own long action.
    static func custom(_ entry: Entry, common: Bool,
                       settings: LongPressSettings = LongPressSettings()) -> PressTiming {
        if common { return .configured(settings, override: entry.cancelOverride) }
        if case .folder? = entry.longAction, entry.ha?.entityID.hasPrefix("climate.") == true { return .legacyClimate }
        return entry.obs == .record || entry.obs == .buffer ? .legacyOBS : .legacyCustom
    }
}

/// Decides between tap and long press for regular keys. It only reports the decision, once.
/// Tap-only folder and page keys belong to `DeviceScreen`, tap-only Discord keys to
/// `DiscordClient`, and keys with the built-in OBS long press to `OBSClient`.
struct HAKeys {
    /// Delay of the climate folder on boards without common timing.
    static let threshold: TimeInterval = 0.65

    /// Everything a delayed decision must still match when it is carried out.
    struct Press: Equatable {
        let key: Int
        let entry: Entry
        let started: TimeInterval
        let timing: PressTiming
        /// The Home Assistant connection at key-down.
        let generation: UInt64
        /// The OBS outputs at key-down.
        let outputs: OBSKeys.Targets

        func action(longPress: Bool) -> KeyAction? { longPress ? entry.longAction : entry.action }
    }

    enum Outcome: Equatable {
        case none
        /// Releasing now runs the long action.
        case armed(Int)
        case cancelled(Int)
        case interrupted
        case run(Press, longPress: Bool)
    }

    private(set) var press: Press?
    private var armed = false

    mutating func cancel() {
        press = nil
        armed = false
    }

    mutating func elapsed(now: TimeInterval) -> Outcome {
        guard let press, now.isFinite else { return .none }
        if now >= press.started + press.timing.cancel {
            cancel()
            return .cancelled(press.key)
        }
        guard now >= press.started + press.timing.long else { return .none }
        if press.timing.actsWhileHeld {
            cancel()
            return .run(press, longPress: true)
        }
        guard !armed else { return .none }
        armed = true
        return .armed(press.key)
    }

    /// `held` holds the keys accepted by the current frame, `physical` all keys that are down.
    mutating func input(down: Set<Int>, held: Set<Int>, physical: Set<Int>, entries: [Entry?],
                        commonTiming: Bool, settings: LongPressSettings = LongPressSettings(),
                        generation: UInt64, outputs: OBSKeys.Targets, now: TimeInterval) -> Outcome {
        if let press {
            guard now.isFinite, now > press.started, down.isEmpty, physical.isSubset(of: [press.key]),
                  entries.indices.contains(press.key), entries[press.key] == press.entry else {
                cancel()
                return .interrupted
            }
            guard physical.isEmpty else { return elapsed(now: now) }
            cancel()
            if now >= press.started + press.timing.cancel { return .cancelled(press.key) }
            return .run(press, longPress: now >= press.started + press.timing.long)
        }

        guard now.isFinite, down.count == 1, held == down, let key = down.first,
              entries.indices.contains(key), let entry = entries[key], entry.kind == .regular else { return .none }
        let new = Press(key: key, entry: entry, started: now,
                        timing: .custom(entry, common: commonTiming, settings: settings),
                        generation: generation, outputs: outputs)
        if entry.longAction != nil {
            guard physical == down else { return .none }
            press = new
            return .none
        }
        switch entry.action {
        case .ha?, .preset?:
            return .run(new, longPress: false)
        case .obs?:
            return entry.integratedOBS == nil && physical == down ? .run(new, longPress: false) : .none
        case .local?, .quota?:
            return physical == down ? .run(new, longPress: false) : .none
        case .discord?, .folder?, .previousPage?, .nextPage?, nil:
            return .none
        }
    }
}

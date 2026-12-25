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

    /// The apps that the key's shortcuts may go to, as found at key-down. Nil if there was none to accept.
    struct Shortcuts: Equatable {
        var tap: ShortcutSnapshot?
        var long: ShortcutSnapshot?

        func recipient(longPress: Bool) -> ShortcutSnapshot? { longPress ? long : tap }
    }

    /// A list as it was at key-down, together with what its shortcuts may go to. Good for one run.
    struct Multi: Equatable {
        let list: MultiAction
        let local: MultiLocal
        let captured: MultiCapture

        /// Each key-down gets a `MultiLocal` of its own, whose identity stands for what was captured.
        static func == (first: Multi, second: Multi) -> Bool {
            first.list == second.list && first.local === second.local
        }
    }

    /// The lists of both gestures. Nil if there was none to accept.
    struct Multis: Equatable {
        var tap: Multi?
        var long: Multi?

        func list(longPress: Bool) -> Multi? { longPress ? long : tap }
    }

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
        var shortcuts = Shortcuts()
        var multis = Multis()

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
    /// `shortcuts` and `multis` matter only for a new press. One in progress keeps those of its own key-down.
    mutating func input(down: Set<Int>, held: Set<Int>, physical: Set<Int>, entries: [Entry?],
                        commonTiming: Bool, settings: LongPressSettings = LongPressSettings(),
                        generation: UInt64, outputs: OBSKeys.Targets, shortcuts: Shortcuts = Shortcuts(),
                        multis: Multis = Multis(), now: TimeInterval) -> Outcome {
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
                        generation: generation, outputs: outputs, shortcuts: shortcuts, multis: multis)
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
        case .local?, .quota?, .multi?:
            return physical == down ? .run(new, longPress: false) : .none
        case .discord?, .folder?, .previousPage?, .nextPage?, nil:
            return .none
        }
    }
}

/// Takes the lists of a key at key-down, so that a later edit or app change cannot alter what it runs.
@MainActor
struct MultiKeys {
    private let console: @MainActor () -> ConsoleSession
    private let prepare: @MainActor (MultiAction, TimeInterval) -> HAKeys.Multi

    init(focus: ShortcutFocus) {
        self.init(console: { ConsoleSession.current() }, prepare: { list, pressed in
            let local = MultiLocal(focus: focus)
            return HAKeys.Multi(list: list, local: local, captured: local.capture(list, pressed: pressed))
        })
    }

    /// For tests.
    init(console: @escaping @MainActor () -> ConsoleSession,
         prepare: @escaping @MainActor (MultiAction, TimeInterval) -> HAKeys.Multi) {
        self.console = console
        self.prepare = prepare
    }

    /// Looks at the Mac only for a single key with a list, and only while both the screen and the
    /// console are unlocked. `pressed` is the hardware time of the key-down.
    func lists(down: Set<Int>, physical: Set<Int>, entries: [Entry?], screen: ConsoleSession, board: Board,
               pressed: TimeInterval) -> HAKeys.Multis {
        guard screen == .unlocked, down.count == 1, physical == down, let key = down.first,
              entries.indices.contains(key), let entry = entries[key], entry.kind == .regular
        else { return HAKeys.Multis() }
        let tap = list(entry.action, board: board), long = list(entry.longAction, board: board)
        guard tap != nil || long != nil, console() == .unlocked else { return HAKeys.Multis() }
        return HAKeys.Multis(tap: tap.map { prepare($0, pressed) }, long: long.map { prepare($0, pressed) })
    }

    private func list(_ action: KeyAction?, board: Board) -> MultiAction? {
        guard case .multi(let id)? = action, let list = board.multi(id), list.isValid else { return nil }
        return list
    }
}

/// Finds the recipients of a key's shortcuts at key-down and sends the chosen one to the same app later.
/// Each call sends at most once and never falls back to another app.
@MainActor
struct ShortcutKeys {
    enum Outcome: Equatable {
        case sent
        /// With the reason to show.
        case failed(String)
        /// Not allowed on this screen, so nothing was asked.
        case ignored
    }

    private let console: @MainActor () -> ConsoleSession
    private let capture: @MainActor (ShortcutBinding) -> ShortcutSnapshot?
    private let send: @MainActor (ShortcutBinding, ShortcutSnapshot?) -> String?
    private let focus: ShortcutFocus?

    /// The real `send` checks the console and the recipient again by itself.
    init(focus: ShortcutFocus) {
        self.init(console: { ConsoleSession.current() }, capture: { ShortcutDispatch().capture($0) },
                  send: { ShortcutDispatch().send($0, expecting: $1) }, focus: focus)
    }

    /// For tests. Without `focus`, neither delays nor app changes during a press are checked here.
    init(console: @escaping @MainActor () -> ConsoleSession,
         capture: @escaping @MainActor (ShortcutBinding) -> ShortcutSnapshot?,
         send: @escaping @MainActor (ShortcutBinding, ShortcutSnapshot?) -> String?,
         focus: ShortcutFocus? = nil) {
        self.console = console
        self.capture = capture
        self.send = send
        self.focus = focus
    }

    /// Looks at running apps only for a single key with a shortcut, and only while both the screen
    /// and the console are unlocked. `pressed` is the hardware time of the key-down. With `focus`,
    /// a missing or old one finds nothing.
    func recipients(down: Set<Int>, physical: Set<Int>, entries: [Entry?], screen: ConsoleSession,
                    pressed: TimeInterval? = nil) -> HAKeys.Shortcuts {
        guard screen == .unlocked, down.count == 1, physical == down, let key = down.first,
              entries.indices.contains(key), let entry = entries[key], entry.kind == .regular
        else { return HAKeys.Shortcuts() }
        let tap = binding(entry.action), long = binding(entry.longAction)
        guard tap != nil || long != nil, console() == .unlocked else { return HAKeys.Shortcuts() }
        return HAKeys.Shortcuts(tap: tap.flatMap { find($0, pressed: pressed) },
                                long: long.flatMap { find($0, pressed: pressed) })
    }

    /// Without a recipient from the key-down this always fails.
    func run(_ binding: ShortcutBinding, for press: HAKeys.Press, longPress: Bool, screen: ConsoleSession) -> Outcome {
        guard screen == .unlocked, binding.isValid else { return .ignored }
        let recipient = press.shortcuts.recipient(longPress: longPress)
        if let focus, let recipient, binding.target == .current,
           !focus.isUnchanged(recipient, since: press.started) {
            return .failed(ShortcutFailure.changed.rawValue)
        }
        guard let reason = send(binding, recipient) else { return .sent }
        return .failed(reason)
    }

    /// Checks the delay for each binding, because finding the app of an earlier one can take a moment.
    /// Changes of the front app matter only to a shortcut for the current app.
    private func find(_ binding: ShortcutBinding, pressed: TimeInterval?) -> ShortcutSnapshot? {
        guard let focus else { return capture(binding) }
        guard let pressed, focus.isTimely(pressed), let app = capture(binding) else { return nil }
        guard binding.target == .current else { return app }
        focus.observe(app)
        return focus.isUnchanged(app, since: pressed) ? app : nil
    }

    private func binding(_ action: KeyAction?) -> ShortcutBinding? {
        guard case .local(.shortcut(let binding))? = action, binding.isValid else { return nil }
        return binding
    }
}

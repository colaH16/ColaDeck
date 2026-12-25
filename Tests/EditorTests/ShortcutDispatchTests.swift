import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Feeds synthetic key reports through the same decisions as the device. Apps are only made-up snapshots,
/// and nothing is ever posted.
@MainActor
private final class ShortcutRig {
    static let editor = ShortcutSnapshot(pid: 101, launched: Date(timeIntervalSince1970: 1))
    static let browser = ShortcutSnapshot(pid: 102, launched: Date(timeIntervalSince1970: 2))
    static let player = ShortcutSnapshot(pid: 103, launched: Date(timeIntervalSince1970: 3))
    static let refusal = "받는 앱이 바뀌었습니다."

    struct Attempt: Equatable {
        let binding: ShortcutBinding
        let recipient: ShortcutSnapshot?
    }

    /// The app that `.current` finds.
    var front: ShortcutSnapshot? = ShortcutRig.editor
    /// The app that `.application` finds. Nil while it is not running.
    var designated: ShortcutSnapshot? = ShortcutRig.player
    var console = ConsoleSession.unlocked
    var screen = ConsoleSession.unlocked

    private(set) var consoleReads = 0
    private(set) var captures: [ShortcutBinding] = []
    private(set) var attempts: [Attempt] = []
    private(set) var posted: [ShortcutBinding] = []
    private(set) var outcomes: [ShortcutKeys.Outcome] = []
    /// Chosen actions of any other kind.
    private(set) var others: [KeyAction] = []
    private(set) var decisions: [HAKeys.Outcome] = []

    private let entries: [Entry?]
    private let settings: LongPressSettings
    private var keys = HAKeys()
    private var held: Set<Int> = []

    init(_ entries: [Entry?], settings: LongPressSettings = LongPressSettings(recognition: 70, cancellation: 200)) {
        self.entries = entries
        self.settings = settings
    }

    private var shortcuts: ShortcutKeys {
        ShortcutKeys(console: {
            self.consoleReads += 1
            return self.console
        }, capture: { binding in
            self.captures.append(binding)
            return self.find(binding)
        }, send: { binding, recipient in
            self.attempts.append(Attempt(binding: binding, recipient: recipient))
            guard self.console == .unlocked, let recipient, recipient == self.find(binding) else { return Self.refusal }
            self.posted.append(binding)
            return nil
        })
    }

    private func find(_ binding: ShortcutBinding) -> ShortcutSnapshot? {
        switch binding.target {
        case .current: front
        case .application: designated
        }
    }

    func report(_ state: Set<Int>, at time: TimeInterval) {
        let down = state.subtracting(held)
        held = state
        var recipients = HAKeys.Shortcuts()
        if keys.press == nil {
            recipients = shortcuts.recipients(down: down, physical: state, entries: entries, screen: screen)
        }
        handle(keys.input(down: down, held: state, physical: state, entries: entries, commonTiming: true,
                          settings: settings, generation: 1, outputs: OBSKeys.Targets(), shortcuts: recipients,
                          now: time))
    }

    func timer(at time: TimeInterval) { handle(keys.elapsed(now: time)) }

    /// The controller drops a press in progress whenever the session changes.
    func change(to session: ConsoleSession) {
        keys.cancel()
        screen = session
        console = session
    }

    private func handle(_ outcome: HAKeys.Outcome) {
        if outcome != .none { decisions.append(outcome) }
        guard case .run(let press, let longPress) = outcome,
              let action = press.action(longPress: longPress) else { return }
        if case .local(.shortcut(let binding)) = action {
            outcomes.append(shortcuts.run(binding, for: press, longPress: longPress, screen: screen))
        } else {
            others.append(action)
        }
    }
}

/// Fails the test on any use.
@MainActor
private struct UntouchedSystem: LocalSystem {
    func resolve(_ path: String, as kind: LocalPath.Kind) -> URL? { unexpected(nil) }
    func handler(for file: URL) -> LocalHandler? { unexpected(nil) }
    func finder() -> URL? { unexpected(nil) }
    func browser() -> URL? { unexpected(nil) }
    func launch(_ app: URL, onFailure: @escaping @MainActor () -> Void) { unexpected(()) }
    func open(_ item: URL, with app: URL, onFailure: @escaping @MainActor () -> Void) { unexpected(()) }
    var canPostEvents: Bool { unexpected(true) }
    func post(_ key: MediaKey) -> Bool { unexpected(true) }
    func output() -> (any LocalOutput)? { unexpected(nil) }

    private func unexpected<Value>(_ value: Value) -> Value {
        Issue.record("A shortcut must not reach the local system")
        return value
    }
}

@MainActor
struct ShortcutDispatchTests {
    private let current = ShortcutBinding(chord: ShortcutChord(keyCode: 40, modifiers: .command))
    private let app = ShortcutBinding(chord: ShortcutChord(keyCode: 96, modifiers: []),
                                      target: .application(bundleID: "test.player", path: "/Demo/Player.app"))
    private let play = KeyAction.local(.media(.playPause))

    private func entry(_ tap: KeyAction?, long: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: Tile(title: "키", symbol: "star", colorIndex: 0), visible: true)
        entry.action = tap
        entry.longAction = long
        return entry
    }

    private func key(_ binding: ShortcutBinding) -> KeyAction { .local(.shortcut(binding)) }

    // MARK: Gestures

    @Test func tapSendsOncePerPress() {
        for binding in [current, app] {
            let rig = ShortcutRig([entry(key(binding))])
            rig.report([0], at: 10)
            #expect(rig.posted == [binding] && rig.outcomes == [.sent])
            for time in [10.2, 11, 15] {
                rig.report([0], at: time)
                rig.timer(at: time)
            }
            rig.report([], at: 16)
            #expect(rig.attempts.count == 1, "Holding must not repeat")
            rig.report([0], at: 17)
            rig.report([], at: 17.1)
            #expect(rig.posted == [binding, binding] && rig.captures == [binding, binding])
        }
    }

    @Test func eachGestureUsesItsOwnRecipient() {
        let cases: [(TimeInterval, ShortcutBinding, ShortcutSnapshot)] = [
            (10.2, current, ShortcutRig.editor), (11, app, ShortcutRig.player)
        ]
        for (end, binding, recipient) in cases {
            let rig = ShortcutRig([entry(key(current), long: key(app))])
            rig.report([0], at: 10)
            #expect(rig.captures == [current, app] && rig.attempts.isEmpty)
            rig.report([], at: end)
            rig.timer(at: end + 1)
            rig.report([], at: end + 2)
            #expect(rig.attempts == [.init(binding: binding, recipient: recipient)])
            #expect(rig.posted == [binding])
            #expect(rig.captures.count == 2, "Recipients are found only at key-down")
        }
    }

    @Test func otherActionsOnTheSameKeyStayUntouched() {
        let others: [KeyAction] = [play, .ha(HABinding(serverID: UUID(), entityID: "light.room")), .nextPage]
        for other in others {
            let long = ShortcutRig([entry(other, long: key(current))])
            long.report([0], at: 10)
            long.report([], at: 10.2)
            #expect(long.others == [other] && long.attempts.isEmpty)
            long.report([0], at: 20)
            long.report([], at: 21)
            #expect(long.others == [other] && long.posted == [current])

            let tap = ShortcutRig([entry(key(current), long: other)])
            tap.report([0], at: 10)
            tap.report([], at: 11)
            #expect(tap.others == [other] && tap.attempts.isEmpty)
            tap.report([0], at: 20)
            tap.report([], at: 20.2)
            #expect(tap.others == [other] && tap.posted == [current])
        }
    }

    @Test func longOnlyKeyIgnoresAShortRelease() {
        let rig = ShortcutRig([entry(nil, long: key(current))])
        rig.report([0], at: 10)
        rig.report([], at: 10.2)
        #expect(rig.attempts.isEmpty)
        rig.report([0], at: 20)
        rig.report([], at: 21)
        #expect(rig.posted == [current])
    }

    @Test func timerSendsOnceWhileHeld() {
        let rig = ShortcutRig([entry(play, long: key(current))],
                              settings: LongPressSettings(recognition: 70, cancellation: 200,
                                                          cancellationEnabled: false))
        rig.report([0], at: 10)
        rig.timer(at: 10.5)
        #expect(rig.attempts.isEmpty)
        rig.timer(at: 10.75)
        #expect(rig.posted == [current])
        rig.timer(at: 11)
        rig.report([0], at: 12)
        rig.report([], at: 13)
        #expect(rig.attempts.count == 1 && rig.others.isEmpty)
    }

    @Test func cancelledPressSendsNothing() {
        let rig = ShortcutRig([entry(key(current), long: key(app))])
        rig.report([0], at: 10)
        rig.timer(at: 10.8)
        #expect(rig.decisions == [.armed(0)] && rig.attempts.isEmpty)
        rig.timer(at: 12)
        rig.report([], at: 12.1)
        #expect(rig.decisions == [.armed(0), .cancelled(0)])
        #expect(rig.attempts.isEmpty)
    }

    @Test func chordsSendNothing() {
        let together = ShortcutRig([entry(key(current)), entry(key(app))])
        together.report([0, 1], at: 10)
        together.report([], at: 10.1)
        #expect(together.captures.isEmpty && together.attempts.isEmpty)

        let interrupted = ShortcutRig([entry(key(current), long: key(app)), entry(key(app))])
        interrupted.report([0], at: 10)
        interrupted.report([0, 1], at: 10.1)
        interrupted.report([], at: 11)
        #expect(interrupted.decisions == [.interrupted])
        #expect(interrupted.captures.count == 2 && interrupted.attempts.isEmpty)
    }

    // MARK: Recipients

    @Test func anotherFrontAppNeverReceivesTheShortcut() {
        let rig = ShortcutRig([entry(key(current), long: key(current))])
        for (start, end) in [(10, 10.2), (15, 16)] as [(TimeInterval, TimeInterval)] {
            rig.front = ShortcutRig.editor
            rig.report([0], at: start)
            rig.front = ShortcutRig.browser
            rig.report([], at: end)
            #expect(rig.attempts.last?.recipient == ShortcutRig.editor)
            #expect(rig.outcomes.last == .failed(ShortcutRig.refusal))
        }
        #expect(rig.attempts.count == 2, "A failure is not retried")
        #expect(rig.posted.isEmpty)
        // The next press starts over with the app that is in front now.
        rig.report([0], at: 20)
        rig.report([], at: 20.2)
        #expect(rig.attempts.last?.recipient == ShortcutRig.browser && rig.posted == [current])
    }

    @Test func designatedAppDoesNotDependOnTheFrontApp() {
        let rig = ShortcutRig([entry(nil, long: key(app))])
        rig.report([0], at: 10)
        rig.front = nil
        rig.report([], at: 11)
        #expect(rig.posted == [app])
        #expect(rig.attempts.map(\.recipient) == [ShortcutRig.player])
    }

    @Test func missingRecipientStaysMissingForThePress() {
        for binding in [current, app] {
            let rig = ShortcutRig([entry(nil, long: key(binding))])
            rig.front = nil
            rig.designated = nil
            rig.report([0], at: 10)
            // An app that starts during the press was not there at key-down.
            rig.front = ShortcutRig.editor
            rig.designated = ShortcutRig.player
            rig.report([], at: 11)
            #expect(rig.attempts == [.init(binding: binding, recipient: nil)])
            #expect(rig.outcomes == [.failed(ShortcutRig.refusal)] && rig.posted.isEmpty)
        }
    }

    @Test func otherKeysNeverLookForApps() {
        let rig = ShortcutRig([entry(play), entry(play, long: .nextPage), nil])
        for index in 0...3 {
            let time = 10 * Double(index + 1)
            rig.report([index], at: time)
            rig.report([], at: time + 0.2)
        }
        #expect(rig.consoleReads == 0 && rig.captures.isEmpty)
        #expect(rig.others == [play, play])
    }

    // MARK: Lock

    @Test(arguments: [ConsoleSession.locked, .unknown])
    func blockedScreenNeitherLooksNorSends(_ session: ConsoleSession) {
        let rig = ShortcutRig([entry(key(current)), entry(key(current), long: key(app))])
        rig.change(to: session)
        rig.report([0], at: 10)
        rig.report([], at: 10.1)
        rig.report([1], at: 20)
        rig.report([], at: 21)
        #expect(rig.captures.isEmpty && rig.attempts.isEmpty)
        #expect(rig.outcomes == [.ignored, .ignored])
    }

    @Test(arguments: [ConsoleSession.locked, .unknown])
    func consoleCountsEvenIfTheScreenIsLate(_ session: ConsoleSession) {
        let rig = ShortcutRig([entry(nil, long: key(current))])
        rig.console = session
        rig.report([0], at: 10)
        #expect(rig.captures.isEmpty)
        rig.console = .unlocked
        rig.report([], at: 11)
        #expect(rig.attempts == [.init(binding: current, recipient: nil)] && rig.posted.isEmpty)
    }

    @Test(arguments: [ConsoleSession.locked, .unknown])
    func lockingDuringAPressDropsIt(_ session: ConsoleSession) {
        let rig = ShortcutRig([entry(key(current), long: key(app))])
        rig.report([0], at: 10)
        rig.change(to: session)
        rig.timer(at: 10.8)
        rig.change(to: .unlocked)
        rig.report([], at: 11)
        #expect(rig.decisions.isEmpty && rig.attempts.isEmpty)
    }

    // MARK: Boundaries

    @Test func pressKeepsTheRecipientsOfItsKeyDown() {
        let entry = entry(key(current), long: key(app))
        let plain = HAKeys.Press(key: 0, entry: entry, started: 10, timing: .common, generation: 1,
                                 outputs: OBSKeys.Targets())
        #expect(plain.shortcuts == HAKeys.Shortcuts())

        var keys = HAKeys()
        let found = HAKeys.Shortcuts(tap: ShortcutRig.editor, long: ShortcutRig.player)
        let later = HAKeys.Shortcuts(tap: ShortcutRig.browser, long: ShortcutRig.browser)
        let down = keys.input(down: [0], held: [0], physical: [0], entries: [entry], commonTiming: true,
                              generation: 1, outputs: OBSKeys.Targets(), shortcuts: found, now: 10)
        #expect(down == .none && keys.press?.shortcuts == found && keys.press != plain)
        let up = keys.input(down: [], held: [], physical: [], entries: [entry], commonTiming: true,
                            generation: 1, outputs: OBSKeys.Targets(), shortcuts: later, now: 10.1)
        guard case .run(let press, longPress: false) = up else {
            Issue.record("Expected a tap")
            return
        }
        #expect(press.shortcuts == found)
        #expect(press.shortcuts.recipient(longPress: false) == ShortcutRig.editor)
        #expect(press.shortcuts.recipient(longPress: true) == ShortcutRig.player)
    }

    @Test func localPathWithoutAKeyDownFailsClosed() {
        for binding in [current, app] {
            let action = LocalAction.shortcut(binding)
            let executor = LocalExecutor(session: { .unlocked }, system: UntouchedSystem())
            let dispatch = LocalDispatch { executor.perform($0, onFailure: $1) }
            #expect(!executor.perform(action))
            #expect(dispatch.run(action, screen: .unlocked) == .failed)
            #expect(LocalPath.state(of: action) == .usable)
        }
    }
}

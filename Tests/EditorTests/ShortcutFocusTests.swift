import AppKit
import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Records what would be posted. Nothing reaches macOS.
@MainActor
private final class RecordingSystem: ShortcutSystem {
    let canPostEvents = true
    let hasSecureInput = false
    var front: ShortcutSnapshot?
    var running: [ShortcutRunningApp] = []
    private(set) var lookups = 0
    private(set) var posts: [pid_t] = []

    func frontmost() -> ShortcutSnapshot? {
        lookups += 1
        return front
    }

    func apps(bundleID: String) -> [ShortcutRunningApp] {
        lookups += 1
        return running
    }

    func realPath(_ path: String) -> String? { nil }

    func prepare(_ strokes: [ShortcutStroke]) -> ((pid_t) -> Void)? {
        return { self.posts.append($0) }
    }
}

/// Key reports, the clock and app changes are all synthetic, with a notification center of its own.
@MainActor
private final class FocusRig {
    static let editor = ShortcutSnapshot(pid: 101, launched: Date(timeIntervalSince1970: 1))
    static let browser = ShortcutSnapshot(pid: 102, launched: Date(timeIntervalSince1970: 2))
    static let player = ShortcutSnapshot(pid: 103, launched: Date(timeIntervalSince1970: 3))

    let system = RecordingSystem()
    var now: TimeInterval = 1
    private(set) var outcomes: [ShortcutKeys.Outcome] = []
    private let center = NotificationCenter()
    private let entries: [Entry?]
    private var keys = HAKeys()

    private(set) lazy var focus = ShortcutFocus(
        center: center, clock: { self.now }, front: { self.system.front },
        identify: { $0.userInfo?["app"] as? ShortcutSnapshot }
    )
    private(set) lazy var shortcuts = ShortcutKeys(
        console: { .unlocked }, capture: { self.dispatch.capture($0) },
        send: { self.dispatch.send($0, expecting: $1) }, focus: focus
    )
    private var dispatch: ShortcutDispatch { ShortcutDispatch(session: { .unlocked }, system: system) }

    init(tap: ShortcutBinding? = nil, long: ShortcutBinding? = nil, watching: Bool = true) {
        var entry = Entry(tile: Tile(title: "키", symbol: "star", colorIndex: 0), visible: true)
        entry.action = tap.map { .local(.shortcut($0)) }
        entry.longAction = long.map { .local(.shortcut($0)) }
        entries = [entry]
        system.front = Self.editor
        system.running = [ShortcutRunningApp(bundleID: "test.player", path: "/Demo/Player.app", snapshot: Self.player)]
        if watching { focus.start() }
    }

    func notify(_ app: ShortcutSnapshot, at time: TimeInterval) {
        now = time
        center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil, userInfo: ["app": app])
    }

    func activate(_ app: ShortcutSnapshot, at time: TimeInterval) {
        system.front = app
        notify(app, at: time)
    }

    func press(at time: TimeInterval, delay: TimeInterval = 0.01) {
        now = time + delay
        let recipients = shortcuts.recipients(down: [0], physical: [0], entries: entries, screen: .unlocked,
                                              pressed: time)
        input([0], recipients, at: time)
    }

    func release(at time: TimeInterval) {
        now = time + 0.01
        input([], HAKeys.Shortcuts(), at: time)
    }

    func recipientsWithoutTime() -> HAKeys.Shortcuts {
        shortcuts.recipients(down: [0], physical: [0], entries: entries, screen: .unlocked)
    }

    private func input(_ down: Set<Int>, _ recipients: HAKeys.Shortcuts, at time: TimeInterval) {
        let outcome = keys.input(down: down, held: down, physical: down, entries: entries, commonTiming: true,
                                 settings: LongPressSettings(recognition: 70, cancellation: 200),
                                 generation: 1, outputs: OBSKeys.Targets(), shortcuts: recipients, now: time)
        guard case .run(let press, let longPress) = outcome,
              case .local(.shortcut(let binding))? = press.action(longPress: longPress) else { return }
        outcomes.append(shortcuts.run(binding, for: press, longPress: longPress, screen: .unlocked))
    }
}

@MainActor
struct ShortcutFocusTests {
    private let current = ShortcutBinding(chord: ShortcutChord(keyCode: 13, modifiers: .command))
    private let app = ShortcutBinding(chord: ShortcutChord(keyCode: 96, modifiers: []),
                                      target: .application(bundleID: "test.player", path: "/Demo/Player.app"))
    private let unknown = ShortcutKeys.Outcome.failed(ShortcutFailure.unknownTarget.rawValue)
    private let changed = ShortcutKeys.Outcome.failed(ShortcutFailure.changed.rawValue)

    // MARK: Delay

    @Test func promptKeyDownSends() {
        for (binding, pid) in [(current, FocusRig.editor.pid), (app, FocusRig.player.pid)] {
            let rig = FocusRig(tap: binding)
            rig.press(at: 10, delay: 0.09)
            #expect(rig.outcomes == [.sent] && rig.system.posts == [pid])
        }
    }

    @Test(arguments: [0.11, 0.3, 0.49, -0.01, TimeInterval.nan])
    func delayedOrImpossibleKeyDownFindsNoRecipient(_ delay: TimeInterval) {
        for binding in [current, app] {
            let rig = FocusRig(long: binding)
            rig.press(at: 10, delay: delay)
            #expect(rig.system.lookups == 0)
            rig.release(at: 11)
            #expect(rig.outcomes == [unknown] && rig.system.posts.isEmpty)
        }
    }

    @Test func missingTimeFindsNoRecipient() {
        let rig = FocusRig(tap: current, long: app)
        #expect(rig.recipientsWithoutTime() == HAKeys.Shortcuts())
        #expect(rig.system.lookups == 0)
    }

    // MARK: Changes around the key-down

    @Test func changeBeforeTheKeyDownIsFine() {
        let rig = FocusRig(tap: current)
        rig.activate(FocusRig.browser, at: 9.9)
        rig.press(at: 10)
        #expect(rig.outcomes == [.sent] && rig.system.posts == [FocusRig.browser.pid])
    }

    @Test func changeBetweenTheKeyDownAndItsHandlingSendsNothing() {
        let rig = FocusRig(tap: current)
        rig.activate(FocusRig.browser, at: 10.02)
        rig.press(at: 10, delay: 0.05)
        #expect(rig.outcomes == [unknown] && rig.system.posts.isEmpty)
    }

    @Test func queuedNotificationSendsNothingButDoesNotBlockLaterPresses() {
        let rig = FocusRig(tap: current)
        rig.system.front = FocusRig.browser
        rig.press(at: 10, delay: 0.05)
        #expect(rig.outcomes == [unknown] && rig.system.posts.isEmpty)
        rig.release(at: 10.2)
        // Also if the notification never came.
        rig.press(at: 11)
        #expect(rig.outcomes == [unknown, .sent])
        rig.release(at: 11.2)
        rig.notify(FocusRig.browser, at: 12)
        rig.press(at: 13)
        #expect(rig.outcomes == [unknown, .sent, .sent])
        #expect(rig.system.posts == [FocusRig.browser.pid, FocusRig.browser.pid])
    }

    // MARK: Changes during a hold

    @Test func undisturbedHoldSends() {
        let rig = FocusRig(long: current)
        rig.press(at: 10)
        rig.release(at: 11)
        #expect(rig.outcomes == [.sent] && rig.system.posts == [FocusRig.editor.pid])
    }

    @Test func leavingAndReturningDuringAHoldSendsNothing() {
        let rig = FocusRig(long: current)
        rig.press(at: 10)
        rig.activate(FocusRig.browser, at: 10.3)
        rig.activate(FocusRig.editor, at: 10.6)
        rig.release(at: 11)
        #expect(rig.outcomes == [changed] && rig.system.posts.isEmpty)
        // Only that press is affected.
        rig.press(at: 12)
        rig.release(at: 13)
        #expect(rig.outcomes == [changed, .sent] && rig.system.posts == [FocusRig.editor.pid])
    }

    @Test func queuedChangeDuringAHoldSendsNothing() {
        let rig = FocusRig(long: current)
        rig.press(at: 10)
        rig.system.front = FocusRig.browser
        rig.release(at: 11)
        #expect(rig.outcomes == [changed] && rig.system.posts.isEmpty)
    }

    @Test func chosenAppIgnoresUnrelatedChanges() {
        let rig = FocusRig(long: app)
        rig.activate(FocusRig.browser, at: 10.02)
        rig.press(at: 10, delay: 0.05)
        rig.activate(FocusRig.editor, at: 10.3)
        rig.activate(FocusRig.browser, at: 10.6)
        rig.release(at: 11)
        #expect(rig.outcomes == [.sent] && rig.system.posts == [FocusRig.player.pid])
    }

    // MARK: Lifecycle

    @Test func currentAppNeedsAWatch() {
        let rig = FocusRig(tap: current, watching: false)
        rig.press(at: 10)
        #expect(rig.outcomes == [unknown] && rig.system.posts.isEmpty)

        let chosen = FocusRig(tap: app, watching: false)
        chosen.press(at: 10)
        #expect(chosen.outcomes == [.sent])
    }

    @Test func stoppingEndsTheWatchAndRestartingBeginsAnew() {
        let rig = FocusRig(long: current)
        rig.press(at: 10)
        rig.focus.stop()
        rig.focus.stop()
        rig.notify(FocusRig.editor, at: 10.5)
        #expect(!rig.focus.isUnchanged(FocusRig.editor, since: 10.8))
        // A press from before the restart stays refused.
        rig.now = 10.6
        rig.focus.start()
        rig.release(at: 11)
        #expect(rig.outcomes == [changed])
        rig.press(at: 12)
        // Starting again while watching must not forget or restart anything.
        rig.focus.start()
        rig.release(at: 13)
        #expect(rig.outcomes == [changed, .sent] && rig.system.posts == [FocusRig.editor.pid])
    }
}

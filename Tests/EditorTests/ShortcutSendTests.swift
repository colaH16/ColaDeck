import CoreGraphics
import DeckCore
import Foundation
import Testing
@testable import ColaDeck

@MainActor
private final class FakeShortcutSystem: ShortcutSystem {
    struct Post: Equatable {
        let pid: pid_t
        let strokes: [ShortcutStroke]
    }

    var canPostEvents = true
    var hasSecureInput = false
    var front: ShortcutSnapshot?
    var running: [ShortcutRunningApp] = []
    var realPaths: [String: String] = [:]
    var builds = true
    /// Runs during a target lookup, the way the system can change in between.
    var onLookup: () -> Void = {}
    private(set) var lookups = 0
    private(set) var posts: [Post] = []

    func frontmost() -> ShortcutSnapshot? {
        lookups += 1
        onLookup()
        return front
    }

    /// Returns everything, so the dispatch has to filter by itself.
    func apps(bundleID: String) -> [ShortcutRunningApp] {
        lookups += 1
        onLookup()
        return running
    }

    func realPath(_ path: String) -> String? { realPaths[path] }

    func prepare(_ strokes: [ShortcutStroke]) -> ((pid_t) -> Void)? {
        guard builds else { return nil }
        return { self.posts.append(Post(pid: $0, strokes: strokes)) }
    }
}

// Fakes only: no event, app, permission prompt or real lock state is touched.
@MainActor
struct ShortcutSendTests {
    private let system = FakeShortcutSystem()
    private let first = ShortcutSnapshot(pid: 100, launched: Date(timeIntervalSince1970: 1_000))
    private let second = ShortcutSnapshot(pid: 200, launched: Date(timeIntervalSince1970: 2_000))
    private let chord = ShortcutChord(keyCode: 40, modifiers: [.command, .shift])

    private var current: ShortcutBinding { ShortcutBinding(chord: chord) }
    private var chosen: ShortcutBinding {
        ShortcutBinding(chord: chord, target: .application(bundleID: "test.demo", path: "/Apps/Demo.app"))
    }

    private func dispatch(_ session: ConsoleSession = .unlocked) -> ShortcutDispatch {
        ShortcutDispatch(session: { session }, system: system)
    }

    private func app(_ snapshot: ShortcutSnapshot?, id: String? = "test.demo",
                     path: String? = "/Apps/Demo.app") -> ShortcutRunningApp {
        ShortcutRunningApp(bundleID: id, path: path, snapshot: snapshot)
    }

    private func expectRefusal(_ reason: ShortcutFailure, _ binding: ShortcutBinding,
                               expecting: ShortcutSnapshot?, session: ConsoleSession = .unlocked,
                               sourceLocation: SourceLocation = #_sourceLocation) {
        let notice = dispatch(session).send(binding, expecting: expecting)
        #expect(notice == reason.rawValue, sourceLocation: sourceLocation)
        #expect(system.posts.isEmpty, sourceLocation: sourceLocation)
    }

    // MARK: Sending

    @Test func sendsOnePairToTheFrontmostApp() throws {
        system.front = first
        let target = try #require(dispatch().capture(current))
        #expect(target == first)
        #expect(system.posts.isEmpty)
        #expect(dispatch().send(current, expecting: target) == nil)
        let flags: CGEventFlags = [.maskCommand, .maskShift]
        #expect(system.posts == [.init(pid: 100, strokes: [
            ShortcutStroke(keyCode: 40, isDown: true, flags: flags),
            ShortcutStroke(keyCode: 40, isDown: false, flags: flags)
        ])])
    }

    @Test func sendsToTheChosenAppInTheBackground() throws {
        system.front = second
        system.running = [app(first)]
        let target = try #require(dispatch().capture(chosen))
        #expect(target == first)
        #expect(dispatch().send(chosen, expecting: target) == nil)
        #expect(system.posts.map(\.pid) == [100])
    }

    // MARK: Flags

    /// Raw values as macOS defines them, for every combination.
    @Test func modifiersBecomeFlagsOnTheKeyItself() {
        let masks: [(ShortcutModifiers, UInt64)] = [
            (.command, 0x10_0000), (.option, 0x8_0000), (.control, 0x4_0000), (.shift, 0x2_0000)
        ]
        for bits in UInt8(0)..<16 {
            let modifiers = ShortcutModifiers(rawValue: bits)
            let expected = masks.filter { modifiers.contains($0.0) }.reduce(UInt64(0)) { $0 | $1.1 }
            let pair = ShortcutStroke.pair(for: ShortcutChord(keyCode: 0, modifiers: modifiers))
            #expect(pair.map(\.isDown) == [true, false])
            #expect(pair.map(\.keyCode) == [0, 0])
            #expect(pair.map(\.flags.rawValue) == [expected, expected])
        }
    }

    @Test func specialKeysCarryTheirHardwareFlags() {
        let fn: UInt64 = 0x80_0000
        let pad: UInt64 = 0x20_0000
        // A, Space, F5, F20, Home, Forward Delete, Left, keypad 0, keypad Enter, JIS kana.
        let cases: [(UInt16, UInt64)] = [
            (0, 0), (49, 0), (96, fn), (90, fn), (115, fn), (117, fn), (123, fn | pad), (82, pad), (76, pad), (104, 0)
        ]
        let bases: [(ShortcutModifiers, UInt64)] = [([], 0), (.command, 0x10_0000)]
        for (code, extra) in cases {
            for (modifiers, base) in bases {
                let pair = ShortcutStroke.pair(for: ShortcutChord(keyCode: code, modifiers: modifiers))
                #expect(pair.map(\.flags.rawValue) == [base | extra, base | extra], "key \(code)")
            }
        }
    }

    @Test func keypadFlagMatchesTheKeyNames() {
        let arrows: Set<UInt16> = [123, 124, 125, 126]
        for code in ShortcutChord.keys {
            let isKeypad = ShortcutChord.name(for: code)?.hasPrefix("키패드") == true
            let pair = ShortcutStroke.pair(for: ShortcutChord(keyCode: code, modifiers: []))
            #expect(pair.allSatisfy {
                $0.flags.contains(.maskNumericPad) == (isKeypad || arrows.contains(code))
            }, "key \(code)")
        }
    }

    // MARK: Gates

    @Test(arguments: [ConsoleSession.locked, .unknown])
    func refusesUnlessUnlocked(_ session: ConsoleSession) {
        system.front = first
        system.running = [app(first)]
        for binding in [current, chosen] {
            #expect(dispatch(session).capture(binding) == nil)
            expectRefusal(.locked, binding, expecting: first, session: session)
        }
        #expect(system.lookups == 0)
    }

    @Test func refusesWhenLockedDuringLookup() {
        system.front = first
        system.running = [app(first)]
        for binding in [current, chosen] {
            var session = ConsoleSession.unlocked
            system.onLookup = { session = .locked }
            let test = ShortcutDispatch(session: { session }, system: system)
            #expect(test.send(binding, expecting: first) == ShortcutFailure.locked.rawValue)
        }
        #expect(system.posts.isEmpty)
    }

    @Test func refusesWithoutPermission() {
        system.front = first
        system.canPostEvents = false
        expectRefusal(.permission, current, expecting: first)
    }

    @Test func refusesDuringSecureInput() {
        system.front = first
        system.running = [app(first)]
        system.hasSecureInput = true
        expectRefusal(.secureInput, current, expecting: first)
        expectRefusal(.secureInput, chosen, expecting: first)
        // Also if it starts while the target is looked up.
        system.hasSecureInput = false
        system.onLookup = { [system] in system.hasSecureInput = true }
        expectRefusal(.secureInput, current, expecting: first)
    }

    @Test func refusesWhenAnEventCannotBeBuilt() {
        system.front = first
        system.builds = false
        expectRefusal(.unavailable, current, expecting: first)
    }

    @Test func refusesInvalidBindings() {
        system.front = first
        system.running = [app(first)]
        let bindings = [
            // The Command key alone, then an unknown modifier bit.
            ShortcutBinding(chord: ShortcutChord(keyCode: 55, modifiers: [])),
            ShortcutBinding(chord: ShortcutChord(keyCode: 40, modifiers: ShortcutModifiers(rawValue: 16))),
            ShortcutBinding(chord: chord, target: .application(bundleID: "", path: "/Apps/Demo.app")),
            ShortcutBinding(chord: chord, target: .application(bundleID: "test.demo", path: "/bin/sh"))
        ]
        for binding in bindings {
            #expect(dispatch().capture(binding) == nil)
            expectRefusal(.unsupported, binding, expecting: first)
        }
        #expect(system.lookups == 0)
    }

    // MARK: Current app

    @Test func refusesWhenTheFrontmostAppChanged() {
        system.front = second
        expectRefusal(.changed, current, expecting: first)
        // The same process number after a restart is another process.
        system.front = ShortcutSnapshot(pid: first.pid, launched: second.launched)
        expectRefusal(.changed, current, expecting: first)
        system.front = nil
        expectRefusal(.unknownTarget, current, expecting: first)
    }

    @Test func nothingCapturedMeansNothingSent() {
        #expect(dispatch().capture(current) == nil)
        system.front = first
        system.running = [app(first)]
        expectRefusal(.unknownTarget, current, expecting: nil)
        expectRefusal(.unknownTarget, chosen, expecting: nil)
    }

    // MARK: Chosen app

    @Test func neverFallsBackToAnotherApp() {
        system.front = second
        let others = [
            app(first, id: "test.other"), app(first, id: nil), app(first, path: nil),
            app(first, path: "/Other/Demo.app"), app(first, path: "/Apps/Demo.app/Contents/Helper.app")
        ]
        for running in [[]] + others.map({ [$0] }) {
            system.running = running
            #expect(dispatch().capture(chosen) == nil)
            expectRefusal(.notRunning, chosen, expecting: nil)
            expectRefusal(.notRunning, chosen, expecting: first)
        }
    }

    @Test func refusesTwoCopiesOfTheChosenApp() {
        system.running = [app(first), app(second)]
        #expect(dispatch().capture(chosen) == nil)
        expectRefusal(.ambiguous, chosen, expecting: first)
    }

    @Test func anotherCopyElsewhereDoesNotMatter() {
        system.running = [app(second, path: "/Other/Demo.app"), app(first)]
        #expect(dispatch().capture(chosen) == first)
        #expect(dispatch().send(chosen, expecting: first) == nil)
        #expect(system.posts.map(\.pid) == [100])
    }

    @Test func refusesWhenTheChosenAppRestarted() {
        system.running = [app(second)]
        expectRefusal(.changed, chosen, expecting: first)
        system.running = [app(nil)]
        #expect(dispatch().capture(chosen) == nil)
        expectRefusal(.unknownTarget, chosen, expecting: first)
    }

    @Test func comparesRealLocations() {
        system.running = [app(first, path: "/Apps/Demo.app/")]
        #expect(dispatch().capture(chosen) == first)

        system.running = [app(first, path: "/System/Demo.app")]
        system.realPaths = ["/Apps/Demo.app": "/Real/Demo.app", "/System/Demo.app": "/Real/Demo.app"]
        #expect(dispatch().capture(chosen) == first)
        system.realPaths["/System/Demo.app"] = "/Real/Other.app"
        #expect(dispatch().capture(chosen) == nil)
        // Two unknown locations are not the same location.
        system.realPaths = [:]
        #expect(dispatch().capture(chosen) == nil)
    }
}

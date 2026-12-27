import Foundation
import XCTest
@testable import DeckCore

/// The rules a list can check by itself, without a board.
final class MultiActionTests: XCTestCase {
    private let app = LocalAction.app("/Missing-ColaDeck/Example.app")
    private let chord = ShortcutChord(keyCode: 0, modifiers: .command)
    private let pause = MultiCommand.delay(5)

    private func list(_ commands: MultiCommand..., name: String = "List") -> MultiAction {
        MultiAction(name: name, steps: commands.map { MultiStep(command: $0) })
    }

    func testDefaults() {
        let step = MultiStep(command: pause)
        XCTAssertFalse(step.continueOnFailure)
        XCTAssertNotEqual(step.id, MultiStep(command: pause).id)
        XCTAssertNotEqual(list(pause).id, list(pause).id)
    }

    func testStepCountAndNameLimits() {
        for count in 0...12 {
            let steps = (0..<count).map { _ in MultiStep(command: pause) }
            XCTAssertEqual(MultiAction(name: "List", steps: steps).isValid, (2...10).contains(count), "\(count)")
        }
        for (name, valid) in [("", false), (" \n", false), ("a", true), (" 회의 시작 ", true),
                              (String(repeating: "가", count: 64), true), (String(repeating: "가", count: 65), false)] {
            XCTAssertEqual(list(pause, pause, name: name).isValid, valid, name)
        }
    }

    func testStepIDsAreUnique() {
        let step = MultiStep(command: pause)
        XCTAssertFalse(MultiAction(name: "List", steps: [step, step]).isValid)
        XCTAssertTrue(MultiAction(name: "List", steps: [step, MultiStep(command: pause)]).isValid)
    }

    func testOnlyAppsCanBeWaitedFor() {
        for wait in [false, true] { XCTAssertTrue(list(.local(app, wait: wait), pause).isValid) }
        let others: [LocalAction] = [
            .file("/Missing-ColaDeck/a.txt"), .folder("/Missing-ColaDeck"), .url("https://example.com"),
            .media(.mute), .shortcut(ShortcutBinding(chord: chord)),
        ]
        for action in others {
            XCTAssertTrue(list(.local(action, wait: false), pause).isValid, "\(action)")
            XCTAssertFalse(list(.local(action, wait: true), pause).isValid, "\(action)")
        }
        XCTAssertFalse(list(.local(.app("Example.app"), wait: true), pause).isValid)
        XCTAssertFalse(list(.local(.url("file:///tmp"), wait: false), pause).isValid)
    }

    func testDelayLimits() {
        for (tenths, valid) in [(Int.min, false), (0, false), (1, true), (100, true), (101, false)] {
            XCTAssertEqual(list(.delay(tenths), pause).isValid, valid, "\(tenths)")
        }
    }

    func testHomeCommandsFitTheirEntity() {
        let server = UUID()
        for power in MultiPower.allCases {
            for id in ["light.desk", "switch.desk", "fan.desk", "climate.room"] {
                XCTAssertEqual(list(.ha(server, id, power), pause).isValid, power != .run, "\(id) \(power)")
            }
            for id in ["scene.movie", "script.movie"] {
                XCTAssertEqual(list(.ha(server, id, power), pause).isValid, power == .run, "\(id) \(power)")
            }
            for id in ["", "light", "light.", "light.all", "scene.all", "Light.desk", "light.desk,light.bed",
                       "sensor.desk", "lock.door", "light.desk "] {
                XCTAssertFalse(list(.ha(server, id, power), pause).isValid, "\(id) \(power)")
            }
        }
    }

    func testShortcutsNeedAnAppOpenedEarlierInTheSameList() {
        func steps(_ source: MultiCommand, reversed: Bool = false, chord: ShortcutChord) -> MultiAction {
            let first = MultiStep(command: source)
            let second = MultiStep(command: .shortcut(chord, openedBy: first.id))
            return MultiAction(name: "List", steps: reversed ? [second, first] : [first, second])
        }
        let open = MultiCommand.local(app, wait: true)
        XCTAssertEqual(open.openedAppPath, "/Missing-ColaDeck/Example.app")
        XCTAssertTrue(steps(open, chord: chord).isValid)
        XCTAssertFalse(steps(open, reversed: true, chord: chord).isValid)
        XCTAssertFalse(steps(open, chord: ShortcutChord(keyCode: 999, modifiers: [])).isValid)
        for other in [pause, .local(.folder("/Missing-ColaDeck"), wait: false), .discord(.mute)] {
            XCTAssertFalse(steps(other, chord: chord).isValid, "\(other)")
        }
        XCTAssertFalse(list(open, .shortcut(chord, openedBy: UUID())).isValid)

        let id = UUID()
        let itself = MultiStep(id: id, command: .shortcut(chord, openedBy: id))
        XCTAssertFalse(MultiAction(name: "List", steps: [MultiStep(command: open), itself]).isValid)
    }

    // AC-064. A quit step neither opens an app nor supplies a recipient, even for the same target.
    func testAppAndWebAppLaunchReferencesAndQuitWarnings() {
        let targets = [
            AppTarget(path: "/Demo.app", bundleID: "test.example", identity: "fixture"),
            AppTarget(path: "/Site.app", bundleID: "com.apple.Safari.WebApp.\(UUID().uuidString)",
                      identity: "web2:fixture", resolvedPath: "/Apps/Site.app", isWebApp: true)
        ]
        for target in targets {
            let quit = MultiStep(command: .local(.quit(target), wait: false))
            XCTAssertNil(quit.command.openedAppPath)
            XCTAssertTrue(list(pause, quit.command).isValid)
            XCTAssertTrue(list(pause, quit.command).sensitive)
            XCTAssertFalse(list(pause, .local(.quit(target), wait: true)).isValid)
            for wait in [false, true] {
                let open = MultiStep(command: .local(.openApp(target), wait: wait))
                let send = MultiStep(command: .shortcut(chord, openedBy: open.id))
                XCTAssertEqual(open.command.openedAppPath, target.path)
                XCTAssertFalse(list(open.command, pause).sensitive)
                XCTAssertTrue(MultiAction(name: "List", steps: [open, send, quit]).isValid)
                XCTAssertFalse(MultiAction(name: "List", steps: [send, open]).isValid)
                var replaced = open
                replaced.command = quit.command
                XCTAssertFalse(MultiAction(name: "List", steps: [replaced, send]).isValid)
            }
        }
    }

    func testNavigationIsOnlyTheLastStep() {
        for target in [MultiCommand.folder(UUID()), .page(UUID())] {
            XCTAssertTrue(list(pause, target).isValid)
            XCTAssertFalse(list(target, pause).isValid)
            XCTAssertFalse(list(pause, target, target).isValid)
        }
    }

    func testSensitiveCommands() {
        let server = UUID()
        let sensitive: [MultiCommand] = [
            .local(.shortcut(ShortcutBinding(chord: chord)), wait: false), .shortcut(chord, openedBy: UUID()),
            .ha(server, "light.desk", .off), .discord(.unmute), .discord(.undeafen),
        ] + MultiOutput.allCases.map { .obs($0) }
        for command in sensitive { XCTAssertTrue(list(pause, command).sensitive, "\(command)") }
        let plain: [MultiCommand] = [
            pause, .local(app, wait: true), .local(.media(.mute), wait: false),
            .discord(.mute), .discord(.deafen), .folder(UUID()), .page(UUID()),
        ]
        for command in plain { XCTAssertFalse(list(pause, command).sensitive, "\(command)") }
    }

    func testEveryCommandRoundTrips() throws {
        var commands: [MultiCommand] = [
            .local(app, wait: true), .local(.media(.next), wait: false), .shortcut(chord, openedBy: UUID()),
            .delay(100), .folder(UUID()), .page(UUID()),
        ]
        commands += MultiPower.allCases.map { .ha(UUID(), "light.desk", $0) }
        commands += MultiVoice.allCases.map { .discord($0) }
        commands += MultiOutput.allCases.map { .obs($0) }
        for command in commands {
            let step = MultiStep(command: command, continueOnFailure: true)
            XCTAssertEqual(try JSONDecoder().decode(MultiStep.self, from: JSONEncoder().encode(step)), step)
        }
    }
}

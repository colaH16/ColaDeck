import DeckGuardShared
import Foundation
import Testing
@testable import ColaDeck

/// A throwaway app folder that is never opened.
private final class FakeApp {
    let root = FileManager.default.temporaryDirectory
        .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let url: URL
    static let files = ["Contents/Info.plist", "Contents/MacOS/ColaDeck", "Contents/_CodeSignature/CodeResources"]

    init(name: String = "ColaDeck.app") throws {
        url = root.appending(path: name, directoryHint: .isDirectory)
        for file in Self.files {
            let item = url.appending(path: file)
            try FileManager.default.createDirectory(at: item.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data("app".utf8).write(to: item)
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var target: AppRestart.Target? { AppRestart.Target(bundle: url, identifier: DeckGuard.appID) }
}

/// Stands in for the app and its delegate. Nothing quits and no process starts.
@MainActor
private final class Rig {
    struct Refused: Error {}
    let app: FakeApp
    var target: AppRestart.Target?
    /// What happens while the app is asked to quit.
    var onQuit: @MainActor (AppRestart) -> Void = { _ in }
    var signed = true
    var launchFails = false
    private(set) var quits = 0
    private(set) var launched: [String] = []
    private(set) var failures = 0
    private(set) lazy var restart: AppRestart = AppRestart(effects: .init(
        target: { [unowned self] in self.target },
        quit: { [unowned self] in self.quits += 1; self.onQuit(self.restart) },
        launch: { [unowned self] in
            if self.launchFails { throw Refused() }
            self.launched.append($0.path)
        },
        canRestart: { [unowned self] in self.signed },
        reportFailure: { [unowned self] in self.failures += 1 }))

    init() throws {
        app = try FakeApp()
        target = app.target
        _ = restart
    }

    /// What the delegate does for an approved quit.
    func quit() {
        restart.quitApproved()
        restart.appWillTerminate()
    }
}

@MainActor
struct AppRestartTests {
    @Test func reopensOnceAfterAnApprovedQuit() throws {
        let rig = try Rig(), path = try #require(rig.target).path
        #expect(rig.quits == 0 && rig.launched.isEmpty)
        rig.onQuit = { [unowned rig] restart in
            restart.quitApproved()
            #expect(rig.launched.isEmpty)
            restart.appWillTerminate()
        }
        #expect(rig.restart.request())
        #expect(rig.quits == 1)
        #expect(rig.launched == [path])

        // Neither another click nor another notice starts a second one.
        #expect(rig.restart.request())
        rig.quit()
        #expect(rig.quits == 1 && rig.launched.count == 1 && rig.failures == 0)
    }

    @Test func anOrdinaryQuitNeverReopens() throws {
        let rig = try Rig()
        rig.quit()
        #expect(rig.launched.isEmpty)
        // Too late: this quit was not a restart.
        #expect(rig.restart.request())
        #expect(rig.quits == 0 && rig.launched.isEmpty)
    }

    @Test func aCancelledRestartIsForgotten() throws {
        let rig = try Rig()
        #expect(rig.restart.request())
        #expect(rig.quits == 1)
        rig.quit()
        #expect(rig.launched.isEmpty && rig.failures == 0)
    }

    @Test func canBeRequestedAgainAfterCancelling() throws {
        let rig = try Rig()
        #expect(rig.restart.request())
        rig.onQuit = { [unowned rig] _ in rig.quit() }
        #expect(rig.restart.request())
        #expect(rig.quits == 2 && rig.launched.count == 1)
    }

    @Test func ignoresClicksWhileQuitting() throws {
        let rig = try Rig()
        rig.onQuit = { restart in
            #expect(restart.request())
            restart.quitApproved()
            #expect(restart.request())
        }
        #expect(rig.restart.request())
        #expect(rig.quits == 1 && rig.launched.isEmpty)
        rig.quit()
        #expect(rig.launched.count == 1)
    }

    @Test func terminationWithoutApprovalDoesNotReopen() throws {
        let rig = try Rig()
        rig.onQuit = { $0.appWillTerminate() }
        #expect(rig.restart.request())
        #expect(rig.launched.isEmpty)
    }

    @Test func refusesUnsignedBeforeQuitting() throws {
        let rig = try Rig()
        rig.signed = false
        #expect(!rig.restart.request())
        #expect(rig.quits == 0)
    }

    @Test func refusesAChangedAppBeforeQuitting() throws {
        let rig = try Rig()
        try Data("update".utf8).write(to: rig.app.url.appending(path: FakeApp.files[1]))
        rig.target = rig.app.target
        #expect(rig.target != nil)
        #expect(!rig.restart.request())
        rig.target = nil
        #expect(!rig.restart.request())
        #expect(rig.quits == 0)
    }

    @Test(arguments: [true, false])
    func explainsAFailureWhileQuitting(_ changed: Bool) throws {
        let rig = try Rig()
        rig.onQuit = { [unowned rig] _ in
            if changed { rig.target = nil } else { rig.launchFails = true }
            rig.quit()
        }
        #expect(rig.restart.request())
        #expect(rig.launched.isEmpty && rig.failures == 1)
        rig.quit()
        #expect(rig.failures == 1)
    }

    // MARK: The app on disk

    @Test(arguments: FakeApp.files)
    func noticesAReplacedOrMissingFile(_ file: String) throws {
        let app = try FakeApp(), original = try #require(app.target)
        #expect(app.target == original)
        #expect(original.path.hasPrefix("/") && original.path.hasSuffix("/ColaDeck.app"))
        let item = app.url.appending(path: file)
        try Data("app".utf8).write(to: item, options: .atomic)
        #expect(app.target != nil && app.target != original)
        #expect(app.target?.marker != original.marker)
        try FileManager.default.removeItem(at: item)
        #expect(app.target == nil)
    }

    @Test func acceptsOnlyColaDeckItself() throws {
        let app = try FakeApp()
        #expect(AppRestart.Target(bundle: app.url, identifier: DeckGuard.helperID) == nil)
        #expect(AppRestart.Target(bundle: app.url, identifier: nil) == nil)
        for name in ["debug", "AppTranslocation/d/ColaDeck.app"] {
            let other = try FakeApp(name: name)
            #expect(other.target == nil, "\(name)")
        }
        let remote = try #require(URL(string: "https://example.com/ColaDeck.app"))
        #expect(AppRestart.Target(bundle: remote, identifier: DeckGuard.appID) == nil)
    }

    // MARK: The opener, which is never started here

    @Test func passesThePathOnlyAsAnArgument() throws {
        let path = "/Applications/a \"$(touch x)\"; 'b' `c`\n.app"
        let process = AppRestart.opener(path: path, marker: "stamp", parent: 123, requirement: "fixture rule")
        #expect(process.executableURL?.path == "/bin/sh")
        #expect(process.arguments == ["-c", AppRestart.script, "coladeck-restart", "123", path, "fixture rule", "stamp"])
        #expect(process.environment == ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"])
        for stream in [process.standardInput, process.standardOutput, process.standardError] {
            #expect(stream as? FileHandle === FileHandle.nullDevice)
        }
        #expect(!process.isRunning)
    }

    @Test func aRelaunchIsRecognizedAndStaysAnAppLaunch() {
        let app = "/Applications/ColaDeck.app/Contents/MacOS/ColaDeck", mark = AppRestart.relaunchArgument
        #expect(mark == "--coladeck-relaunched")
        for arguments in [[app, mark], [app, "-psn_0_12345", mark], [app, mark, "-AppleLanguages", "(ko)"]] {
            #expect(AppRestart.isRelaunch(arguments))
            #expect(BackupCommand(arguments: arguments) == nil)
        }
        // The program's own name never counts, and neither does anything similar.
        for arguments in [[], [app], [mark], [app, "coladeck-relaunched"], [app, mark + "=1"], [app, "backup"]] {
            #expect(!AppRestart.isRelaunch(arguments))
        }
    }

    @Test func scriptWaitsAndOpensOneInstance() throws {
        let script = AppRestart.script
        let wait = try #require(script.range(of: "while kill -0 \"$1\"; do"))
        let pause = try #require(script.range(of: "/bin/sleep 20"))
        let check = try #require(script.range(of: "[ \"$(mark)\" = \"$before\" ] || exit 1"))
        let open = try #require(script.range(of: "exec /usr/bin/open -g \"$app\""))
        #expect(script.contains("before=$4"))
        #expect(check.upperBound < wait.lowerBound && wait.upperBound < pause.lowerBound && pause.upperBound < open.lowerBound)
        #expect(script.components(separatedBy: String(script[check])).count == 4)
        #expect(script.contains("[ \"$tries\" -lt 60 ] || exit 1"))
        #expect(script.contains("/usr/bin/codesign --verify --strict --deep -R=\"$3\" \"$app\" || exit 1"))
        #expect(script.hasSuffix("exec /usr/bin/open -g \"$app\" --args \(AppRestart.relaunchArgument)"))
        for word in ["Guard", "sudo", "launchctl", "defaults", "eval", "open -n", "kill -9"] {
            #expect(!script.contains(word), "\(word)")
        }
    }
}

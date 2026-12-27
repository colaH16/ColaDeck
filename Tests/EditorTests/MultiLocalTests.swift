import AppKit
import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Stands in for macOS. Time passes only while a step waits, and nothing real is opened or posted.
@MainActor
private final class MultiRig: LocalSystem, MultiSystem, ShortcutSystem {
    static let editor = ShortcutSnapshot(pid: 101, launched: Date(timeIntervalSince1970: 1))
    static let demo = ShortcutSnapshot(pid: 102, launched: Date(timeIntervalSince1970: 2))
    static let other = ShortcutSnapshot(pid: 103, launched: Date(timeIntervalSince1970: 3))

    var now: TimeInterval = 10
    var session = ConsoleSession.unlocked
    /// Whether the run may go on.
    var isValid = true
    var isMissing = false
    var isSigned = true
    var bundleIDs: [String: String] = [:]
    var front: ShortcutSnapshot? = MultiRig.editor
    var running: [ShortcutRunningApp] = []
    var acceptsQuit = true
    var didExit = false
    private(set) var quits: [ShortcutSnapshot] = []
    private(set) var probes: [LocalPath.Kind] = []
    /// Runs after each pause with the number of pauses so far.
    var onPause: (Int) -> Void = { _ in }
    /// Runs while a target is looked up, the way the system can change in between.
    var onLookup: () -> Void = {}

    private(set) var pauses = 0
    private(set) var requests: [String] = []
    private(set) var posts: [pid_t] = []
    private(set) var lateFailures = 0
    private var completions: [@MainActor (LocalOpening) -> Void] = []
    private let center = NotificationCenter()

    private(set) lazy var focus = ShortcutFocus(center: center, clock: { self.now }, front: { self.front },
                                                identify: { $0.userInfo?["app"] as? ShortcutSnapshot })
    private(set) lazy var local = makeLocal()
    private func makeLocal() -> MultiLocal { MultiLocal(
        focus: focus, session: { self.session }, files: self, opener: self, processes: self,
        quitter: AppQuitDispatch(session: { self.session }, running: { id in
            self.apps(bundleID: id).map { app in
                QuitRecipient(process: app.snapshot, bundleID: app.bundleID, path: app.path,
                              isTerminated: { self.didExit }, terminate: {
                    if let snapshot = app.snapshot { self.quits.append(snapshot) }
                    return self.acceptsQuit
                })
            }
        }, verify: { target, path in
            guard self.resolve(target.path, as: .verified(target)) != nil else { return nil }
            return path
        }, pause: { await self.advance(0.25) }),
        clock: { self.now }, pause: { await self.advance(0.05) }
    ) }

    private func advance(_ seconds: TimeInterval) async {
        pauses += 1
        now += seconds
        onPause(pauses)
        await Task.yield()
    }

    init() { focus.start() }

    func run(_ step: MultiStep, _ captured: MultiCapture = MultiCapture()) async -> MultiResult {
        await local.run(step, captured: captured, isValid: { self.isValid },
                        lateFailure: { _ in self.lateFailures += 1 })
    }

    func service(_ target: DeckService) async -> MultiResult {
        await local.service(target, isValid: { self.isValid })
    }

    /// Answers a request the way macOS does later.
    func finish(_ result: LocalOpening, index: Int = 0) { completions[index](result) }

    func activate(_ app: ShortcutSnapshot, at time: TimeInterval) {
        now = time
        front = app
        center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil, userInfo: ["app": app])
    }

    func resolve(_ path: String, as kind: LocalPath.Kind) -> URL? {
        probes.append(kind)
        onLookup()
        if case .verified(let target) = kind {
            guard path == target.path, !isMissing else { return nil }
            return URL(fileURLWithPath: target.resolvedPath, isDirectory: true)
        }
        return isMissing ? nil : URL(fileURLWithPath: path)
    }
    func handler(for file: URL) -> LocalHandler? {
        LocalHandler(url: URL(fileURLWithPath: "/Apps/Viewer.app"), id: "test.viewer")
    }
    func finder() -> URL? { URL(fileURLWithPath: "/Apps/Finder.app") }
    func browser() -> URL? { URL(fileURLWithPath: "/Apps/Browser.app") }
    func launch(_ app: URL, onFailure: @escaping @MainActor () -> Void) { Issue.record("Result would be lost") }
    func open(_ item: URL, with app: URL, onFailure: @escaping @MainActor () -> Void) {
        Issue.record("Result would be lost")
    }
    func post(_ key: MediaKey) -> Bool {
        requests.append("media")
        return acceptsMedia
    }
    func output() -> (any LocalOutput)? { nil }

    func bundleID(of app: URL) -> String? { bundleIDs[app.path] }
    func launch(_ app: URL, completion: @escaping @MainActor (LocalOpening) -> Void) {
        requests.append(app.lastPathComponent)
        completions.append(completion)
    }
    func open(_ item: URL, with app: URL, completion: @escaping @MainActor (LocalOpening) -> Void) {
        requests.append(app.lastPathComponent)
        completions.append(completion)
    }
    func accepts(_ service: DeckService, at app: URL) async -> Bool { isSigned }

    var canPostEvents = true
    var acceptsMedia = true
    var hasSecureInput = false
    func frontmost() -> ShortcutSnapshot? { front }
    func apps(bundleID: String) -> [ShortcutRunningApp] { running }
    var resolvedPaths: [String: String] = [:]
    func realPath(_ path: String) -> String? { resolvedPaths[path] }
    func prepare(_ strokes: [ShortcutStroke]) -> ((pid_t) -> Void)? {
        return { self.posts.append($0) }
    }
}

private extension MultiResult {
    var isFailed: Bool { if case .failed = self { true } else { false } }
    var isBlocked: Bool { if case .blocked = self { true } else { false } }
    var isUnknown: Bool { if case .unknown = self { true } else { false } }
}

@MainActor
struct MultiLocalTests {
    private let rig = MultiRig()
    private let chord = ShortcutChord(keyCode: 40, modifiers: .command)
    private let changed = MultiResult.blocked(ShortcutFailure.changed.rawValue)
    private let unknownTarget = MultiResult.blocked(ShortcutFailure.unknownTarget.rawValue)

    private func app(_ path: String = "/Apps/Demo.app", waits: Bool = false) -> MultiStep {
        MultiStep(command: .local(.app(path), wait: waits))
    }

    private func shortcut(_ target: ShortcutTarget = .current) -> MultiStep {
        MultiStep(command: .local(.shortcut(ShortcutBinding(chord: chord, target: target)), wait: false))
    }

    private func shortcut(after step: MultiStep) -> MultiStep {
        MultiStep(command: .shortcut(chord, openedBy: step.id))
    }

    private func capture(_ step: MultiStep, pressed: TimeInterval, delay: TimeInterval = 0.01) -> MultiCapture {
        rig.now = pressed + delay
        let list = MultiAction(name: "테스트", steps: [step, MultiStep(command: .delay(1))])
        return rig.local.capture(list, pressed: pressed)
    }

    private func process(_ service: DeckService, _ snapshot: ShortcutSnapshot?) -> ShortcutRunningApp {
        ShortcutRunningApp(bundleID: service.id, path: "/Apps/Service.app", snapshot: snapshot)
    }

    // MARK: Opening

    private let web = AppTarget(path: "/Apps/Site.app", bundleID: "com.apple.Safari.WebApp." + UUID().uuidString,
                                identity: "web2:fixture", isWebApp: true)
    private let ordinary = AppTarget(path: "/Apps/Demo.app", bundleID: "test.demo", identity: "fixture")

    private func running(_ target: AppTarget) -> ShortcutRunningApp {
        ShortcutRunningApp(bundleID: target.bundleID, path: target.resolvedPath, snapshot: MultiRig.demo)
    }

    private func open(_ target: AppTarget, wait: Bool = false) -> MultiStep {
        MultiStep(command: .local(.openApp(target), wait: wait), continueOnFailure: true)
    }

    private func quit(_ target: AppTarget) -> MultiStep {
        MultiStep(command: .local(.quit(target), wait: false), continueOnFailure: true)
    }

    // AC-064, AC-037. Both wait settings need the exact launch and a ready, frontmost instance before posting.
    @Test(arguments: [false, true], [false, true])
    func verifiedAppReadiness(_ isWeb: Bool, _ wait: Bool) async {
        let target = isWeb ? web : ordinary
        let step = open(target, wait: wait)
        rig.running = [running(target)]
        rig.running[0].isFinishedLaunching = false
        rig.onPause = { [rig] n in
            #expect(rig.posts.isEmpty)
            if n == 1 { rig.finish(.opened(MultiRig.demo)) }
            if n == 2 { rig.front = MultiRig.demo }
            if n == 3 { rig.running[0].isFinishedLaunching = true }
        }
        #expect(await rig.run(step) == (wait ? .done : .requested))
        #expect(rig.pauses == (wait ? 3 : 0))
        #expect(await rig.run(shortcut(after: step)) == .requested)
        #expect(rig.pauses == 3 && rig.posts == [MultiRig.demo.pid])
        #expect(rig.probes == Array(repeating: .verified(target), count: wait ? 3 : 2))
        #expect(rig.requests == [isWeb ? "Site.app" : "Demo.app"])
    }

    // AC-064. Treat a failed identity check as a stop even with continue-on-failure enabled.
    @Test func changedBeforeLaunch() async {
        rig.isMissing = true
        #expect(await rig.run(open(web)).isBlocked)
        #expect(await rig.run(quit(web)).isBlocked)
        #expect(rig.probes == [.verified(web), .verified(web)])
        #expect(rig.requests.isEmpty && rig.posts.isEmpty)
    }

    // AC-064. Neither another web app nor the Safari process can stand in for a launch.
    @Test(arguments: [false, true]) func rejectsSubstitutionAndRechecksAfterWait(_ wait: Bool) async {
        let changes: [(MultiRig) -> Void] = [
            { $0.running[0].bundleID = "com.apple.Safari" },
            { $0.running[0].bundleID = "com.apple.Safari.WebApp." + UUID().uuidString },
            { $0.running[0].path = "/Apps/Other.app" },
            { $0.running.append($0.running[0]) },
            { $0.running[0].snapshot = ShortcutSnapshot(pid: MultiRig.demo.pid, launched: Date()) },
            { $0.isMissing = true },
            { $0.onLookup = { [weak rig = $0] in rig?.running[0].snapshot = MultiRig.other } },
            { $0.onLookup = { [weak rig = $0] in rig?.session = .locked } },
            { $0.onLookup = { [weak rig = $0] in rig?.local.cancel() } },
            { $0.canPostEvents = false },
            { $0.hasSecureInput = true }
        ]
        for change in changes {
            let rig = MultiRig()
            let step = open(web, wait: wait)
            rig.running = [running(web)]
            rig.front = MultiRig.demo
            rig.onPause = { [rig] n in if n == 1 { rig.finish(.opened(MultiRig.demo)) } }
            #expect(await rig.run(step) == (wait ? .done : .requested))
            if !wait { rig.finish(.opened(MultiRig.demo)) }
            change(rig)
            #expect(await rig.run(shortcut(after: step)).isBlocked)
            #expect(rig.posts.isEmpty && rig.requests.count == 1)
        }
    }

    // AC-064. Do not use the answer of a stalled validation or a second callback.
    @Test func lateVerifiedOpen() async {
        let step = open(web)
        #expect(await rig.run(step) == .requested)
        rig.running = [running(web)]
        rig.front = MultiRig.demo
        rig.finish(.opened(MultiRig.demo))
        rig.finish(.failed)
        rig.onLookup = { [rig] in rig.now += MultiLocal.limit }
        #expect(await rig.run(shortcut(after: step)).isUnknown)
        #expect(rig.posts.isEmpty && rig.lateFailures == 0)
    }

    // AC-064, AC-055. A request alone cannot complete the step.
    @Test(arguments: [false, true], [false, true])
    func quitObservesTheOriginalProcess(_ isWeb: Bool, _ exits: Bool) async {
        let target = isWeb ? web : ordinary
        let step = quit(target)
        rig.running = [running(target)]
        rig.onPause = { [rig] n in if n == 2 && exits { rig.didExit = true } }
        let result = await rig.run(step)
        #expect(result == (exits ? .done : .unknown(AppQuitDispatch.Result.unconfirmed.rawValue)))
        #expect(rig.pauses == (exits ? 2 : 20))
        #expect(await rig.run(step).isBlocked)
        #expect(rig.quits == [MultiRig.demo] && rig.requests.isEmpty && rig.posts.isEmpty)
    }

    // AC-064. A quit is never an opener, never retries and never targets a substitute.
    @Test func quitChecksTheTargetAndDistinguishesRefusal() async {
        #expect(await rig.run(quit(web)) == .failed(AppQuitDispatch.Failure.notRunning.rawValue))
        rig.running = [running(web), running(web)]
        #expect(await rig.run(quit(web)).isBlocked)
        rig.running = [running(web)]
        rig.running[0].bundleID = "com.apple.Safari"
        #expect(await rig.run(quit(web)).isBlocked)
        rig.running = [running(web)]
        #expect(await rig.run(MultiStep(command: .local(.quit(web), wait: true))).isBlocked)
        #expect(rig.quits.isEmpty)
        rig.acceptsQuit = false
        #expect(await rig.run(quit(web)) == .failed(AppQuitDispatch.Failure.refused.rawValue))
        #expect(rig.quits == [MultiRig.demo] && rig.requests.isEmpty && rig.pauses == 0)
    }

    // AC-064. A quit following a non-waiting open cannot race it or quit a replacement.
    @Test(arguments: [false, true]) func quitFollowsTheLaunch(_ replaced: Bool) async {
        #expect(await rig.run(open(web)) == .requested)
        rig.running = [running(web)]
        rig.onPause = { [rig] n in
            if n == 1 {
                #expect(rig.quits.isEmpty)
                rig.finish(.opened(MultiRig.demo))
                if replaced { rig.running[0].snapshot = MultiRig.other }
            }
            if n == 2 { rig.didExit = true }
        }
        let result = await rig.run(quit(web))
        #expect(replaced ? result.isBlocked : result == .done)
        #expect(rig.quits == (replaced ? [] : [MultiRig.demo]))
        #expect(rig.requests == ["Site.app"])
    }

    // AC-064, AC-037. Check cancellation both at dispatch and during the observation.
    @Test(arguments: [false, true]) func quitCancellation(_ beforeRequest: Bool) async {
        let changes: [(MultiRig) -> Void] = [
            { $0.session = .unknown }, { $0.session = .locked }, { $0.local.cancel() }, { $0.isValid = false }
        ]
        for change in changes {
            let rig = MultiRig()
            rig.running = [running(web)]
            if beforeRequest { rig.onLookup = { [rig] in change(rig) } }
            else { rig.onPause = { [rig] _ in change(rig) } }
            let result = await rig.run(quit(web))
            #expect(result.isBlocked)
            if !beforeRequest { #expect(result == .blocked(AppQuitDispatch.Result.unconfirmed.rawValue)) }
            #expect(rig.quits.count == (beforeRequest ? 0 : 1))
            #expect(rig.pauses == (beforeRequest ? 0 : 1))
        }
    }

    // AC-064, AC-037. An unsuccessful open cannot make a later quit target an unrelated running instance.
    @Test(arguments: [false, true], [false, true])
    func quitSkipsFailedLaunch(_ legacy: Bool, _ whileWaiting: Bool) async {
        let target = legacy ? ordinary : web
        let step = legacy ? app(target.path) : open(target)
        rig.running = [running(target)]
        #expect(await rig.run(step) == .requested)
        if whileWaiting {
            rig.onPause = { [rig] n in if n == 1 { rig.finish(.failed) } }
        } else {
            rig.finish(.failed)
        }
        #expect(await rig.run(quit(target)) == .skippedDependency)
        #expect(rig.quits.isEmpty && rig.lateFailures == 1 && rig.pauses == (whileWaiting ? 1 : 0))
    }

    // AC-064, AC-037. Even a failed legacy lookup supersedes an older successful open of that path.
    @Test(arguments: [true, false]) func quitSkipsFailedLegacyLookup(link: Bool) async {
        rig.running = [running(ordinary)]
        #expect(await rig.run(open(ordinary)) == .requested)
        rig.finish(.opened(MultiRig.demo))
        rig.isMissing = true
        let path = link ? "/Apps/Alias.app" : ordinary.path
        if link { rig.resolvedPaths[path] = ordinary.path }
        #expect(await rig.run(app(path + "/")).isFailed)
        rig.isMissing = false
        #expect(await rig.run(quit(ordinary)) == .skippedDependency)
        #expect(rig.quits.isEmpty && rig.pauses == 0)
    }

    // AC-064. Exit is conclusive. Never wait ten seconds or transfer an old step to a replacement.
    @Test(arguments: [false, true], [false, true])
    func confirmedExitRetiresEarlierLaunch(_ legacy: Bool, _ replaced: Bool) async {
        let target = legacy ? ordinary : web
        let first = legacy ? app(target.path) : open(target)
        rig.running = [running(target)]
        #expect(await rig.run(first) == .requested)
        rig.finish(.opened(MultiRig.demo))
        rig.onPause = { [rig] n in if n == 1 { rig.didExit = true } }
        #expect(await rig.run(quit(target)) == .done)
        rig.running = []
        if replaced {
            rig.didExit = false
            rig.running = [running(target)]
            let restart = ShortcutSnapshot(pid: MultiRig.demo.pid, launched: Date(timeIntervalSince1970: 99))
            rig.running[0].snapshot = restart
            rig.front = restart
        }
        let again = await rig.run(quit(target))
        let key = await rig.run(shortcut(after: first))
        #expect(replaced ? again.isBlocked : again == .failed(AppQuitDispatch.Failure.notRunning.rawValue))
        #expect(replaced ? key.isBlocked : key == .failed(ShortcutFailure.notRunning.rawValue))
        #expect(rig.quits == [MultiRig.demo] && rig.posts.isEmpty && rig.pauses == 1)
    }

    // AC-064. An explicit new launch is independent of the original step and its retired process.
    @Test func reopenAfterConfirmedQuit() async {
        let first = open(web)
        rig.running = [running(web)]
        #expect(await rig.run(first) == .requested)
        rig.finish(.opened(MultiRig.demo))
        rig.onPause = { [rig] _ in rig.didExit = true }
        #expect(await rig.run(quit(web)) == .done)
        rig.didExit = false
        rig.running[0].snapshot = MultiRig.other
        rig.front = MultiRig.other
        let second = open(web)
        #expect(await rig.run(second) == .requested)
        rig.finish(.opened(MultiRig.other), index: 1)
        #expect(await rig.run(shortcut(after: second)) == .requested)
        #expect(await rig.run(shortcut(after: first)).isBlocked)
        #expect(await rig.run(quit(web)) == .done)
        #expect(rig.quits == [MultiRig.demo, MultiRig.other] && rig.posts == [MultiRig.other.pid])
    }

    @Test func launchDoesNotWaitAndReportsALateFailure() async {
        #expect(await rig.run(app()) == .requested)
        #expect(rig.requests == ["Demo.app"] && rig.pauses == 0 && rig.lateFailures == 0)
        rig.finish(.failed)
        #expect(rig.lateFailures == 1 && rig.requests.count == 1)
    }

    @Test func cancelledRunReportsNothingLater() async {
        #expect(await rig.run(app()) == .requested)
        rig.local.cancel()
        rig.finish(.failed)
        #expect(rig.lateFailures == 0)
        #expect(await rig.run(app()).isBlocked)
        #expect(rig.requests.count == 1)
    }

    @Test func waitingLaunchNeedsTheAppInFront() async {
        rig.onPause = { [rig] pause in
            if pause == 1 { rig.finish(.opened(MultiRig.demo)) }
            if pause == 3 { rig.front = MultiRig.demo }
        }
        #expect(await rig.run(app(waits: true)) == .done)
        #expect(rig.pauses == 3)
    }

    @Test func waitingLaunchFailsWithoutASecondReport() async {
        rig.onPause = { [rig] pause in if pause == 1 { rig.finish(.failed) } }
        #expect(await rig.run(app(waits: true)).isFailed)
        #expect(rig.lateFailures == 0 && rig.requests.count == 1)
    }

    @Test func itemsWaitForTheirAnswer() async {
        let actions: [LocalAction] = [.file("/note.txt"), .folder("/Docs"), .url("https://example.com")]
        for action in actions {
            for (answer, isDone) in [(LocalOpening.opened(nil), true), (.failed, false)] {
                let rig = MultiRig()
                rig.onPause = { [rig] pause in if pause == 2 { rig.finish(answer) } }
                let result = await rig.run(MultiStep(command: .local(action, wait: false)))
                #expect(isDone ? result == .done : result.isFailed)
                #expect(rig.requests.count == 1 && rig.pauses == 2)
            }
        }
    }

    @Test func missingAnswerIsUnknownAfterTenSeconds() async {
        #expect(await rig.run(MultiStep(command: .local(.folder("/Docs"), wait: false))).isUnknown)
        #expect(abs(rig.now - 20) < 0.1 && rig.requests.count == 1)
    }

    @Test func answerAfterAStallIsNotUsed() async {
        let first = app()
        _ = await rig.run(first)
        rig.onPause = { [rig] _ in
            rig.now += 60
            rig.front = MultiRig.demo
            rig.finish(.opened(MultiRig.demo))
        }
        #expect(await rig.run(shortcut(after: first)).isUnknown)
        #expect(rig.posts.isEmpty)
    }

    @Test func missingTargetFailsWithoutARequest() async {
        rig.isMissing = true
        #expect(await rig.run(app()).isFailed)
        #expect(rig.requests.isEmpty)
    }

    @Test func aStepNeverRunsTwice() async {
        let step = app()
        #expect(await rig.run(step) == .requested)
        #expect(await rig.run(step).isBlocked)
        #expect(rig.requests.count == 1)
    }

    @Test func mediaIsOnlyRequested() async {
        #expect(await rig.run(MultiStep(command: .local(.media(.next), wait: false))) == .requested)
        // No output device.
        #expect(await rig.run(MultiStep(command: .local(.media(.mute), wait: false))).isFailed)
        #expect(rig.requests == ["media"])
    }

    @Test(arguments: [MediaAction.playPause, .previous, .next], [false, true])
    func deniedMediaPermissionAlwaysBlocks(_ media: MediaAction, goesOn: Bool) async {
        rig.canPostEvents = false
        let step = MultiStep(command: .local(.media(media), wait: false), continueOnFailure: goesOn)
        #expect(await rig.run(step) == .blocked(ShortcutFailure.permission.rawValue))
        #expect(rig.requests.isEmpty)
    }

    @Test func otherMediaProblemsAreFailures() async {
        rig.acceptsMedia = false
        #expect(await rig.run(MultiStep(command: .local(.media(.next), wait: false))).isFailed)
        #expect(rig.requests == ["media"])
        // Volume and mute do not need the permission, so only the missing output counts.
        rig.canPostEvents = false
        for media: MediaAction in [.volumeUp, .volumeDown, .mute] {
            #expect(await rig.run(MultiStep(command: .local(.media(media), wait: false))).isFailed)
        }
    }

    // MARK: Gates

    @Test func nothingIsSentOnceTheRunIsInvalid() async {
        rig.onLookup = { [rig] in rig.isValid = false }
        #expect(await rig.run(app()).isBlocked)
        #expect(await rig.run(MultiStep(command: .local(.media(.next), wait: false))).isBlocked)
        rig.isValid = true
        rig.session = .locked
        #expect(await rig.run(MultiStep(command: .local(.media(.next), wait: false))).isBlocked)
        #expect(await rig.service(.obs).isBlocked)
        #expect(rig.requests.isEmpty)
    }

    @Test func cancelLockAndInvalidityEndAWait() async {
        for index in 0..<3 {
            let rig = MultiRig()
            rig.onPause = { [rig] pause in
                guard pause == 2 else { return }
                switch index {
                case 0: rig.local.cancel()
                case 1: rig.session = .locked
                default: rig.isValid = false
                }
            }
            #expect(await rig.run(app(waits: true)).isBlocked)
            #expect(rig.pauses == 2)
        }
    }

    @Test func otherStepsAreRefused() async {
        for command: MultiCommand in [.delay(1), .obs(.startRecord), .discord(.mute), .page(UUID())] {
            #expect(await rig.run(MultiStep(command: command)).isBlocked)
        }
    }

    // MARK: Shortcuts for an opened app

    @Test func shortcutWaitsForTheOpenedApp() async {
        let first = app()
        _ = await rig.run(first)
        rig.onPause = { [rig] pause in
            if pause == 2 { rig.finish(.opened(MultiRig.demo)) }
            if pause == 4 {
                #expect(rig.posts.isEmpty)
                rig.front = MultiRig.demo
            }
        }
        #expect(await rig.run(shortcut(after: first)) == .requested)
        #expect(rig.posts == [MultiRig.demo.pid] && rig.requests.count == 1)
    }

    @Test func anotherFrontAppNeverGetsTheShortcut() async {
        let first = app()
        _ = await rig.run(first)
        rig.finish(.opened(MultiRig.demo))
        #expect(await rig.run(shortcut(after: first)).isUnknown)
        // Once it was in front, leaving it is final.
        rig.front = MultiRig.demo
        #expect(await rig.run(shortcut(after: first)) == .requested)
        rig.front = MultiRig.other
        let pauses = rig.pauses
        #expect(await rig.run(shortcut(after: first)).isBlocked)
        #expect(rig.pauses == pauses && rig.posts == [MultiRig.demo.pid])
    }

    @Test func shortcutFailsWithItsApp() async {
        let first = app()
        _ = await rig.run(first)
        rig.finish(.failed)
        #expect(await rig.run(shortcut(after: first)).isFailed)

        let unidentified = app()
        _ = await rig.run(unidentified)
        rig.finish(.opened(nil), index: 1)
        #expect(await rig.run(shortcut(after: unidentified)).isBlocked)

        rig.isMissing = true
        let missing = app()
        _ = await rig.run(missing)
        #expect(await rig.run(shortcut(after: missing)).isFailed)
        #expect(await rig.run(shortcut(after: app())).isBlocked)
        #expect(rig.posts.isEmpty)
    }

    @Test func secureInputBlocksTheShortcut() async {
        let first = app()
        _ = await rig.run(first)
        rig.finish(.opened(MultiRig.demo))
        rig.front = MultiRig.demo
        rig.hasSecureInput = true
        #expect(await rig.run(shortcut(after: first)) == .blocked(ShortcutFailure.secureInput.rawValue))
        #expect(rig.posts.isEmpty)
    }

    // MARK: Shortcuts from the key-down

    @Test func currentAppKeepsItsKeyDown() async {
        let step = shortcut()
        let captured = capture(step, pressed: 20)
        #expect(await rig.run(step, captured) == .requested)
        #expect(rig.posts == [MultiRig.editor.pid])

        // Leaving and returning is a change too.
        let next = shortcut()
        let later = capture(next, pressed: 30)
        rig.activate(MultiRig.other, at: 30.2)
        rig.activate(MultiRig.editor, at: 30.4)
        #expect(await rig.run(next, later) == changed)
        #expect(rig.posts.count == 1)
    }

    @Test func lateKeyDownFindsNoRecipient() async {
        let step = shortcut()
        let captured = capture(step, pressed: 20, delay: 0.2)
        #expect(captured.recipients.isEmpty)
        #expect(await rig.run(step, captured) == unknownTarget)
        #expect(await rig.run(shortcut()) == unknownTarget)
        #expect(rig.posts.isEmpty)
    }

    @Test func chosenAppMustBeTheSameProcess() async {
        let step = shortcut(.application(bundleID: "test.demo", path: "/Apps/Demo.app"))
        rig.running = [ShortcutRunningApp(bundleID: "test.demo", path: "/Apps/Demo.app", snapshot: MultiRig.demo)]
        let captured = capture(step, pressed: 20)
        rig.activate(MultiRig.other, at: 20.5)
        #expect(await rig.run(step, captured) == .requested)
        #expect(rig.posts == [MultiRig.demo.pid])

        let again = MultiStep(command: step.command)
        rig.running[0].snapshot = MultiRig.other
        #expect(await rig.run(again, captured) == changed)
        // Quitting after the key-down stops the list, even if the step may fail.
        rig.running = []
        for goesOn in [false, true] {
            let gone = MultiStep(command: step.command, continueOnFailure: goesOn)
            #expect(await rig.run(gone, captured) == .blocked(ShortcutFailure.notRunning.rawValue))
        }
        #expect(rig.posts.count == 1)
    }

    @Test func appAbsentAtTheKeyDownIsAFailure() async {
        let step = shortcut(.application(bundleID: "test.demo", path: "/Apps/Demo.app"))
        let captured = capture(step, pressed: 20)
        #expect(captured.recipients.isEmpty)
        #expect(await rig.run(step, captured) == .failed(ShortcutFailure.notRunning.rawValue))

        // One that appears later was not chosen by the key-down.
        rig.running = [ShortcutRunningApp(bundleID: "test.demo", path: "/Apps/Demo.app", snapshot: MultiRig.demo)]
        #expect(await rig.run(MultiStep(command: step.command), captured) == unknownTarget)
        #expect(rig.posts.isEmpty)
    }

    // MARK: Services

    // AC-064, AC-037. Verified launches use the stored service identity, then check signature and instance.
    @Test(arguments: [false, true]) func verifiedServiceLaunch(_ signed: Bool) async {
        let target = AppTarget(path: "/Apps/OBS.app", bundleID: DeckService.obs.id, identity: "fixture")
        rig.running = [running(target)]
        rig.isSigned = signed
        #expect(await rig.run(open(target)) == .requested)
        rig.finish(.opened(MultiRig.demo))
        let result = await rig.service(.obs)
        #expect(signed ? result == .done : result.isBlocked)
        #expect(rig.local.matches(.obs) == signed)
        #expect(rig.requests == ["OBS.app"])
    }

    @Test(arguments: DeckService.allCases)
    func runningServiceIsBoundToItsProcess(_ service: DeckService) async {
        #expect(!rig.local.matches(service))
        #expect(await rig.service(service) == .unknown("notRunning"))
        rig.running = [process(service, MultiRig.demo)]
        #expect(!rig.local.matches(service))
        #expect(await rig.service(service) == .requested)
        #expect(rig.local.matches(service))

        rig.running = [process(service, MultiRig.other)]
        #expect(!rig.local.matches(service))
        #expect(await rig.service(service).isBlocked)
        rig.running = []
        #expect(await rig.service(service).isBlocked)
        rig.running = [process(service, MultiRig.demo)]
        rig.local.cancel()
        #expect(!rig.local.matches(service))
        #expect(rig.requests.isEmpty)
    }

    @Test func unclearServiceIsBlocked() async {
        rig.running = [process(.obs, MultiRig.demo), process(.obs, MultiRig.other)]
        #expect(await rig.service(.obs).isBlocked)
        rig.running = [process(.obs, nil)]
        #expect(await rig.service(.obs).isBlocked)
        // An app with another identifier is not the service.
        rig.running = [process(.discord, MultiRig.demo)]
        #expect(await rig.service(.obs) == MultiLocal.notRunning)
    }

    @Test func openedServiceIsConfirmed() async {
        rig.bundleIDs = ["/Apps/OBS.app": DeckService.obs.id]
        _ = await rig.run(app("/Apps/OBS.app"))
        rig.onPause = { [rig] pause in
            if pause == 2 { rig.finish(.opened(MultiRig.demo)) }
            // The process list is a little behind.
            if pause == 20 {
                rig.running = [ShortcutRunningApp(bundleID: DeckService.obs.id, path: nil, snapshot: MultiRig.demo)]
            }
        }
        #expect(await rig.service(.obs) == .done)
        #expect(rig.pauses == 20 && rig.local.matches(.obs))
        #expect(await rig.service(.discord) == MultiLocal.notRunning)
        rig.running = []
        #expect(await rig.service(.obs).isBlocked)
        #expect(rig.requests == ["OBS.app"])
    }

    @Test func openedServiceMustBeGenuineAndTheOnlyOne() async {
        for index in 0..<4 {
            let rig = MultiRig()
            rig.bundleIDs = ["/Apps/OBS.app": DeckService.obs.id]
            rig.running = [process(.obs, MultiRig.demo)]
            _ = await rig.run(app("/Apps/OBS.app"))
            rig.finish(index == 3 ? .failed : .opened(MultiRig.demo))
            switch index {
            case 0: rig.isSigned = false
            case 1: rig.running.append(process(.obs, MultiRig.other))
            case 2: rig.running = [process(.obs, MultiRig.other)]
            default: break
            }
            // A failed launch does not fall back to the copy that is running.
            let result = await rig.service(.obs)
            #expect(index == 3 ? result.isFailed : result.isBlocked)
            #expect(!rig.local.matches(.obs))
        }
    }

    @Test func openedServiceWithoutAnAnswerIsUnknown() async {
        rig.bundleIDs = ["/Apps/OBS.app": DeckService.obs.id]
        rig.running = [process(.obs, MultiRig.demo)]
        _ = await rig.run(app("/Apps/OBS.app"))
        let result = await rig.service(.obs)
        #expect(result.isUnknown && result != MultiLocal.notRunning)
        #expect(!rig.local.matches(.obs))
    }
}

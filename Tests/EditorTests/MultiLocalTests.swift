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
        focus: focus, session: { self.session }, files: self, opener: self, processes: self, clock: { self.now },
        pause: {
            self.pauses += 1
            self.now += 0.05
            self.onPause(self.pauses)
            await Task.yield()
        }
    ) }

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
        onLookup()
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
    func realPath(_ path: String) -> String? { nil }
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

    // AC-055, AC-037. Malformed lists must not route single-key-only commands to an opener.
    @Test func refusesSingleKeyOnlyAppActions() async {
        let target = AppTarget(path: "/Apps/Demo.app", bundleID: "test.demo", identity: "fixture")
        for action: LocalAction in [.quit(target), .openApp(target)] {
            let step = MultiStep(command: .local(action, wait: false), continueOnFailure: true)
            #expect(await rig.run(step).isBlocked)
        }
        #expect(rig.requests.isEmpty && rig.posts.isEmpty)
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

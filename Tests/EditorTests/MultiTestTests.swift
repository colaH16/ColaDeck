import Combine
import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// Injected peers and a fake macOS only. Nothing here opens an app, sends a key or connects.

private func media(goesOn: Bool = false) -> MultiStep {
    MultiStep(command: .local(.media(.next), wait: false), continueOnFailure: goesOn)
}
private func delay() -> MultiStep { MultiStep(command: .delay(1)) }
private func app(_ path: String = "/Applications/Safari.app", goesOn: Bool = false) -> MultiStep {
    MultiStep(command: .local(.app(path), wait: false), continueOnFailure: goesOn)
}
private let commandL = ShortcutChord(keyCode: 37, modifiers: .command)
private func shortcut(after step: MultiStep) -> MultiStep {
    MultiStep(command: .shortcut(commandL, openedBy: step.id))
}
private func shortcut(to target: ShortcutTarget) -> MultiStep {
    MultiStep(command: .local(.shortcut(ShortcutBinding(chord: commandL, target: target)), wait: false))
}
private func list(_ steps: MultiStep...) -> MultiAction { MultiAction(name: "초안", steps: steps) }

/// The real tester and runner, with a controller and peers that only record.
@MainActor private final class Desk {
    var interruption: String?
    var refusal: String?
    var problem: MultiTestCheck.Problem?
    /// Results of local steps by step ID, `done` if absent.
    var results: [UUID: MultiResult] = [:]
    var late: [UUID: @MainActor (String) -> Void] = [:]
    /// While true, every local step stays in progress until `release`.
    var holds = false
    /// Replaces the recorded local steps.
    var local: MultiLocal?
    private(set) var calls: [UUID] = []
    private(set) var peersMade = 0
    private(set) var localCancels = 0
    private var held: [CheckedContinuation<Void, Never>] = []

    let runner: MultiRunner
    init() {
        runner = MultiRunner(clock: { 0 }, pause: { seconds in
            // The limit for the whole list is longer than any individual delay here.
            if seconds > 10 { try await Task.sleep(for: .seconds(seconds)) }
        })
    }
    private(set) lazy var tester = makeTester()

    private func makeTester() -> MultiTester {
        let host = MultiTestHost(interruption: { self.interruption }, refusal: { self.refusal },
                                 problem: { _ in self.problem }, peers: { self.peers(for: $0) })
        return MultiTester(runner: runner, host: host, pause: { try await Task.sleep(for: .milliseconds(1)) })
    }

    func peers(for list: MultiAction) -> MultiPeers {
        peersMade += 1
        return MultiPeers(
            local: { step, check, late in
                self.calls.append(step.id)
                self.late[step.id] = late
                if let local = self.local {
                    return await local.run(step, captured: MultiCapture(), isValid: check, lateFailure: late)
                }
                if self.holds { await withCheckedContinuation { self.held.append($0) } }
                return self.results[step.id] ?? .done
            },
            service: { _, _ in .blocked("unused") }, matches: { _ in false }, launch: { _ in nil },
            ready: { _ in false }, connected: { _ in false }, watch: { _, _ in AnyCancellable {} },
            homeConnection: { 0 }, home: { _, _, _, _ in .blocked("unused") }, obs: { _, _ in .blocked("unused") },
            discord: { _, _ in .blocked("unused") }, cancelLocal: { self.localCancels += 1 })
    }

    func release() {
        holds = false
        let waiting = held
        held = []
        for continuation in waiting { continuation.resume() }
    }

    func wait(_ condition: () -> Bool, _ location: SourceLocation = #_sourceLocation) async {
        for _ in 0..<2000 where !condition() { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(condition(), sourceLocation: location)
    }

    func finish(_ list: MultiAction, _ location: SourceLocation = #_sourceLocation) async {
        tester.start(list)
        await wait({ !tester.isRunning }, location)
    }
}

@MainActor struct MultiTesterTests {
    private let desk = Desk()

    @Test func eachClickRunsTheDraftOnce() async throws {
        let first = media()
        let draft = list(first, delay(), MultiStep(command: .folder(UUID())))
        desk.results[first.id] = .requested
        desk.holds = true
        desk.tester.start(draft)
        #expect(desk.tester.isRunning && desk.runner.key == MultiTester.key)
        await desk.wait { desk.calls.count == 1 }
        // A second click during the test does nothing.
        desk.tester.start(draft)
        #expect(desk.peersMade == 1)
        #expect(desk.tester.report?.steps[first.id] == .running)
        #expect(desk.tester.report?.text(for: draft.steps[1].id) == "대기 중")
        desk.release()
        await desk.wait { !desk.tester.isRunning }

        let report = try #require(desk.tester.report)
        #expect(desk.calls == [first.id] && desk.runner.key == nil)
        #expect(report.steps[first.id] == .requested && report.steps[draft.steps[1].id] == .done)
        #expect(report.steps[draft.steps[2].id] == .skipped(MultiTester.noNavigation))
        #expect(!report.hasProblem && report.message.contains("요청만 한 1개 단계"))
        #expect(report.message.contains("건너뜀"))

        // The next click starts afresh, with peers of its own.
        await desk.finish(draft)
        #expect(desk.calls == [first.id, first.id] && desk.peersMade == 2)
    }

    @Test func problemsNameTheStepAndTheReason() async throws {
        let refused = media(goesOn: true), blocked = media(goesOn: true), last = media()
        desk.results[refused.id] = .failed("거부됨")
        desk.results[blocked.id] = .blocked(ShortcutFailure.permission.rawValue)
        await desk.finish(list(refused, blocked, last))
        let report = try #require(desk.tester.report)
        #expect(desk.calls == [refused.id, blocked.id])
        #expect(report.steps[refused.id] == .failed("거부됨"))
        #expect(report.text(for: last.id) == "실행 안 함" && report.text(for: UUID()) == nil)
        #expect(report.steps[blocked.id] == .blocked(ShortcutFailure.permission.rawValue))
        #expect(report.message.hasPrefix("테스트 중단 · 2단계 중단"))

        desk.results = [:]
        await desk.finish(list(refused, last))
        #expect(desk.tester.report?.message == "테스트 완료" && desk.tester.report?.hasProblem == false)
    }

    @Test func stopEndsTheTestForGood() async {
        let first = media(), second = media()
        desk.holds = true
        desk.tester.start(list(first, second))
        await desk.wait { desk.calls.count == 1 }
        desk.tester.stop()
        #expect(!desk.tester.isRunning && desk.runner.key == nil && desk.localCancels == 1)
        let stopped = desk.tester.report
        #expect(stopped?.steps[first.id] == .stopped && stopped?.text(for: second.id) == "실행 안 함")

        desk.release()
        desk.late[first.id]?("늦은 실패")
        for _ in 0..<100 { await Task.yield() }
        #expect(desk.calls == [first.id] && desk.tester.report == stopped)
    }

    @Test func lateFailureStillReachesAFinishedTest() async {
        let first = app(), second = delay()
        desk.results[first.id] = .requested
        await desk.finish(list(first, second))
        #expect(desk.tester.report?.hasProblem == false)
        desk.late[first.id]?("앱을 열지 못했습니다.")
        #expect(desk.tester.report?.steps[first.id] == .failed("앱을 열지 못했습니다."))
        #expect(desk.tester.report?.message == "테스트 끝 · 1단계 실패 · 앱을 열지 못했습니다.")
    }

    @Test func aListOfAKeyIsNeitherJoinedNorStopped() async {
        desk.holds = true
        let running = list(media(), media())
        desk.runner.start(running, key: 3, peers: desk.peers(for: running), isValid: { true }, navigate: { _ in false },
                          update: { _, _ in })
        await desk.wait { desk.calls.count == 1 }
        desk.tester.start(list(media(), media()))
        #expect(!desk.tester.isRunning && desk.tester.report?.message.contains("시작하지 않음") == true)
        desk.tester.stop()
        desk.tester.leave(running.id)
        #expect(desk.runner.key == 3 && desk.peersMade == 1)
        desk.runner.cancel()
        desk.release()
    }

    @Test func nothingStartsAgainstTheControllerOrThePreflight() {
        let draft = list(media(), media())
        desk.interruption = "잠김"
        desk.tester.start(draft)
        #expect(desk.tester.report?.message == "테스트를 시작하지 않음 · 잠김")
        desk.interruption = nil
        desk.refusal = "USB 반납 중"
        desk.tester.start(draft)
        #expect(desk.tester.report?.message == "테스트를 시작하지 않음 · USB 반납 중")
        desk.refusal = nil
        desk.problem = .init(index: 1, reason: ShortcutFailure.permission.rawValue)
        desk.tester.start(draft)
        #expect(desk.tester.report?.steps.count == 1)
        #expect(desk.tester.report?.steps[draft.steps[1].id] == .blocked(ShortcutFailure.permission.rawValue))
        #expect(desk.tester.report?.message.contains("2단계: \(ShortcutFailure.permission.rawValue)") == true)
        desk.tester.start(list(media()))
        #expect(desk.peersMade == 0 && desk.runner.key == nil && !desk.tester.isRunning)
    }

    @Test func aLockEndsTheTestEvenDuringAStep() async {
        let first = media()
        desk.holds = true
        desk.tester.start(list(first, media()))
        await desk.wait { desk.calls.count == 1 }
        desk.interruption = "잠김"
        await desk.wait { !desk.tester.isRunning }
        desk.interruption = nil
        desk.release()
        for _ in 0..<100 { await Task.yield() }
        #expect(desk.tester.report?.message == "테스트 중지 · 잠김")
        #expect(desk.calls == [first.id] && desk.runner.key == nil)
    }

    @Test func editingOrClosingEndsTheTest() async {
        var draft = list(media(), media())
        desk.holds = true
        desk.tester.start(draft)
        await desk.wait { desk.calls.count == 1 }
        draft.name = "새 이름"
        desk.tester.listChanged(to: draft)
        #expect(desk.tester.isRunning, "The name changes no step")
        draft.steps.append(delay())
        desk.tester.listChanged(to: draft)
        #expect(!desk.tester.isRunning && desk.tester.report != nil && desk.runner.key == nil)
        desk.tester.listChanged(to: draft)
        #expect(desk.tester.report == nil, "Old results do not describe the new steps")

        desk.tester.start(draft)
        desk.tester.leave(UUID())
        #expect(desk.tester.isRunning, "Another editor")
        desk.tester.leave(draft.id)
        #expect(desk.tester.report == nil && desk.runner.key == nil)
        desk.release()
    }

    @Test func editedStepsLoseTheirOldResultsForGood() async {
        let first = app(), second = media()
        var draft = list(first, second)
        desk.results[first.id] = .requested
        desk.holds = true
        desk.tester.start(draft)
        await desk.wait { desk.calls.count == 1 }
        // Lets the first step end and holds the second one.
        desk.release()
        desk.holds = true
        await desk.wait { desk.calls.count == 2 }
        #expect(desk.tester.report?.steps[first.id] == .requested)
        #expect(desk.tester.report?.steps[second.id] == .running)

        // The edited step keeps its ID.
        draft.steps[0].command = .local(.app("/Applications/Mail.app"), wait: false)
        desk.tester.listChanged(to: draft)
        let notice = desk.tester.report
        #expect(!desk.tester.isRunning && desk.runner.key == nil)
        #expect(notice?.message == "단계를 바꿔 테스트를 중지했습니다." && notice?.steps.isEmpty == true)
        #expect(notice?.text(for: first.id) == nil && notice?.text(for: second.id) == nil)

        desk.late[first.id]?("늦은 실패")
        desk.release()
        for _ in 0..<100 { await Task.yield() }
        #expect(desk.tester.report == notice && desk.calls == [first.id, second.id])
    }

    // AC-064. Exercise the unsaved editor draft through the real runner and simulated OS.
    @Test(arguments: [true, false])
    func webDraftOnlyProceedsAfterConfirmedTermination(_ exits: Bool) async {
        let target = AppTarget(path: "/Apps/Site.app", bundleID: "com.apple.Safari.WebApp." + UUID().uuidString,
                               identity: "web2:example", isWebApp: true)
        let open = MultiStep(command: .local(.openApp(target), wait: false))
        let address = shortcut(after: open)
        let quit = MultiStep(command: .local(.quit(target), wait: false), continueOnFailure: true)
        let tail = app("/Apps/Next.app")
        let mac = FakeMac()
        mac.verified = target
        var requests = 0
        let quitter = AppQuitDispatch(session: { .unlocked }, running: { id in
            guard id == target.bundleID else { return [] }
            return [QuitRecipient(process: mac.launched, bundleID: id, path: target.path,
                                  isTerminated: { exits && requests > 0 },
                                  terminate: { requests += 1; return true })]
        }, verify: { app, path in app == target ? path : nil }, pause: {})
        desk.local = mac.makeLocal(forbidden: FakeMac.editor.pid, quitter: quitter)
        await desk.finish(list(open, address, quit, tail))
        #expect(requests == 1)
        #expect(mac.posts == [FakeMac.safari.pid])
        #expect(mac.opened == (exits ? ["Site.app", "Next.app"] : ["Site.app"]))
        #expect(desk.tester.report?.steps[quit.id] == (exits ? .done : .unknown(AppQuitDispatch.Result.unconfirmed.rawValue)))
    }

    @Test(arguments: [true, false], [true, false])
    func failedLaunchSkipsOnlyItsQuit(wait: Bool, legacy: Bool) async {
        let target = AppTarget(path: "/Apps/Site.app", bundleID: "test.site", identity: "site")
        let open = MultiStep(command: .local(legacy ? .app(target.path) : .openApp(target), wait: wait),
                             continueOnFailure: true)
        let quit = MultiStep(command: .local(.quit(target), wait: false))
        let mac = FakeMac()
        mac.failingApp = "Site.app"
        mac.verified = target
        let quitter = AppQuitDispatch(session: { .unlocked }, running: { _ in
            Issue.record("Must not look for a previously running instance")
            return []
        }, verify: { _, path in path }, pause: {})
        desk.local = mac.makeLocal(quitter: quitter)
        await desk.finish(list(open, quit, app("/Apps/Next.app")))
        #expect(mac.opened == ["Site.app", "Next.app"])
        #expect(desk.tester.report?.steps[quit.id] == .skipped("앞 단계의 앱을 열지 못했습니다."))
    }

    @Test(arguments: [true, false])
    func lateFailureStopsWaitingCommandBeforeDispatch(quit: Bool) async {
        let first = app("/Apps/Fail.app")
        let target = AppTarget(path: "/Apps/Site.app", bundleID: "test.site", identity: "site")
        let second = MultiStep(command: .local(.openApp(target), wait: false))
        let dependent = quit ? MultiStep(command: .local(.quit(target), wait: false)) : shortcut(after: second)
        let mac = FakeMac()
        mac.failingApp = "Fail.app"
        mac.deferLaunches = true
        mac.verified = target
        let quitter = AppQuitDispatch(session: { .unlocked }, running: { _ in
            Issue.record("Must not request a quit after an earlier failure")
            return []
        }, verify: { _, path in path }, pause: {})
        desk.local = mac.makeLocal(quitter: quitter)
        await desk.finish(list(first, second, dependent, app("/Apps/Next.app")))
        #expect(mac.opened == ["Fail.app", "Site.app"] && mac.posts.isEmpty)
        #expect(desk.tester.report?.steps[first.id] == .failed("앱을 열지 못했습니다."))
        #expect(desk.tester.report?.steps[dependent.id] != .running)
        #expect(desk.tester.report?.message == "테스트 중단 · 1단계 실패 · 앱을 열지 못했습니다.")
    }

    @Test func appThatTurnsOutToBeTheEditorGetsNothing() async {
        let safari = app()
        let address = shortcut(after: safari)
        let draft = list(safari, address)
        let mac = FakeMac()
        mac.launched = FakeMac.editor
        desk.local = mac.makeLocal(forbidden: FakeMac.editor.pid)
        await desk.finish(draft)
        #expect(mac.opened == ["Safari.app"] && mac.posts.isEmpty)
        #expect(desk.tester.report?.steps[address.id] == .blocked(MultiTestCheck.ownApp))

        // A process that cannot be identified could be the editor, too.
        mac.launched = nil
        desk.local = mac.makeLocal(forbidden: FakeMac.editor.pid)
        await desk.finish(draft)
        #expect(mac.opened.count == 2 && mac.posts.isEmpty && desk.tester.report?.hasProblem == true)

        // Only a test forbids it. The lists of real keys work as before.
        mac.launched = FakeMac.editor
        desk.local = mac.makeLocal()
        await desk.finish(draft)
        #expect(mac.posts == [FakeMac.editor.pid])
    }

    @Test func missingRecipientNeverMeansTheAppInFront() async {
        let mac = FakeMac()
        desk.local = mac.makeLocal(forbidden: FakeMac.editor.pid)
        let current = shortcut(to: .current)
        await desk.finish(list(current, delay()))
        #expect(mac.posts.isEmpty && desk.calls == [current.id])
        #expect(desk.tester.report?.steps[current.id]?.isProblem == true)
    }

    @Test func openedSafariGetsCommandLInsteadOfTheEditor() async {
        let mac = FakeMac()
        desk.local = mac.makeLocal(forbidden: FakeMac.editor.pid)
        let safari = app()
        let address = shortcut(after: safari)
        await desk.finish(list(safari, address))
        #expect(mac.opened == ["Safari.app"] && mac.posts == [FakeMac.safari.pid])
        #expect(desk.tester.report?.steps[address.id] == .requested)
    }

    @Test func editorInFrontNeverGetsTheShortcut() async {
        let mac = FakeMac()
        mac.comesToFront = false
        desk.local = mac.makeLocal()
        let safari = app()
        await desk.finish(list(safari, shortcut(after: safari)))
        #expect(mac.opened == ["Safari.app"] && mac.posts.isEmpty)
        #expect(desk.tester.report?.hasProblem == true)
    }
}

@MainActor struct MultiTestBarTests {
    private let desk = Desk()

    private func shows(_ list: MultiAction) -> Bool {
        MultiTestBar(tester: desk.tester, list: list, canRun: true).showsAccessibilitySettings
    }
    private func media(_ action: MediaAction) -> MultiStep {
        MultiStep(command: .local(.media(action), wait: false))
    }

    @Test func stepsThatSendKeysShowTheSettingsBeforeAnyTest() {
        let safari = app()
        #expect(shows(list(shortcut(to: .current))))
        #expect(shows(list(shortcut(to: .application(bundleID: "test.demo", path: "/Demo.app")))))
        #expect(shows(list(safari, shortcut(after: safari))))
        for action in [MediaAction.playPause, .previous, .next] { #expect(shows(list(media(action))), "\(action)") }
        #expect(desk.tester.report == nil)
    }

    @Test func otherStepsDoNotShowTheSettings() {
        #expect(!shows(list()))
        for action in [MediaAction.volumeUp, .volumeDown, .mute] { #expect(!shows(list(media(action))), "\(action)") }
        #expect(!shows(list(app(), delay(), MultiStep(command: .ha(UUID(), "light.desk", .on)),
                            MultiStep(command: .obs(.startRecord)), MultiStep(command: .discord(.mute)),
                            MultiStep(command: .folder(UUID())))))
    }

    @Test func settingsFollowTheDraft() {
        var draft = list(delay(), media(.next), media(.mute))
        #expect(shows(draft), "One step is enough")
        draft.steps[1].command = .local(.media(.volumeUp), wait: false)
        #expect(!shows(draft), "The last such step was replaced")
        draft.steps.append(shortcut(to: .current))
        #expect(shows(draft))
        draft.steps.removeLast()
        #expect(!shows(draft), "The last such step was removed")
    }

    @Test func resultsDoNotChangeTheSettings() async {
        let volume = media(.volumeUp)
        let without = list(volume, delay()), with = list(media(.next), delay())
        desk.results[volume.id] = .blocked(ShortcutFailure.permission.rawValue)
        await desk.finish(without)
        #expect(desk.tester.report?.hasProblem == true && !shows(without))
        await desk.finish(with)
        #expect(desk.tester.report?.message == "테스트 완료" && shows(with))
    }
}

@MainActor struct MultiTestCheckTests {
    private let own = "test.coladeck"

    private func reason(_ steps: MultiStep..., allowed: Bool = true, opens: Bool = true, notice: String? = nil,
                        ready: Bool = false) -> String? {
        let ids = ["/Applications/OBS.app": DeckService.obs.id, "/Applications/ColaDeck.app": own]
        let check = MultiTestCheck(ownID: own, canPostEvents: { allowed }, canResolve: { _ in opens }, appID: { ids[$0] },
                                   deviceNotice: { _, _, _ in notice }, isReady: { _ in ready })
        let problem = check.problem(in: MultiAction(name: "초안", steps: steps))
        // The last step is the one under test.
        if let problem { #expect(problem.index == steps.count - 1) }
        return problem?.reason
    }

    @Test func shortcutsNeedAnotherAppAndThePermission() {
        let safari = app(), editor = app("/Applications/ColaDeck.app")
        #expect(reason(safari, shortcut(after: safari)) == nil)
        #expect(reason(safari, shortcut(after: safari), allowed: false) == ShortcutFailure.permission.rawValue)
        #expect(reason(editor, shortcut(after: editor)) == MultiTestCheck.ownApp)
        #expect(reason(safari, shortcut(to: .current)) == MultiTestCheck.currentApp)
        #expect(reason(shortcut(to: .application(bundleID: own, path: "/Other.app"))) == MultiTestCheck.ownApp)
        #expect(reason(shortcut(to: .application(bundleID: "test.demo", path: "/Demo.app"))) == nil)
        #expect(reason(media(), allowed: false) == ShortcutFailure.permission.rawValue)
        #expect(reason(MultiStep(command: .local(.media(.mute), wait: false)), allowed: false) == nil)
    }

    @Test func missingTargetsStopOnlyStepsThatMustWork() {
        #expect(reason(app(), opens: false) == MultiTestCheck.notOpenable)
        #expect(reason(app(goesOn: true), opens: false) == nil)
        let light = MultiStep(command: .ha(UUID(), "light.desk", .on))
        #expect(reason(light, notice: "연결 안 됨") == "연결 안 됨")
        #expect(reason(light) == nil)
    }

    @Test func verifiedStepsDoNotTreatQuitAsAnOpenOrRequireTheAppToAlreadyBeRunning() {
        let target = AppTarget(path: "/Apps/Example.app", bundleID: "com.apple.Safari.WebApp." + UUID().uuidString,
                               identity: "web2:example", isWebApp: true)
        let open = MultiStep(command: .local(.openApp(target), wait: true), continueOnFailure: true)
        let quit = MultiStep(command: .local(.quit(target), wait: false), continueOnFailure: true)
        #expect(reason(open, quit, allowed: false) == nil)
        #expect(reason(open, shortcut(after: open)) == nil)
        #expect(reason(open, shortcut(after: open), allowed: false) == ShortcutFailure.permission.rawValue)
        #expect(reason(open, opens: false) == MultiTestCheck.notOpenable)
        #expect(reason(quit, opens: false) == AppQuitDispatch.Failure.changed.rawValue)
        let editor = AppTarget(path: "/Apps/Editor.app", bundleID: own, identity: "test")
        let launch = MultiStep(command: .local(.openApp(editor), wait: false))
        #expect(reason(launch, shortcut(after: launch)) == MultiTestCheck.ownApp)
        #expect(reason(MultiStep(command: .local(.quit(editor), wait: false))) == AppQuitDispatch.Failure.ownApp.rawValue)
    }

    @Test func onlyVerifiedLaunchCountsAsServicePreparation() {
        let obs = AppTarget(path: "/Other/Studio.app", bundleID: DeckService.obs.id, identity: "studio")
        let record = MultiStep(command: .obs(.startRecord))
        #expect(reason(MultiStep(command: .local(.openApp(obs), wait: false)), record) == nil)
        #expect(reason(MultiStep(command: .local(.quit(obs), wait: false)), record)?.contains("OBS") == true)
    }

    @Test func servicesMustBeConnectedOrOpenedByTheList() {
        let record = MultiStep(command: .obs(.startRecord)), mute = MultiStep(command: .discord(.mute))
        #expect(reason(record)?.contains("OBS") == true)
        #expect(reason(record, ready: true) == nil)
        #expect(reason(app("/Applications/OBS.app"), record) == nil)
        #expect(reason(app("/Applications/OBS.app"), mute)?.contains("Discord") == true)
    }
}

/// Stands in for macOS, with the editor in front until Safari opens.
@MainActor private final class FakeMac: LocalSystem, MultiSystem, ShortcutSystem {
    static let editor = ShortcutSnapshot(pid: 101, launched: Date(timeIntervalSince1970: 1))
    static let safari = ShortcutSnapshot(pid: 102, launched: Date(timeIntervalSince1970: 2))

    var comesToFront = true
    /// The process that really opens, nil if it cannot be identified.
    var launched: ShortcutSnapshot? = FakeMac.safari
    private(set) var opened: [String] = []
    private(set) var posts: [pid_t] = []
    private var now: TimeInterval = 10
    private var front = FakeMac.editor

    var verified: AppTarget?
    var failingApp: String?
    var deferLaunches = false
    private var pending: [@MainActor () -> Void] = []

    func makeLocal(forbidden: pid_t? = nil, quitter: AppQuitDispatch? = nil) -> MultiLocal {
        let focus = ShortcutFocus(center: NotificationCenter(), clock: { self.now }, front: { self.front },
                                  identify: { _ in nil })
        return MultiLocal(focus: focus, session: { .unlocked }, files: self, opener: self, processes: self,
                          quitter: quitter, forbidden: forbidden, clock: { self.now }, pause: {
            let completions = self.pending
            self.pending.removeAll()
            for complete in completions { complete() }
            self.now += 0.05
            await Task.yield()
        })
    }

    func resolve(_ path: String, as kind: LocalPath.Kind) -> URL? { URL(fileURLWithPath: path) }
    func handler(for file: URL) -> LocalHandler? { nil }
    func finder() -> URL? { nil }
    func browser() -> URL? { nil }
    func launch(_ app: URL, onFailure: @escaping @MainActor () -> Void) { Issue.record("Result would be lost") }
    func open(_ item: URL, with app: URL, onFailure: @escaping @MainActor () -> Void) {
        Issue.record("Result would be lost")
    }
    func post(_ key: MediaKey) -> Bool { false }
    func output() -> (any LocalOutput)? { nil }

    func bundleID(of app: URL) -> String? { nil }
    func launch(_ app: URL, completion: @escaping @MainActor (LocalOpening) -> Void) {
        opened.append(app.lastPathComponent)
        if comesToFront, let launched { front = launched }
        let result: LocalOpening = app.lastPathComponent == failingApp ? .failed : .opened(launched)
        if deferLaunches { pending.append { completion(result) } }
        else { completion(result) }
    }
    func open(_ item: URL, with app: URL, completion: @escaping @MainActor (LocalOpening) -> Void) {
        completion(.failed)
    }
    func accepts(_ service: DeckService, at app: URL) async -> Bool { false }

    var canPostEvents: Bool { true }
    var hasSecureInput: Bool { false }
    func frontmost() -> ShortcutSnapshot? { front }
    func apps(bundleID: String) -> [ShortcutRunningApp] {
        guard let verified, verified.bundleID == bundleID else { return [] }
        return [ShortcutRunningApp(bundleID: bundleID, path: verified.path, snapshot: launched)]
    }
    func realPath(_ path: String) -> String? { nil }
    func prepare(_ strokes: [ShortcutStroke]) -> ((pid_t) -> Void)? {
        return { self.posts.append($0) }
    }
}

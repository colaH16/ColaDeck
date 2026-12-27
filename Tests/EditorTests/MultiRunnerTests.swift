import Combine
import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// A clock that moves only when a test says so. Its waits end early when their task is cancelled.
@MainActor
private final class RunnerTime {
    private struct Sleeper {
        let length: TimeInterval
        let due: TimeInterval
        let continuation: CheckedContinuation<Void, any Error>
    }

    private(set) var now: TimeInterval = 100
    private var sleepers: [UUID: Sleeper] = [:]
    var pending: [TimeInterval] { sleepers.values.map(\.length).sorted() }

    func pause(_ length: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    sleepers[id] = Sleeper(length: length, due: now + length, continuation: continuation)
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.sleepers.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
            }
        }
    }

    func advance(by length: TimeInterval) {
        now += length
        for (id, sleeper) in sleepers where sleeper.due <= now {
            sleepers[id] = nil
            sleeper.continuation.resume()
        }
    }
}

/// A runner whose peers only record what they are asked.
@MainActor
private final class Bench {
    struct Update: Equatable {
        let text: String
        let overlay: String?
    }

    let time = RunnerTime()
    let runner: MultiRunner
    var calls: [String] = []
    var updates: [Update] = []
    var valid = true
    /// Results of local steps by step ID, `done` if absent.
    var results: [UUID: MultiResult] = [:]
    var found: MultiResult = .requested
    var sent: MultiResult = .done
    var ready = true
    var connected = true
    var matching = true
    var homeConnection: UInt64 = 1
    var opensPage = true
    var onNavigate: () -> Void = {}
    /// Called synchronously while a step is carried out.
    var onRecord: () -> Void = {}
    var changed: [DeckService: @MainActor () -> Void] = [:]
    var late: [UUID: @MainActor (String) -> Void] = [:]
    var check: MultiPeers.Check?
    var localCancels = 0
    var checkedRecipients: [ShortcutTarget] = []
    var recipientMatches = false
    /// While true, every step stays in progress until `release`, even if its task is cancelled.
    var holds = false
    private var held: [CheckedContinuation<Void, Never>] = []

    init() {
        let time = self.time
        runner = MultiRunner(clock: { time.now }, pause: { try await time.pause($0) })
    }

    private var peers: MultiPeers {
        MultiPeers(
            local: { step, check, late in
                self.late[step.id] = late
                await self.record(Self.name(step.command), check)
                return self.results[step.id] ?? .done
            },
            service: { target, _ in
                self.calls.append("find \(target)")
                return self.found
            },
            matches: { _ in self.matching },
            launch: { target in
                self.calls.append("launch \(target)")
                return "실행 준비 중"
            },
            ready: { _ in self.ready },
            connected: { _ in self.connected },
            watch: { target, changed in
                self.changed[target] = changed
                return AnyCancellable {}
            },
            homeConnection: { self.homeConnection },
            home: { power, _, _, check in
                await self.record("home \(power.rawValue)", check)
                return self.sent
            },
            obs: { output, check in
                await self.record(output.rawValue, check)
                return self.sent
            },
            discord: { voice, check in
                await self.record(voice.rawValue, check)
                return self.sent
            },
            cancelLocal: { self.localCancels += 1 },
            recipientMatches: { binding in
                self.checkedRecipients.append(binding.target)
                return self.recipientMatches
            }
        )
    }

    private static func name(_ command: MultiCommand) -> String {
        switch command {
        case .local(.app, wait: _): "app"
        case .local: "media"
        case .shortcut: "shortcut"
        default: "unexpected"
        }
    }

    private func record(_ call: String, _ check: @escaping MultiPeers.Check) async {
        calls.append(call)
        self.check = check
        onRecord()
        if holds { await withCheckedContinuation { held.append($0) } }
    }

    func release() {
        holds = false
        let waiting = held
        held = []
        for continuation in waiting { continuation.resume() }
    }

    func start(_ steps: [MultiStep], key: Int = 3) {
        startList(MultiAction(name: "Demo", steps: steps), key: key)
    }

    func startList(_ list: MultiAction, key: Int = 3) {
        runner.start(list, key: key, peers: peers, isValid: { self.valid },
                     navigate: { _ in
                         self.calls.append("navigate")
                         self.onNavigate()
                         return self.opensPage
                     },
                     update: { self.updates.append(Update(text: $0, overlay: $1)) })
    }

    func wait(_ condition: () -> Bool, _ location: SourceLocation = #_sourceLocation) async {
        for _ in 0..<2000 where !condition() { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(condition(), sourceLocation: location)
    }

    /// Runs to the end and returns the last status.
    func finish(_ steps: [MultiStep], _ location: SourceLocation = #_sourceLocation) async -> String? {
        start(steps)
        await wait({ runner.key == nil }, location)
        #expect(updates.last?.overlay == nil, sourceLocation: location)
        return updates.last?.text
    }

    /// Lets everything that could still go wrong happen.
    func settle() async {
        for _ in 0..<100 { await Task.yield() }
    }
}

// Only injected peers: no apps, input events, network, credentials or real waiting for a deadline.
@MainActor
struct MultiRunnerTests {
    private func app(wait: Bool = true, goesOn: Bool = false) -> MultiStep {
        MultiStep(command: .local(.app("/Applications/Demo.app"), wait: wait), continueOnFailure: goesOn)
    }
    private func media(goesOn: Bool = false) -> MultiStep {
        MultiStep(command: .local(.media(.next), wait: false), continueOnFailure: goesOn)
    }
    private func shortcut(_ opener: MultiStep) -> MultiStep {
        MultiStep(command: .shortcut(ShortcutChord(keyCode: 0, modifiers: .command), openedBy: opener.id))
    }
    private func delay(_ tenths: Int) -> MultiStep { MultiStep(command: .delay(tenths)) }
    private func obs(_ output: MultiOutput, goesOn: Bool = false) -> MultiStep {
        MultiStep(command: .obs(output), continueOnFailure: goesOn)
    }
    private func light() -> MultiStep { MultiStep(command: .ha(UUID(), "light.desk", .on)) }
    private func folder(goesOn: Bool = false) -> MultiStep {
        MultiStep(command: .folder(UUID()), continueOnFailure: goesOn)
    }

    // AC-056, AC-037. The middle target is gone. Even the first local call must not occur.
    @Test func importedListPreflightsEveryTargetBeforeAnyCommand() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let app = AppTarget(path: missing + ".app", bundleID: "test.missing", identity: "fixture")
        for target in [LocalAction.folder(missing), .file(missing), .openApp(app)] {
            let draft = ImportDraft.multi([
                .init(id: UUID(), kind: .media, command: media().command),
                .init(id: UUID(), kind: .open, command: .local(target, wait: false)),
                .init(id: UUID(), kind: .media, command: media().command),
            ])
            let list = try #require(draft.multiAction(name: "Demo"))
            let restored = try JSONDecoder().decode(MultiAction.self, from: JSONEncoder().encode(list))
            let bench = Bench()
            bench.startList(restored)
            await bench.wait { bench.runner.key == nil }
            #expect(bench.calls.isEmpty)
            #expect(bench.updates.last?.text.contains("2/3 중단") == true)
            #expect(bench.updates.last?.text.contains(missing) == false)

            let manual = Bench()
            _ = await manual.finish(list.steps)
            #expect(manual.calls == ["media", "media", "media"])
        }
    }

    // AC-056. A missing or changed recipient must block even unrelated earlier commands.
    @Test func importedShortcutsRequireCapturedRecipientsBeforeStepOne() async {
        let chord = ShortcutChord(keyCode: 79, modifiers: [])
        let fixed = ShortcutTarget.application(bundleID: "test.demo", path: "/Applications/Fixture.app")
        for target in [ShortcutTarget.current, fixed] {
            let binding = ShortcutBinding(chord: chord, target: target)
            let step = MultiStep(command: .local(.shortcut(binding), wait: false), continueOnFailure: true)
            var list = MultiAction(name: "Demo", steps: [media(), step, media()])
            list.requiresTargetPreflight = true
            let bench = Bench()
            bench.startList(list)
            await bench.wait { bench.runner.key == nil }
            #expect(bench.checkedRecipients == [target])
            #expect(bench.calls.isEmpty)
            #expect(bench.updates.last?.text.contains("2/3 중단") == true)
        }

        let opener = app()
        let current = MultiStep(command: .local(.shortcut(ShortcutBinding(chord: chord)), wait: false))
        var list = MultiAction(name: "Demo", steps: [current, opener, shortcut(opener)])
        list.requiresTargetPreflight = true
        let bench = Bench()
        bench.recipientMatches = true
        bench.startList(list)
        await bench.wait { bench.runner.key == nil }
        #expect(bench.checkedRecipients == [.current])
        #expect(bench.calls == ["media", "app", "shortcut"])
    }

    // AC-056. A preflight never bypasses cancellation or ordinary step execution.
    @Test func importedListHonorsCancellationAndRunsValidSteps() async {
        var list = MultiAction(name: "Demo", steps: [media(), media()])
        list.requiresTargetPreflight = true
        let bench = Bench()
        bench.startList(list)
        bench.runner.cancel()
        await bench.settle()
        #expect(bench.calls.isEmpty)
        #expect(bench.updates.isEmpty)
        bench.startList(list)
        await bench.wait { bench.runner.key == nil }
        #expect(bench.calls == ["media", "media"])
    }

    // MARK: Order and results

    @Test func runsEveryStepOnceInOrder() async {
        let bench = Bench()
        bench.start([media(), delay(5), light(), MultiStep(command: .discord(.mute)), folder()])
        #expect(bench.runner.key == 3)
        await bench.wait { bench.time.pending.contains(0.5) }
        #expect(bench.calls == ["media"])
        #expect(bench.updates.last == Bench.Update(text: "다중 동작 2/5 실행 중", overlay: "2/5"))
        bench.time.advance(by: 0.5)
        await bench.wait { bench.runner.key == nil }
        #expect(bench.calls == ["media", "home on", "find discord", "mute", "navigate"])
        #expect(bench.updates.compactMap(\.overlay) == ["1/5", "2/5", "3/5", "4/5", "5/5"])
        #expect(bench.updates.last == Bench.Update(text: "다중 동작 완료", overlay: nil))
        await bench.wait { bench.time.pending.isEmpty }
    }

    @Test func tellsRequestsFromConfirmedResults() async {
        let bench = Bench()
        let first = media()
        bench.results[first.id] = .requested
        #expect(await bench.finish([first, media()]) == "다중 동작 요청함 · 완료 1 · 요청만 1")
    }

    @Test(arguments: [false, true])
    func failureFollowsTheStep(goesOn: Bool) async {
        let bench = Bench()
        let refused = media(goesOn: goesOn)
        bench.results[refused.id] = .failed("거부됨")
        let text = await bench.finish([light(), refused, obs(.startRecord)])
        #expect(bench.calls.contains("startRecord") == goesOn)
        #expect(text == (goesOn ? "다중 동작 일부 실패 · 완료 2 · 실패 1" : "다중 동작 2/3 실패 · 거부됨 · 완료 1"))
    }

    @Test(arguments: [MultiResult.blocked("잠김"), .unknown("응답 없음")])
    func blockedAndUnknownAlwaysHalt(_ result: MultiResult) async {
        let bench = Bench()
        let step = media(goesOn: true)
        bench.results[step.id] = result
        let text = await bench.finish([step, light()])
        #expect(bench.calls == ["media"])
        #expect(text == (result == .blocked("잠김") ? "다중 동작 1/2 중단 · 잠김" : "다중 동작 1/2 결과 미확인 · 응답 없음"))
    }

    @Test func missingPermissionHaltsOnceAndOffersTheSettings() async {
        let bench = Bench()
        let step = media(goesOn: true)
        bench.results[step.id] = .blocked(ShortcutFailure.permission.rawValue)
        let text = await bench.finish([step, light()])
        #expect(bench.calls == ["media"])
        #expect(AccessibilitySettings.isNeeded(for: text ?? ""))
    }

    @Test func failedAppSkipsOnlyWhatNeedsIt() async {
        let bench = Bench()
        let opener = app(goesOn: true)
        bench.results[opener.id] = .failed("열지 못함")
        bench.found = .failed("열지 못함")
        let text = await bench.finish([opener, shortcut(opener), obs(.startRecord), media()])
        #expect(bench.calls == ["app", "find obs", "media"])
        #expect(text == "다중 동작 일부 실패 · 완료 1 · 실패 1 · 건너뜀 2")
    }

    // MARK: Services

    @Test func absentServiceIsLaunchedOnceAndHalts() async {
        let bench = Bench()
        bench.found = .unknown("notRunning")
        let text = await bench.finish([obs(.startRecord, goesOn: true), obs(.startBuffer), media()])
        #expect(bench.calls == ["find obs", "launch obs"])
        #expect(text == "다중 동작 1/3 중단 · 실행 준비 중")
    }

    @Test func openedServiceIsAwaited() async {
        let bench = Bench()
        bench.found = .done
        bench.ready = false
        bench.connected = false
        bench.start([app(), obs(.startRecord)])
        await bench.wait { bench.time.pending.contains(MultiRunner.readyPoll) }
        #expect(bench.calls == ["app", "find obs"])
        bench.ready = true
        bench.connected = true
        bench.time.advance(by: 1)
        await bench.wait { bench.runner.key == nil }
        #expect(bench.calls.last == "startRecord")
        #expect(bench.updates.last?.text == "다중 동작 완료")
    }

    @Test(arguments: [0.0, 1.0]) func readyAtOrAfterDeadlineMustNotSend(_ late: Double) async {
        let bench = Bench()
        bench.found = .done
        bench.ready = false
        bench.connected = false
        bench.start([app(), obs(.startRecord)])
        await bench.wait { bench.time.pending.contains(MultiRunner.readyPoll) }
        #expect(bench.calls == ["app", "find obs"])
        bench.ready = true
        bench.connected = true
        bench.time.advance(by: MultiRunner.readyLimit + late)
        await bench.wait { bench.runner.key == nil }
        #expect(bench.calls == ["app", "find obs"])
        #expect(bench.updates.last?.text.contains("결과 미확인") == true)
    }

    @Test func openedServiceThatNeverConnectsHalts() async {
        let bench = Bench()
        bench.found = .done
        bench.ready = false
        bench.start([app(), obs(.startRecord, goesOn: true), media()])
        await bench.wait { bench.time.pending.contains(MultiRunner.readyPoll) }
        bench.time.advance(by: MultiRunner.readyLimit + 1)
        await bench.wait { bench.runner.key == nil }
        #expect(bench.calls == ["app", "find obs"])
        #expect(bench.updates.last?.text.contains("결과 미확인") == true)
    }

    @Test func runningServiceMustBeConnectedAlready() async {
        let bench = Bench()
        bench.ready = false
        let text = await bench.finish([obs(.startRecord, goesOn: true), media()])
        #expect(bench.calls == ["find obs"])
        #expect(text?.contains("1/2 중단") == true)
    }

    @Test func reconnectionBetweenStepsHalts() async {
        let bench = Bench()
        bench.start([obs(.startRecord), delay(5), obs(.stopRecord)])
        await bench.wait { bench.time.pending.contains(0.5) }
        // Connected again before the next step looks.
        bench.connected = false
        bench.changed[.obs]?()
        bench.connected = true
        bench.changed[.obs]?()
        bench.time.advance(by: 0.5)
        await bench.wait { bench.runner.key == nil }
        #expect(!bench.calls.contains("stopRecord"))
        #expect(bench.updates.last?.text.contains("3/3 중단") == true)
    }

    @Test func homeReconnectionHalts() async {
        let bench = Bench()
        bench.start([delay(5), light()])
        await bench.wait { bench.time.pending.contains(0.5) }
        bench.homeConnection = 2
        bench.time.advance(by: 0.5)
        await bench.wait { bench.runner.key == nil }
        #expect(bench.calls.isEmpty)
        #expect(bench.updates.last?.text.contains("2/2 중단") == true)
    }

    @Test func permissionCoversTheRunProcessAndConnection() async throws {
        let bench = Bench()
        bench.holds = true
        bench.start([obs(.startRecord), media()])
        await bench.wait { bench.calls.contains("startRecord") }
        let check = try #require(bench.check)
        #expect(check())
        bench.valid = false
        #expect(!check())
        bench.valid = true
        bench.matching = false
        #expect(!check())
        bench.matching = true
        #expect(check())
        bench.connected = false
        #expect(!check())
        // A new connection does not make up for the lost one.
        bench.connected = true
        #expect(!check())
        bench.runner.cancel()
        bench.release()
        await bench.settle()
        #expect(!bench.calls.contains("media"))
    }

    // MARK: Cancellation and deadline

    @Test func cancelEndsADelaySilently() async {
        let bench = Bench()
        bench.start([delay(100), media()])
        await bench.wait { bench.time.pending.contains(10) }
        let shown = bench.updates
        bench.runner.cancel()
        #expect(bench.runner.key == nil)
        #expect(bench.localCancels == 1)
        await bench.wait { bench.time.pending.isEmpty }
        await bench.settle()
        #expect(bench.calls.isEmpty)
        #expect(bench.updates == shown)
    }

    /// The step never suspends, so only the boundary after it lets the queued cancellation run in time.
    @Test(arguments: [MultiResult.done, .requested, .failed("거부됨")])
    func cancelQueuedByAStepPreventsTheNext(_ result: MultiResult) async {
        let bench = Bench()
        let first = media(goesOn: true)
        bench.results[first.id] = result
        bench.onRecord = { DispatchQueue.main.async { bench.runner.cancel() } }
        bench.start([first, light()])
        await bench.wait { bench.runner.key == nil }
        await bench.settle()
        #expect(bench.calls == ["media"])
        #expect(bench.updates == [Bench.Update(text: "다중 동작 1/2 실행 중", overlay: "1/2")])
        #expect(bench.localCancels == 1)
        bench.onRecord = {}
    }

    @Test func deadlineBetweenStepsKeepsTheFinishedOne() async {
        let bench = Bench()
        bench.onRecord = { DispatchQueue.main.async { bench.time.advance(by: MultiRunner.limit) } }
        let text = await bench.finish([media(), light()])
        #expect(bench.calls == ["media"])
        #expect(text == "다중 동작 2/2 결과 미확인 · 제한 시간 60초를 넘었습니다. · 완료 1")
        bench.onRecord = {}
    }

    @Test func staleStepCannotTouchTheNextRun() async throws {
        let bench = Bench()
        bench.holds = true
        bench.start([light(), media()], key: 1)
        await bench.wait { bench.calls == ["home on"] }
        let old = try #require(bench.check)
        bench.runner.cancel()
        bench.holds = false
        bench.start([delay(5), delay(5)], key: 2)
        await bench.wait { bench.time.pending.contains(0.5) }
        #expect(!old())
        bench.release()
        await bench.settle()
        #expect(bench.runner.key == 2)
        #expect(bench.calls == ["home on"])
        bench.runner.cancel()
    }

    @Test func busyRunnerIgnoresAnotherStart() async {
        let bench = Bench()
        bench.start([delay(5), media()], key: 1)
        await bench.wait { bench.time.pending.contains(0.5) }
        let shown = bench.updates
        bench.start([light(), light()], key: 2)
        await bench.settle()
        #expect(bench.runner.key == 1)
        #expect(bench.updates == shown)
        bench.time.advance(by: 0.5)
        await bench.wait { bench.runner.key == nil }
        #expect(bench.calls == ["media"])
    }

    @Test func deadlineEndsAStepThatNeverAnswers() async throws {
        let bench = Bench()
        bench.holds = true
        bench.start([media(goesOn: true), light()])
        await bench.wait { bench.calls == ["media"] && bench.time.pending == [MultiRunner.limit] }
        bench.time.advance(by: MultiRunner.limit)
        await bench.wait { bench.runner.key == nil }
        let shown = bench.updates
        #expect(shown.last == Bench.Update(text: "다중 동작 1/2 결과 미확인 · 제한 시간 60초를 넘었습니다.", overlay: nil))
        #expect(bench.localCancels == 1)
        let check = try #require(bench.check)
        #expect(!check())
        bench.release()
        await bench.settle()
        #expect(bench.calls == ["media"])
        #expect(bench.updates == shown)
    }

    @Test func nothingRunsWithoutPermission() async {
        let bench = Bench()
        bench.valid = false
        #expect(await bench.finish([media(), light()])?.contains("1/2 중단") == true)
        #expect(bench.calls.isEmpty)
    }

    @Test func invalidListNeverStarts() {
        let bench = Bench()
        bench.start([media()])
        #expect(bench.runner.key == nil)
        #expect(bench.calls.isEmpty)
        #expect(bench.updates.map(\.overlay) == [nil])
    }

    // MARK: Late failures

    @Test func lateFailureCorrectsTheFinishedRun() async {
        let bench = Bench()
        let opener = app(wait: false)
        bench.results[opener.id] = .requested
        #expect(await bench.finish([opener, media()]) == "다중 동작 요청함 · 완료 1 · 요청만 1")
        bench.late[opener.id]?("열지 못함")
        #expect(bench.updates.last == Bench.Update(text: "다중 동작 일부 실패 · 완료 1 · 실패 1", overlay: nil))
        let shown = bench.updates
        bench.late[opener.id]?("열지 못함")
        #expect(bench.updates == shown)
        #expect(bench.calls == ["app", "media"])
    }

    @Test func lateFailureOfAnEarlierRunIsDropped() async {
        let bench = Bench()
        let opener = app(wait: false)
        bench.results[opener.id] = .requested
        _ = await bench.finish([opener, media()])
        bench.start([delay(5), media()])
        await bench.wait { bench.time.pending.contains(0.5) }
        let shown = bench.updates
        bench.late[opener.id]?("열지 못함")
        #expect(bench.updates == shown)
        bench.runner.cancel()
    }

    @Test func lateFailureStopsBeforeTheNextStep() async {
        let bench = Bench()
        let opener = app(wait: false)
        bench.results[opener.id] = .requested
        bench.start([opener, delay(5), media()])
        await bench.wait { bench.time.pending.contains(0.5) }
        bench.late[opener.id]?("열지 못함")
        #expect(bench.updates.last == Bench.Update(text: "다중 동작 1단계 실패 · 열지 못함", overlay: "2/3"))
        bench.time.advance(by: 0.5)
        await bench.wait { bench.runner.key == nil }
        #expect(bench.calls == ["app"])
        #expect(bench.updates.last?.text == "다중 동작 1/3 실패 · 열지 못함 · 완료 1")
    }

    @Test func lateFailureSkipsTheShortcutWaitingForTheApp() async {
        let bench = Bench()
        let opener = app(wait: false, goesOn: true)
        let keys = shortcut(opener)
        bench.results = [opener.id: .requested, keys.id: .failed("열지 못함")]
        bench.start([opener, delay(5), keys, media()])
        await bench.wait { bench.time.pending.contains(0.5) }
        bench.holds = true
        bench.time.advance(by: 0.5)
        await bench.wait { bench.calls.last == "shortcut" }
        bench.late[opener.id]?("열지 못함")
        bench.release()
        await bench.wait { bench.runner.key == nil }
        #expect(bench.calls == ["app", "shortcut", "media"])
        #expect(bench.updates.last?.text == "다중 동작 일부 실패 · 완료 2 · 실패 1 · 건너뜀 1")
    }

    // MARK: Navigation

    /// Drawing the new page cancels everything that belongs to the old one.
    @Test func navigationMayCancelTheRunItEnds() async {
        let bench = Bench()
        bench.onNavigate = { bench.runner.cancel() }
        #expect(await bench.finish([media(), folder()]) == "다중 동작 완료")
        await bench.settle()
        #expect(bench.updates.filter { $0.overlay == nil }.count == 1)
        bench.onNavigate = {}
    }

    @Test func refusedNavigationIsAFailure() async {
        let bench = Bench()
        bench.opensPage = false
        #expect(await bench.finish([media(), folder()]) == "다중 동작 2/2 실패 · 이동할 수 없습니다. · 완료 1")
        #expect(await bench.finish([media(), folder(goesOn: true)]) == "다중 동작 일부 실패 · 완료 1 · 실패 1")
    }

    // MARK: Real peers, all offline

    @Test func launchNoticeBecomesPartOfTheResult() {
        let launcher = ServiceLauncher(running: { _ in false }, locate: { _ in nil },
                                       verify: { _, _ in false },
                                       launch: { _ in Issue.record("Unexpected launch") }, session: { .unlocked })
        var notices: [String] = []
        launcher.notice = { notices.append($0) }
        let focus = ShortcutFocus(center: NotificationCenter(), clock: { 0 }, front: { nil }, identify: { _ in nil })
        let peers = MultiPeers(captured: MultiCapture(), local: MultiLocal(focus: focus),
                               home: HomeAssistant(automaticTimer: false), obs: OBSClient(session: { .unlocked }),
                               discord: DiscordClient(session: { .unlocked }), launcher: launcher)
        #expect(peers.launch(.obs) == "OBS 앱을 찾을 수 없습니다.")
        #expect(peers.launch(.discord) == "Discord PTB 앱을 찾을 수 없습니다.")
        #expect(notices.isEmpty)
        launcher.notice?("later")
        #expect(notices == ["later"])
        for target in DeckService.allCases {
            #expect(!peers.ready(target))
            #expect(!peers.connected(target))
        }
    }
}

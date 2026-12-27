import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Feeds synthetic key reports through the same decisions as the device. Nothing reaches the system.
@MainActor
private final class LocalRig {
    private(set) var sent: [LocalAction] = []
    private(set) var outcomes: [LocalDispatch.Outcome] = []
    var succeeds = true
    private var keys = HAKeys()
    private var screen = DeviceScreen()
    private var held: Set<Int> = []
    private let board: Board

    init(_ entries: [Entry], settings: LongPressSettings = LongPressSettings(recognition: 70, cancellation: 200),
         session: ConsoleSession = .unlocked) throws {
        var board = Board(first: [])
        for (index, entry) in entries.enumerated() { try board.set(entry, at: index, on: board.normalStart) }
        board.timing = settings
        self.board = try board.validated()
        screen.transition(to: session, board: self.board)
    }

    func report(_ state: Set<Int>, at time: TimeInterval) {
        let down = state.subtracting(held)
        held = state
        let navigated = screen.press(down, physical: state, board: board)
        #expect(!navigated, "A local key never navigates")
        handle(keys.input(down: down, held: state, physical: state, entries: screen.entries, commonTiming: true,
                          settings: board.timing, generation: 1, outputs: OBSKeys.Targets(), now: time))
    }

    func timer(at time: TimeInterval) { handle(keys.elapsed(now: time)) }

    /// The controller drops a press in progress whenever the session changes.
    func change(to session: ConsoleSession) {
        keys.cancel()
        screen.transition(to: session, board: board)
    }

    private func handle(_ outcome: HAKeys.Outcome) {
        guard case .run(let press, let longPress) = outcome,
              case .local(let action)? = press.action(longPress: longPress) else { return }
        let dispatch = LocalDispatch { action, _ in
            self.sent.append(action)
            return self.succeeds
        }
        outcomes.append(dispatch.run(action, screen: screen.session))
    }
}

@MainActor
struct LocalKeyTests {
    private let app = LocalAction.app("/Missing-ColaDeck/Secret.app")
    private let play = LocalAction.media(.playPause)

    private func entry(_ tap: LocalAction?, long: LocalAction? = nil, visible: Bool = false) -> Entry {
        var entry = Entry(tile: Tile(title: "키", symbol: "star", colorIndex: 0), visible: visible)
        entry.action = tap.map(KeyAction.local)
        entry.longAction = long.map(KeyAction.local)
        return entry
    }

    // MARK: Dispatch

    @Test func tapRunsOncePerPress() throws {
        for action in [app, play, .file("/a/b.txt"), .folder("/a"), .url("https://example.com")] {
            let rig = try LocalRig([entry(action)])
            rig.report([0], at: 10)
            #expect(rig.sent == [action])
            for time in [10.2, 11, 15] {
                rig.report([0], at: time)
                rig.timer(at: time)
            }
            rig.report([], at: 16)
            #expect(rig.sent == [action], "Holding must not repeat")
            rig.report([0], at: 17)
            rig.report([], at: 17.1)
            #expect(rig.sent == [action, action])
        }
    }

    @Test func pairedKeyRunsOnlyTheChosenAction() throws {
        let cases: [(TimeInterval, [LocalAction])] = [(10.2, [play]), (11.0, [app]), (12.5, [])]
        for (end, expected) in cases {
            let rig = try LocalRig([entry(play, long: app)])
            rig.report([0], at: 10)
            #expect(rig.sent.isEmpty)
            if end > 10.8 { rig.timer(at: 10.8) }
            rig.report([], at: end)
            rig.timer(at: end + 1)
            rig.report([], at: end + 2)
            #expect(rig.sent == expected)
        }
    }

    // AC-055. A long quit never also launches the app, even after a cancellation or repeat report.
    @Test func pairedAppActionsAreExclusive() throws {
        let target = AppTarget(path: "/Apps/Test.app", bundleID: "test.demo", identity: "fixture")
        let open = LocalAction.openApp(target), quit = LocalAction.quit(target)
        for (tap, long) in [(open, quit), (quit, open)] {
            for (end, expected) in [(10.2, [tap]), (11.0, [long]), (12.5, [])] {
                let rig = try LocalRig([entry(tap, long: long)])
                rig.report([0], at: 10)
                if end > 10.8 { rig.timer(at: 10.8) }
                rig.report([], at: end)
                rig.report([], at: end + 1)
                #expect(rig.sent == expected)
            }
        }
    }

    @Test func longActionNeedsNoTapAction() throws {
        let cases: [(TimeInterval, [LocalAction])] = [(10.2, []), (11.0, [app])]
        for (end, expected) in cases {
            let rig = try LocalRig([entry(nil, long: app)])
            rig.report([0], at: 10)
            rig.report([], at: end)
            #expect(rig.sent == expected)
        }
    }

    @Test func longActionWithoutCancellationRunsOnceWhileHeld() throws {
        let rig = try LocalRig([entry(play, long: app)], settings: LongPressSettings(cancellationEnabled: false))
        rig.report([0], at: 10)
        rig.timer(at: 10.75)
        #expect(rig.sent == [app])
        rig.timer(at: 11)
        rig.report([0], at: 12)
        rig.report([], at: 13)
        #expect(rig.sent == [app])
    }

    @Test func failureIsNeitherRetriedNorReplacedByTheOtherAction() throws {
        let rig = try LocalRig([entry(play, long: app)])
        rig.succeeds = false
        rig.report([0], at: 10)
        rig.report([], at: 11)
        rig.timer(at: 11.1)
        rig.report([], at: 12)
        #expect(rig.sent == [app])
        #expect(rig.outcomes == [.failed])
    }

    @Test func chordsRunNothing() throws {
        let together = try LocalRig([entry(play), entry(app)])
        together.report([0, 1], at: 10)
        together.report([], at: 10.1)
        #expect(together.sent.isEmpty)

        let interrupted = try LocalRig([entry(play, long: app), entry(app)])
        interrupted.report([0], at: 10)
        interrupted.report([0, 1], at: 10.1)
        interrupted.report([], at: 11)
        #expect(interrupted.sent.isEmpty)
    }

    @Test func lockedOrUnknownSessionsNeverReachTheSystem() throws {
        for session in [ConsoleSession.locked, .unknown] {
            for visible in [false, true] {
                let rig = try LocalRig([entry(play, visible: visible), entry(nil, long: app, visible: visible)],
                                       session: session)
                rig.report([0], at: 10)
                rig.report([], at: 10.1)
                rig.report([1], at: 11)
                rig.report([], at: 12)
                #expect(rig.sent.isEmpty)
                #expect(rig.outcomes.allSatisfy { $0 == .ignored })
            }
        }
    }

    @Test func lockingDuringAPressDropsIt() throws {
        for session in [ConsoleSession.locked, .unknown] {
            let rig = try LocalRig([entry(play, long: app, visible: true)])
            rig.report([0], at: 10)
            rig.change(to: session)
            rig.timer(at: 10.8)
            rig.report([], at: 11)
            rig.change(to: .unlocked)
            rig.report([], at: 11.1)
            #expect(rig.sent.isEmpty)
        }
    }

    @Test func invalidActionIsNeverSent() {
        let dispatch = LocalDispatch { _, _ in
            Issue.record("Unexpected request")
            return true
        }
        #expect(dispatch.run(.app(""), screen: .unlocked) == .ignored)
        #expect(dispatch.run(.url(""), screen: .unlocked) == .ignored)
    }

    @Test func lateFailureReplacesOnlyItsOwnStatus() {
        let first = UUID(), second = UUID()
        var line = StatusLine("대기")
        line.show("요청함", for: first)
        line.update(first, with: "실패")
        #expect(line.text == "실패")

        // A second press shows the same text, but the first one no longer owns it.
        line.show("요청함", for: first)
        line.show("요청함", for: second)
        line.update(first, with: "실패")
        #expect(line.text == "요청함")
        line.update(second, with: "실패")
        #expect(line.text == "실패")

        for later in ["USB 반납 완료", "요청함"] {
            line.show("요청함", for: first)
            line.text = later
            line.update(first, with: "실패")
            #expect(line.text == later)
        }
    }

    @Test func valueRedrawKeepsTheLocalStatus() {
        func face(_ value: String, state: String? = nil) -> [DeviceFace?] {
            [DeviceFace(tile: Tile(title: "온도", symbol: "star", colorIndex: 0), state: state, value: value)]
        }
        func valuesOnly(_ new: [DeviceFace?], onlyIfChanged: Bool = true) -> Bool {
            RepaintPlan(from: face("20 °C"), to: new, onlyIfChanged: onlyIfChanged, holding: false,
                        deferred: false, screen: DeviceScreen()).valuesOnly
        }
        let request = UUID()
        let values = valuesOnly(face("21 °C"))
        #expect(values)

        // Both the request and its late failure outlive changing values.
        var line = StatusLine("대기")
        line.show("요청함", for: request)
        line.showPage("페이지 1", valuesOnly: values, imageFailed: false)
        #expect(line.text == "요청함")
        line.update(request, with: "실패")
        #expect(line.text == "실패")
        line.showPage("페이지 1", valuesOnly: values, imageFailed: false)
        #expect(line.text == "실패")

        // A full redraw, as for a new page or session, and a changed state take the line for good.
        for other in [valuesOnly(face("21 °C"), onlyIfChanged: false), valuesOnly(face("21 °C", state: "켜짐"))] {
            line.show("요청함", for: request)
            line.showPage("페이지 2", valuesOnly: other, imageFailed: false)
            line.update(request, with: "실패")
            #expect(line.text == "페이지 2")
        }

        // So does an image error, which goes away once the images are fine again.
        line.show("요청함", for: request)
        line.showPage("페이지 1", valuesOnly: values, imageFailed: true)
        line.update(request, with: "실패")
        #expect(line.text == "페이지 1 · 이미지 오류")
        line.showPage("페이지 1", valuesOnly: values, imageFailed: false)
        #expect(line.text == "페이지 1")

        // Any other status is no local message, so the page may replace it.
        line.show("요청함", for: request)
        line.text = "다른 상태"
        line.showPage("페이지 1", valuesOnly: values, imageFailed: false)
        #expect(line.text == "페이지 1")
    }

    @Test func mediaNoticesNameTheRightCause() {
        for media in MediaAction.allCases {
            let isTransport = [.playPause, .previous, .next].contains(media)
            for text in [LocalAction.media(media).failureNotice, media.help] {
                #expect(text.contains("개인정보 보호 및 보안 > 손쉬운 사용") == isTransport)
                #expect(text.contains("출력 기기") != isTransport)
            }
        }
    }

    @Test func messagesNeverNameTheTarget() {
        let secrets: [LocalAction] = [app, .file("/Missing-ColaDeck/Secret"), .folder("/Missing-ColaDeck/Secret"),
                                      .url("https://example.com/Secret")]
        for action in secrets {
            for text in [action.label, action.failureNotice] {
                #expect(!text.contains("Secret") && !text.contains("/"))
            }
            #expect(FeedbackService(.local(action)) == nil)
        }
    }

    // MARK: Editing

    private func usingStore(common: Bool = true, allowingExposure: Bool = false, _ check: (EditorModel, BoardStore) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        var board = Board(first: [])
        board.usesCommonTiming = common
        try store.save(board)
        try check(EditorModel(store: store, confirmPageExposure: { _ in allowingExposure }), store)
    }

    private func set(_ model: EditorModel, _ action: LocalAction, longPress: Bool = false) {
        var draft = model.draft
        draft.setLocal(action, longPress: longPress)
        model.draft = draft
    }

    @Test func bothSlotsSaveAndReload() throws {
        try usingStore { model, store in
            set(model, app)
            #expect(model.draft.title == "Secret", "A blank key takes the app's name")
            set(model, play, longPress: true)
            #expect(model.canSave)
            model.saveDraft()
            #expect(!model.isDirty)

            let reopened = EditorModel(store: store)
            #expect(reopened.selectedEntry?.action == .local(app))
            #expect(reopened.selectedEntry?.longAction == .local(play))
            #expect(reopened.draft.isValid, "A missing target can still be edited")
        }
    }

    @Test func suggestionsNeverReplaceTheUsersName() throws {
        try usingStore { model, _ in
            set(model, app)
            set(model, play)
            #expect(model.draft.title == MediaAction.playPause.title)
            model.draft.title = "내 키"
            set(model, .url("https://example.com"))
            #expect(model.draft.title == "내 키")
        }
    }

    @Test func unfinishedAddressBlocksSavingAndKeepsTheSavedKey() throws {
        for longPress in [false, true] {
            try usingStore { model, store in
                set(model, .url("https://example.com"), longPress: longPress)
                model.saveDraft()
                let saved = try store.load()

                set(model, .url(""), longPress: longPress)
                #expect(model.isDirty && !model.canSave)
                model.saveDraft()
                let stored = try store.load()
                #expect(stored == saved)
                #expect(model.draft.boundAction(longPress: longPress) == .local(.url("")), "Input is kept")

                // The input also survives looking at another key.
                model.select(1)
                model.select(0)
                #expect(!model.canSave)
                model.revertDraft()
                #expect(model.draft.boundAction(longPress: longPress) == .local(.url("https://example.com")))
            }
        }
    }

    @Test func pickedItemsMustFitTheirKind() {
        let bundle = URL(filePath: "/Applications/Example.app", directoryHint: .isDirectory)
        let file = URL(filePath: "/a/메모 1.txt", directoryHint: .notDirectory)
        let folder = URL(filePath: "/a/자료", directoryHint: .isDirectory)
        #expect(LocalKind.app.action(for: bundle) == .app("/Applications/Example.app"))
        #expect(LocalKind.file.action(for: file) == .file("/a/메모 1.txt"))
        #expect(LocalKind.folder.action(for: folder) == .folder("/a/자료"))
        #expect(LocalKind.app.action(for: file) == nil)
        #expect(LocalKind.file.action(for: bundle) == nil)
        #expect(LocalKind.folder.action(for: bundle) == nil)
        for kind in LocalKind.allCases {
            #expect(URL(string: "https://example.com/Example.app").flatMap(kind.action) == nil)
        }
    }

    @Test func onlyAUsablePickReplacesTheSavedTarget() throws {
        for longPress in [false, true] {
            try usingStore { model, _ in
                set(model, app, longPress: longPress)
                model.draft.title = "내 키"
                model.saveDraft()
                let pick = LocalPick(.file("/a/b.txt"), longPress: longPress, in: model)
                for state in [LocalPath.State.missing, .unsupported] {
                    model.assign(pick, state: state)
                    #expect(!model.isDirty && LocalKind.file.notice(for: state) != nil)
                }
                #expect(model.draft.boundAction(longPress: longPress) == .local(app))
                model.assign(pick, state: .usable)
                #expect(model.draft.boundAction(longPress: longPress) == .local(.file("/a/b.txt")))
                #expect(model.canSave && LocalKind.file.notice(for: .usable) == nil)
            }
        }
    }

    @Test func latePickNeverReplacesANewerChoice() throws {
        try usingStore { model, _ in
            let pick = LocalPick(app, longPress: false, in: model)
            model.select(1)
            model.assign(pick, state: .usable)
            #expect(!model.isDirty)
            model.select(0)
            #expect(!model.isDirty)
            set(model, play)
            model.assign(pick, state: .usable)
            #expect(model.draft.action == .local(play))
        }
    }

    @Test func targetsAreCheckedOffTheMainThread() async {
        let state = await app.targetState { _ in pthread_main_np() == 0 ? .usable : .unsupported }
        #expect(state == .usable)
    }

    @Test func oldTimingAsksFirstWithoutShowingThePath() throws {
        try usingStore(common: false) { model, store in
            set(model, play)
            set(model, app, longPress: true)
            model.saveDraft()
            let text = try #require(model.timingComparison)
            #expect(!text.contains("Secret") && !text.contains("Missing-ColaDeck"))
            let unsaved = try store.load()
            #expect(unsaved.slots(model.page)[0] == nil)
            model.confirmTimingChange()
            let saved = try store.load()
            #expect(saved.usesCommonTiming)
            #expect(saved.slots(model.page)[0]?.longAction == .local(app))
        }
    }

    @Test func lockedPreviewOffersNothingToRun() throws {
        try usingStore(allowingExposure: true) { model, _ in
            set(model, play)
            set(model, app, longPress: true)
            model.draft.visible = true
            model.saveDraft()
            #expect(model.setPageLocked(model.page, enabled: true))
            model.activeProfile = .locked
            #expect(model.selectedEntry?.action != nil)
            let page = model.page
            for longPress in [false, true] {
                #expect(!model.linkOpens(0, longPress: longPress))
                model.follow(0, longPress: longPress)
            }
            #expect(model.page == page && !model.canGoBack)
        }
    }
}

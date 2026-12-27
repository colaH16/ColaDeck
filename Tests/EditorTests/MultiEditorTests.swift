import Foundation
import Testing
import DeckCore
@testable import ColaDeck

/// The library of multi-actions and its links, as edited through the model. No step is ever run.
@MainActor
struct MultiEditorTests {
    private func usingStore(_ check: (EditorModel, BoardStore) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BoardStore(url: folder.appending(path: "board.json"))
        try store.save(Board(first: []))
        try check(EditorModel(store: store), store)
    }

    private func list(_ name: String = "회의", ending last: MultiCommand = .delay(5)) -> MultiAction {
        MultiAction(name: name, steps: [MultiStep(command: .local(.media(.mute), wait: false)), MultiStep(command: last)])
    }

    private func add(_ list: MultiAction, to model: EditorModel) {
        #expect(model.saveMulti(list, replacing: nil))
    }

    private func link(_ list: MultiAction, in model: EditorModel, at index: Int, longPress: Bool = false) {
        model.select(index)
        #expect(model.linkMulti(list.id, at: MultiSlotLink(longPress: longPress, in: model)))
        model.saveDraft()
        #expect(!model.isDirty)
    }

    // MARK: Library

    // AC-064. Keep both old and new openers through a board save and step edits.
    @Test func webAppShortcutAndQuitSurviveEditingAlongsideLegacySteps() throws {
        try usingStore { model, store in
            let target = AppTarget(path: "/Missing/Portal.app",
                                   bundleID: "com.apple.Safari.WebApp.00000000-0000-4000-8000-000000000001",
                                   identity: "fixture", isWebApp: true)
            let legacy = MultiStep(command: .local(.app("/Missing/Example.app"), wait: false))
            let open = MultiStep(command: .local(.openApp(target), wait: true))
            let chord = ShortcutChord(keyCode: 40, modifiers: .command)
            let send = MultiStep(command: .shortcut(chord, openedBy: open.id))
            let quit = MultiStep(command: .local(.quit(target), wait: false))
            let list = MultiAction(name: "웹 앱", steps: [legacy, open, send, quit])
            var edit = MultiListEdit(editing: list)
            #expect(edit.problem(in: model.layout) == nil)
            add(list, to: model)
            link(list, in: model, at: 2)
            let keys = model.slots
            var draft = MultiStepDraft(open)
            draft.wait = false
            let changed = try #require(draft.step(earlier: [legacy], board: model.layout))
            edit.apply(changed)
            #expect(edit.problem(in: model.layout) == nil)
            #expect(model.saveMulti(edit.result, replacing: list))
            #expect(model.slots == keys)
            let saved = try store.load()
            #expect(saved.multi(list.id)?.steps == [legacy, changed, send, quit])
            edit.apply(MultiStep(id: open.id, command: quit.command))
            #expect(edit.problem(in: saved) == .step(index: 2, .missingApp))
        }
    }

    @Test func unusedListsAreStoredEditedAndDeleted() throws {
        try usingStore { model, store in
            #expect(model.newMultiName == "새 다중 동작")
            let first = list(model.newMultiName)
            add(first, to: model)
            #expect(model.newMultiName == "새 다중 동작 2")
            try #expect(store.load().multis == [first])

            var edited = first
            edited.name = "방송"
            #expect(model.saveMulti(edited, replacing: first))
            try #expect(store.load().multis == [edited] && model.multiUsage(first.id).isEmpty)

            model.deleteMulti(first.id)
            #expect(model.status.kind == .success)
            try #expect(store.load().multis.isEmpty)
        }
    }

    @Test func oneEditReachesBothGesturesWithoutTouchingTheKeys() throws {
        try usingStore { model, store in
            let shared = list()
            add(shared, to: model)
            link(shared, in: model, at: 2)
            link(shared, in: model, at: 7, longPress: true)
            #expect(model.multiUsage(shared.id) == ["페이지 1 · 3번 키 · 짧게 누르기", "페이지 1 · 8번 키 · 길게 누르기"])
            let keys = model.slots
            #expect(keys[2]?.tile.title == "회의" && keys[2]?.tile.symbol == MultiAction.symbol)

            var edited = shared
            edited.name = "새 회의"
            edited.steps.append(MultiStep(command: .discord(.unmute)))
            #expect(edited.sensitive && !shared.sensitive)
            #expect(model.saveMulti(edited, replacing: shared))
            #expect(model.status.text.contains("2곳"))
            #expect(model.slots == keys)
            try #expect(store.load().multi(shared.id) == edited)
        }
    }

    @Test func staleOrInvalidEditsChangeNothing() throws {
        try usingStore { model, store in
            let first = list()
            add(first, to: model)
            var newer = first
            newer.name = "먼저 저장"
            #expect(model.saveMulti(newer, replacing: first))
            let before = model.layout

            var late = first
            late.name = "늦은 저장"
            #expect(!model.saveMulti(late, replacing: first) && model.status.kind == .warning)
            #expect(!model.saveMulti(late, replacing: nil))
            var short = newer
            short.steps.removeLast()
            #expect(!model.saveMulti(short, replacing: newer) && model.status.kind == .failure)
            #expect(model.saveMulti(newer, replacing: newer) && model.status.kind == .info)

            model.deleteMulti(first.id)
            #expect(!model.saveMulti(late, replacing: newer)) // A deleted list never comes back by itself.
            #expect(before.multis == [newer] && model.layout.multis.isEmpty)
            try #expect(store.load() == model.layout)
        }
    }

    @Test func usedListsCannotBeDeletedAndUnsavedLinksAreDropped() throws {
        try usingStore { model, _ in
            let used = list("사용"), unused = list("미사용")
            add(used, to: model)
            add(unused, to: model)
            link(used, in: model, at: 1)
            let before = model.layout
            model.deleteMulti(used.id)
            #expect(model.layout == before && model.status.kind == .failure)

            model.select(3)
            model.draft.title = "입력 중"
            #expect(model.linkMulti(unused.id, at: MultiSlotLink(longPress: false, in: model)))
            model.select(4)
            model.draft.title = "다른 입력"
            model.deleteMulti(unused.id)
            #expect(model.draft.title == "다른 입력")
            model.select(3)
            #expect(model.draft.title == "입력 중" && model.draft.action == nil)
        }
    }

    @Test func outsideChangesAndTheLockedPreviewBlockSaving() throws {
        try usingStore { model, store in
            model.activeProfile = .locked
            #expect(!model.saveMulti(list(), replacing: nil))
            model.activeProfile = .normal

            model.draft.title = "입력 중"
            var other = model.layout
            try other.saveMulti(list("다른 곳"))
            try store.save(other)
            #expect(!model.saveMulti(list(), replacing: nil))
            #expect(model.isProtected && model.draft.title == "입력 중")
            try #expect(store.load() == other)
        }
    }

    // MARK: Links

    @Test func copyHereChangesOnlyOneGesture() throws {
        try usingStore { model, store in
            let shared = list()
            add(shared, to: model)
            link(shared, in: model, at: 1)
            link(shared, in: model, at: 1, longPress: true)
            link(shared, in: model, at: 2)
            model.select(1)
            model.draft.title = "입력 중"
            let before = model.layout
            model.copyMultiHere(longPress: false)
            #expect(model.layout == before)
            model.revertDraft()

            // Input for other keys stays as it is.
            model.select(5)
            model.draft.title = "나중에"
            model.select(1)
            model.copyMultiHere(longPress: false)
            let copy = try #require(model.layout.multis.last)
            #expect(copy.id != shared.id && copy.name == "회의 복사" && copy.steps == shared.steps)
            #expect(model.selectedEntry?.action == .multi(copy.id))
            #expect(model.selectedEntry?.longAction == .multi(shared.id))
            #expect(model.layout.multiReferences(to: shared.id).count == 2)
            #expect(model.hasDraft(at: 5))
            try #expect(store.load() == model.layout)
        }
    }

    @Test func choosingNoneUnlinksAndKeepsTheList() throws {
        try usingStore { model, _ in
            let shared = list()
            add(shared, to: model)
            for longPress in [false, true] {
                link(shared, in: model, at: 1, longPress: longPress)
                var modeSwitch = InputModeSwitch()
                model.chooseService(.unassigned, longPress: longPress, with: &modeSwitch)
                model.saveDraft()
                #expect(model.layout.multiReferences(to: shared.id).isEmpty && model.layout.multis == [shared])
            }
        }
    }

    @Test func openingTheChoiceKeepsTheKeyUntilAListIsLinked() throws {
        try usingStore { model, _ in
            let shared = list()
            add(shared, to: model)
            model.draft.title = "이동"
            model.draft.bind(.nextPage, longPress: false)
            model.saveDraft()
            var modeSwitch = InputModeSwitch()
            model.chooseService(.multi, longPress: false, with: &modeSwitch)
            #expect(modeSwitch.awaitsTarget(in: model.draft, longPress: false) && !model.isDirty)
            #expect(model.linkMulti(shared.id, at: MultiSlotLink(longPress: false, in: model)))
            #expect(!modeSwitch.awaitsTarget(in: model.draft, longPress: false))
            #expect(model.draft.title == "이동" && model.draft.action == .multi(shared.id))
        }
    }

    @Test func lateLinksNeverReachAnotherKeyOrAction() throws {
        try usingStore { model, _ in
            let shared = list()
            add(shared, to: model)
            let late = MultiSlotLink(longPress: false, in: model)
            model.select(1)
            #expect(!model.linkMulti(shared.id, at: late) && !model.isDirty)
            model.select(0)
            model.draft.bind(.nextPage, longPress: false)
            #expect(!model.linkMulti(shared.id, at: late) && model.draft.action == .nextPage)
            #expect(!model.linkMulti(UUID(), at: MultiSlotLink(longPress: false, in: model)))

            // A hold uses the whole press.
            model.draft.bind(.discord(DiscordBinding(.talk)), longPress: false)
            #expect(!model.linkMulti(shared.id, at: MultiSlotLink(longPress: true, in: model)))
        }
    }

    @Test func onlySuggestedTitlesFollowAnotherList() throws {
        try usingStore { model, _ in
            let first = list("회의"), second = list("방송")
            add(first, to: model)
            add(second, to: model)
            model.linkMulti(first.id, at: MultiSlotLink(longPress: false, in: model))
            model.linkMulti(second.id, at: MultiSlotLink(longPress: false, in: model))
            #expect(model.draft.title == "방송")
            model.draft.title = "내 키"
            model.linkMulti(first.id, at: MultiSlotLink(longPress: false, in: model))
            #expect(model.draft.title == "내 키")
        }
    }

    @Test func missingListBlocksSavingAndNamesItsGesture() throws {
        try usingStore { model, _ in
            for longPress in [false, true] {
                model.revertDraft()
                model.draft.title = "내 키"
                model.draft.bind(.multi(UUID()), longPress: longPress)
                let reason = SaveBlock.missingMulti(longPress: longPress)
                #expect(!model.canSave && model.saveBlock(awaitsAction: false) == reason)
                #expect(reason.place == .input && !reason.isNeutral)
                #expect(reason.text.contains(longPress ? "길게 누르기" : "짧게 누르기"))
            }
        }
    }

    // MARK: Folders

    @Test func listsNeverLeadBackIntoTheirOwnFolder() throws {
        try usingStore { model, _ in
            let folder = try #require(model.createFolder(name: "안"))
            let opening = list("열기", ending: .folder(folder)), plain = list("보통")
            add(opening, to: model)
            add(plain, to: model)
            #expect(model.linkableMultis.map(\.id) == [opening.id, plain.id])
            model.navigate(to: folder)
            #expect(model.linkableMultis.map(\.id) == [plain.id])

            link(plain, in: model, at: 1)
            var edit = MultiListEdit(editing: plain)
            edit.apply(MultiStep(command: .folder(folder)))
            #expect(edit.problem(in: model.layout) == .unreachableFolder)
            #expect(!model.saveMulti(edit.result, replacing: plain) && model.layout.multi(plain.id) == plain)

            // Even an unused list keeps its folder.
            model.deleteFolder(folder)
            #expect(model.layout.contains(folder) && model.status.text.contains("다중 동작"))
        }
    }
}

/// Editing the steps of one list before it is saved.
struct MultiListEditTests {
    private let board = Board(first: [])
    private let app = MultiStep(command: .local(.app("/Applications/Example.app"), wait: true))
    private let chord = ShortcutChord(keyCode: 0, modifiers: .command)

    private func editing(_ steps: [MultiStep]) -> MultiListEdit {
        MultiListEdit(editing: MultiAction(name: "목록", steps: steps))
    }

    @Test func scheduledDelaysMustFitWithinRun() {
        var steps = (0..<6).map { _ in MultiStep(command: .delay(100)) }
        steps.append(app)
        #expect(editing(steps).problem(in: board) == .delayLimit)
        steps[0].command = .delay(99)
        #expect(editing(steps).problem(in: board) == nil)
    }

    @Test func newStepsGoBeforeTheFinalMove() {
        var edit = MultiListEdit(new: "목록")
        #expect(!edit.isChanged && edit.problem(in: board) == .tooFewSteps)
        #expect(MultiListProblem.tooFewSteps.isNeutral)
        let move = MultiStep(command: .page(board.normalStart)), delay = MultiStep(command: .delay(3))
        edit.apply(app)
        edit.apply(move)
        #expect(edit.earlier(than: nil) == [app] && edit.earlier(than: move.id) == [app])
        edit.apply(delay)
        #expect(edit.steps == [app, delay, move] && edit.isChanged && edit.problem(in: board) == nil)

        var changed = delay
        changed.command = .delay(9)
        changed.continueOnFailure = true
        edit.apply(changed)
        #expect(edit.steps == [app, changed, move])
        #expect(!edit.canDuplicate(move))
        edit.duplicate(move.id)
        #expect(edit.steps.count == 3)
    }

    @Test func duplicatesGetTheirOwnIDAndTheLimitHolds() {
        var edit = editing([MultiStep(command: .delay(1), continueOnFailure: true), app])
        let first = edit.steps[0]
        edit.duplicate(first.id)
        #expect(edit.steps[1].id != first.id && edit.steps[1].command == first.command)
        #expect(edit.steps[1].continueOnFailure && edit.steps[2] == app)
        while edit.canAdd { edit.duplicate(first.id) }
        #expect(edit.steps.count == 10 && Set(edit.steps.map(\.id)).count == 10)
        edit.duplicate(first.id)
        edit.apply(MultiStep(command: .delay(1)))
        #expect(edit.steps.count == 10 && edit.problem(in: board) == nil)
    }

    @Test func shortcutsNeedTheirAppEarlierInTheList() {
        let shortcut = MultiStep(command: .shortcut(chord, openedBy: app.id))
        var edit = editing([app, shortcut, MultiStep(command: .delay(1))])
        #expect(edit.problem(in: board) == nil)
        edit.move(from: IndexSet(integer: 0), to: 2)
        #expect(edit.steps.map(\.id).prefix(2) == [shortcut.id, app.id])
        #expect(edit.problem(in: board) == .step(index: 0, .missingApp))
        #expect(edit.stepProblem(at: 1, in: board) == nil)
        edit.shift(app.id, by: -1)
        #expect(edit.problem(in: board) == nil && !edit.isChanged)
        #expect(!edit.canShift(app.id, by: -1))
        edit.remove(app.id)
        #expect(edit.problem(in: board) == .step(index: 0, .missingApp))

        // A step that no longer opens an app does not count.
        var replaced = editing([app, shortcut])
        replaced.apply(MultiStep(id: app.id, command: .delay(1)))
        #expect(replaced.problem(in: board) == .step(index: 1, .missingApp))
    }

    @Test func missingAndMisplacedStepsAreNamed() {
        let delay = MultiStep(command: .delay(1))
        let page = MultiStep(command: .page(board.normalStart))
        #expect(editing([page, delay]).problem(in: board) == .step(index: 0, .notLast))
        let lost = [MultiStep(command: .page(UUID())), MultiStep(command: .folder(UUID()))]
        #expect(editing([delay, lost[0]]).problem(in: board) == .step(index: 1, .missingPage))
        #expect(editing([delay, lost[1]]).problem(in: board) == .step(index: 1, .missingFolder))
        #expect(editing([delay, MultiStep(command: .delay(0))]).problem(in: board) == .step(index: 1, .invalid))
        let file = MultiStep(command: .local(.file("Secret"), wait: false))
        let problem = editing([delay, file]).problem(in: board)
        #expect(problem == .step(index: 1, .invalid) && problem?.text.contains("Secret") == false)
        #expect(problem?.text.hasPrefix("2번 단계") == true)
    }

    @Test func nameIsTrimmedAndChecked() {
        var edit = editing([app, MultiStep(command: .delay(1))])
        edit.name = "  목록 "
        #expect(edit.result.name == "목록" && !edit.isChanged)
        edit.name = "  "
        #expect(edit.problem(in: board) == .missingName)
        edit.name = String(repeating: "가", count: 200)
        #expect(edit.problem(in: board) == .nameTooLong)
    }

    @Test func deviceNoticesDependOnTheConnection() {
        let server = UUID()
        func notice(_ current: UUID?, ready: Bool = true, isKnown: Bool = true) -> String? {
            MultiListEdit.deviceNotice(server: server, current: current, ready: ready, isKnown: isKnown)
        }
        #expect(notice(server) == nil)
        let problems = [notice(nil), notice(UUID()), notice(server, ready: false), notice(server, isKnown: false)]
        #expect(problems.allSatisfy { $0 != nil } && Set(problems).count == 4)
    }
}

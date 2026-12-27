import Foundation
import Testing
import DeckCore
@testable import ColaDeck

private extension Entry {
    func boundAction(_ longPress: Bool) -> KeyAction? { longPress ? longAction : action }
}

/// The input tab: read only by default, and only explicit choices change what a key does.
@MainActor
struct InputTabTests {
    private let server = UUID()

    /// Only with `allowingExposure` may a save open a page to the lock screen.
    private func usingStore(allowingExposure: Bool = false,
                            _ check: (EditorModel, BoardStore) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BoardStore(url: folder.appending(path: "board.json"))
        try store.save(Board(first: []))
        try check(EditorModel(store: store, confirmPageExposure: { _ in allowingExposure }), store)
    }

    private var sensor: KeyDisplay {
        KeyDisplay(kind: .sensor, serverID: server, entityID: "sensor.room_temperature")
    }

    /// Saves a folder or page key that also shows a sensor while locked.
    private func saveNavigationKey(_ kind: KeyKind, in model: EditorModel) throws -> Entry {
        model.chooseKind(kind)
        model.draft.display = sensor
        model.setDisplayShownWhileLocked(true)
        model.saveDraft()
        let entry = try #require(model.selectedEntry)
        #expect(entry.kind == kind && entry.display?.showLocked == true && !model.isDirty)
        return entry
    }

    /// Opens the page to the lock screen with a visible key at 14, so that hiding another key leaves it open.
    private func openPageToLockScreen(in model: EditorModel) {
        let index = model.selection
        model.select(14)
        model.draft.title = "보임"
        model.draft.visible = true
        model.saveDraft()
        #expect(model.setPageLocked(model.page, enabled: true))
        model.select(index)
    }

    /// Like `saveNavigationKey`, but the key also shows while locked: a folder gets a visible key, and the
    /// page is opened to the lock screen. Needs a model that allows this.
    private func saveVisibleNavigationKey(_ kind: KeyKind, in model: EditorModel) throws -> Entry {
        _ = try saveNavigationKey(kind, in: model)
        if kind == .folder {
            model.follow(0)
            model.select(1)
            model.draft.title = "안쪽 키"
            model.draft.visible = true
            model.saveDraft()
            model.goBack()
        }
        let entry = try #require(model.selectedEntry)
        #expect(entry.kind == kind && entry.visible && entry.display?.showLocked == true && !model.isDirty)
        #expect(model.layout.slots(model.page, locked: true)[0] == nil) // The page is still off.
        #expect(model.setPageLocked(model.page, enabled: true))
        #expect(model.selectedEntry == entry && !model.isDirty)
        #expect(model.layout.slots(model.page, locked: true)[0] == entry)
        return entry
    }

    // MARK: Regular keys

    @Test func emptyKeyIsReadOnlyAndClicksMayStayEmpty() throws {
        try usingStore { model, store in
            var modeSwitch = InputModeSwitch()
            #expect(modeSwitch.choice(for: model.draft) == .readOnly)

            model.chooseInput(.press, with: &modeSwitch)
            #expect(modeSwitch.choice(for: model.draft) == .press && !modeSwitch.isPending(for: model.draft))
            #expect(!model.isDirty)
            model.draft.title = "메모"
            #expect(model.canSave && !model.removesSavedInputs)
            model.saveDraft()
            let saved = try #require(try store.load().slots(model.page)[0])
            #expect(saved.action == nil && saved.longAction == nil)

            // A hold needs its action first.
            model.chooseInput(.hold, with: &modeSwitch)
            #expect(modeSwitch.isPending(for: model.draft) && !model.isDirty)
            model.chooseInput(.readOnly, with: &modeSwitch)
            #expect(modeSwitch == InputModeSwitch() && !model.isDirty)
        }
    }

    @Test func eachClickCanBeChosenAlone() throws {
        for longPress in [false, true] {
            try usingStore { model, store in
                var modeSwitch = InputModeSwitch()
                model.chooseInput(.press, with: &modeSwitch)
                var draft = model.draft
                draft.title = "이동"
                draft.bind(.nextPage, longPress: longPress)
                model.draft = draft
                #expect(model.draft.inputChoice == .press && !modeSwitch.isPending(for: model.draft))
                model.saveDraft()
                let saved = try #require(try store.load().slots(model.page)[0])
                #expect(saved.boundAction(longPress) == .nextPage)
                #expect(saved.boundAction(!longPress) == nil)
            }
        }
    }

    @Test func readOnlyRemovesInputsButKeepsTheDisplay() throws {
        try usingStore { model, store in
            var mute = DiscordBinding(.mute)
            mute.muteWhileLocked = true
            var draft = TileDraft(title: "조명", symbol: "bolt.fill", colorIndex: 4)
            draft.visible = true
            draft.action = .ha(HABinding(serverID: server, entityID: "light.a", controlLocked: true))
            draft.longAction = .discord(mute)
            draft.cancelOverride = true
            draft.display = sensor
            model.draft = draft
            model.setDisplayShownWhileLocked(true)
            model.saveDraft()
            let saved = try #require(model.selectedEntry)
            #expect(saved.action != nil && saved.longAction != nil && saved.cancelOverride == true)
            #expect(saved.display?.showLocked == true)
            let layout = model.layout

            var expected = TileDraft(entry: saved)
            expected.action = nil
            expected.longAction = nil
            expected.cancelOverride = nil
            var modeSwitch = InputModeSwitch()
            model.chooseInput(.readOnly, with: &modeSwitch)
            #expect(model.draft == expected && model.removesSavedInputs && model.canSave)
            #expect(model.layout == layout)
            #expect(try store.load() == layout)
            modeSwitch.settle(from: .press, to: .readOnly, isEdited: model.isDirty)
            #expect(modeSwitch.choice(for: model.draft) == .readOnly)

            modeSwitch.reset()
            model.revertDraft()
            #expect(model.draft == TileDraft(entry: saved) && modeSwitch.choice(for: model.draft) == .press)

            model.chooseInput(.readOnly, with: &modeSwitch)
            model.saveDraft()
            let stored = try #require(try store.load().slots(model.page)[0])
            #expect(stored.action == nil && stored.longAction == nil && stored.cancelOverride == nil)
            #expect(stored.display == saved.display && stored.tile == saved.tile && stored.visible)
            #expect(!model.removesSavedInputs)
        }
    }

    @Test func lockedPreviewCannotChangeInputs() throws {
        try usingStore(allowingExposure: true) { model, _ in
            model.draft.title = "이동"
            model.draft.visible = true
            model.draft.action = .nextPage
            model.saveDraft()
            #expect(model.setPageLocked(model.page, enabled: true))
            let layout = model.layout
            model.activeProfile = .locked
            var modeSwitch = InputModeSwitch()
            for choice in InputChoice.allCases {
                model.chooseInput(choice, with: &modeSwitch)
            }
            #expect(modeSwitch == InputModeSwitch())
            #expect(model.draft.action == .nextPage && model.layout == layout)
        }
    }

    // MARK: Switch state

    @Test func removingTheLastActionKeepsTheClickEditorOpen() {
        let empty = TileDraft.blank
        var edited = InputModeSwitch()
        edited.settle(from: .press, to: .readOnly, isEdited: true)
        #expect(edited.choice(for: empty) == .press && !edited.isPending(for: empty))

        // A revert or a cleared key goes back to what the key is.
        var reverted = InputModeSwitch()
        reverted.settle(from: .press, to: .readOnly, isEdited: false)
        #expect(reverted.choice(for: empty) == .readOnly)
    }

    @Test func openedServicesWaitForTheirTarget() {
        var draft = TileDraft.blank
        var modeSwitch = InputModeSwitch()
        modeSwitch.request(.press, for: draft)
        modeSwitch.open(.ha, longPress: false)
        #expect(modeSwitch.awaitsTarget(in: draft, longPress: false))
        #expect(!modeSwitch.awaitsTarget(in: draft, longPress: true))
        #expect(modeSwitch.isUnfinished(for: draft) && !modeSwitch.isPending(for: draft))

        draft.action = .nextPage // Still the previous action.
        #expect(modeSwitch.awaitsTarget(in: draft, longPress: false))
        draft.action = .ha(HABinding(serverID: server, entityID: "light.a"))
        #expect(!modeSwitch.isUnfinished(for: draft))

        modeSwitch.open(.unassigned, longPress: false)
        modeSwitch.open(.obs, longPress: true)
        #expect(!modeSwitch.awaitsTarget(in: draft, longPress: false))
        #expect(modeSwitch.awaitsTarget(in: draft, longPress: true))
        modeSwitch.request(.readOnly, for: draft)
        #expect(modeSwitch.service(longPress: false) == nil && modeSwitch.service(longPress: true) == nil)
    }

    // MARK: Folder and page keys

    @Test(arguments: [KeyKind.folder, .previous, .next])
    func displayEditsNeverConvertNavigationKeys(kind: KeyKind) throws {
        try usingStore { model, store in
            let saved = try saveNavigationKey(kind, in: model)
            let expected: KeyAction?
            switch kind {
            case .folder: expected = saved.child.map(KeyAction.folder)
            case .previous: expected = .previousPage
            default: expected = .nextPage
            }
            #expect(expected != nil && model.draft.shownAction(longPress: false) == expected)
            #expect(model.draft.shownAction(longPress: true) == nil)

            var modeSwitch = InputModeSwitch()
            #expect(modeSwitch.choice(for: model.draft) == .press)
            model.chooseInput(.press, with: &modeSwitch)
            #expect(!model.isDirty && !model.hidesFormerNavigationKey)

            model.draft.title = "새 이름"
            model.saveDraft()
            var renamed = saved
            renamed.tile.title = "새 이름"
            #expect(try store.load().slots(model.page)[0] == renamed)
        }
    }

    @Test(arguments: [KeyKind.folder, .previous, .next])
    func addingALongPressConvertsWithoutLockPermission(kind: KeyKind) throws {
        try usingStore(allowingExposure: true) { model, store in
            let saved = try saveNavigationKey(kind, in: model)
            openPageToLockScreen(in: model)
            let tap = model.draft.shownAction(longPress: false)
            var draft = model.draft
            draft.becomeRegular()
            #expect(draft.shownAction(longPress: false) == tap)
            draft.bind(.obs(.launch), longPress: true)
            model.draft = draft
            #expect(model.draft.kind == .regular && !model.draft.visible && model.hidesFormerNavigationKey)
            #expect(model.draft.display == sensor)
            #expect(model.selectedEntry == saved)

            model.saveDraft()
            let board = try store.load()
            let stored = try #require(board.slots(model.page)[0])
            #expect(stored.kind == .regular && stored.action == tap && stored.longAction == .obs(.launch))
            #expect(stored.child == nil && !stored.visible)
            let shown = board.slots(model.page, locked: true)
            #expect(shown[0] == nil && shown[14] != nil) // Hidden by itself, not by its page.
            if let child = saved.child { #expect(board.references(to: child).count == 1) }
        }
    }

    @Test(arguments: [KeyKind.folder, .previous, .next])
    func holdConvertsOnlyWithItsAction(kind: KeyKind) throws {
        try usingStore(allowingExposure: true) { model, _ in
            let saved = try saveVisibleNavigationKey(kind, in: model)
            var modeSwitch = InputModeSwitch()
            model.chooseInput(.hold, with: &modeSwitch)
            #expect(model.draft == TileDraft(entry: saved) && !model.isDirty)
            #expect(modeSwitch.isPending(for: model.draft))

            var draft = model.draft
            let accepted = draft.chooseDiscord(.talk, mode: .hold, longPress: false)
            #expect(accepted)
            model.draft = draft
            modeSwitch.settle(from: .press, to: model.draft.inputChoice, isEdited: model.isDirty)
            #expect(modeSwitch == InputModeSwitch() && model.draft.inputChoice == .hold)
            #expect(model.draft.kind == .regular && model.draft.child == nil && !model.draft.visible)
            #expect(model.draft.action == .discord(DiscordBinding(.talk)) && model.draft.longAction == nil)
            #expect(model.draft.display == sensor && model.selectedEntry == saved)
        }
    }

    @Test(arguments: [KeyKind.folder, .previous, .next])
    func unfinishedChoicesNeverConvertNavigationKeys(kind: KeyKind) throws {
        try usingStore(allowingExposure: true) { model, store in
            let saved = try saveVisibleNavigationKey(kind, in: model)
            var modeSwitch = InputModeSwitch()
            for service in [ActionService.ha, .discord, .obs, .folder, .local(.app), .local(.url)] {
                for longPress in [false, true] {
                    model.chooseService(service, longPress: longPress, with: &modeSwitch)
                    let isCurrent = kind == .folder && service == .folder && !longPress
                    #expect(modeSwitch.awaitsTarget(in: model.draft, longPress: longPress) == !isCurrent)
                    #expect(!model.isDirty)
                }
            }
            model.chooseInput(.hold, with: &modeSwitch)
            model.chooseInput(.press, with: &modeSwitch)
            #expect(modeSwitch == InputModeSwitch() && !model.isDirty)

            model.chooseService(.ha, longPress: false, with: &modeSwitch)
            model.draft.title = "새 이름"
            model.saveDraft()
            var renamed = saved
            renamed.tile.title = "새 이름"
            let board = try store.load()
            #expect(board.slots(model.page)[0] == renamed)
            #expect(board.slots(model.page, locked: true)[0] == renamed)
        }
    }

    @Test func choosingTheCurrentActionAgainChangesNothing() throws {
        let services: [(KeyKind, ActionService)] = [(.previous, .previousPage), (.next, .nextPage)]
        for (kind, service) in services {
            try usingStore(allowingExposure: true) { model, _ in
                _ = try saveVisibleNavigationKey(kind, in: model)
                var modeSwitch = InputModeSwitch()
                model.chooseService(.obs, longPress: false, with: &modeSwitch)
                model.chooseService(service, longPress: false, with: &modeSwitch)
                model.chooseService(.discord, longPress: true, with: &modeSwitch)
                model.chooseService(.unassigned, longPress: true, with: &modeSwitch)
                #expect(modeSwitch == InputModeSwitch() && !model.isDirty)

                // The other direction and an explicit removal are real changes.
                model.chooseService(.unassigned, longPress: false, with: &modeSwitch)
                #expect(model.draft.kind == .regular && model.draft.action == nil && !model.draft.visible)
                model.revertDraft()
                model.chooseService(kind == .next ? .previousPage : .nextPage, longPress: false, with: &modeSwitch)
                #expect(model.draft.kind == .regular && model.draft.action != nil && !model.draft.visible)
            }
        }
    }

    @Test func folderKeyKeepsItsKindForAnotherFolderButNotForALongPress() throws {
        try usingStore(allowingExposure: true) { model, _ in
            let saved = try saveVisibleNavigationKey(.folder, in: model)
            let child = try #require(saved.child)
            let other = try #require(model.createFolder(name: "다른 폴더"))
            model.draft.bind(.folder(child), longPress: false)
            model.draft.bind(nil, longPress: true)
            #expect(!model.isDirty)

            model.draft.bind(.folder(other), longPress: false)
            #expect(model.draft.kind == .folder && model.draft.child == other && model.draft.action == nil)
            #expect(model.draft.display?.showLocked == true)

            model.revertDraft()
            model.draft.bind(.folder(other), longPress: true)
            #expect(model.draft.kind == .regular && model.draft.child == nil && !model.draft.visible)
            #expect(model.draft.action == .folder(child) && model.draft.longAction == .folder(other))
            #expect(model.draft.display == sensor)
        }
    }

    @Test func pickedFileConvertsAPageKeyOnlyWhenUsable() throws {
        for longPress in [false, true] {
            try usingStore(allowingExposure: true) { model, _ in
                _ = try saveVisibleNavigationKey(.next, in: model)
                let file = LocalAction.file("/a/b.txt")
                let pick = LocalPick(file, longPress: longPress, in: model)
                model.assign(pick, state: .missing)
                #expect(!model.isDirty)
                model.assign(pick, state: .usable)
                #expect(model.draft.kind == .regular)
                #expect(model.draft.boundAction(longPress: longPress) == .local(file))
                let kept: KeyAction? = longPress ? .nextPage : nil
                #expect(model.draft.boundAction(longPress: !longPress) == kept)
            }
        }
    }

    // MARK: Returning from read only

    @Test(arguments: [KeyKind.folder, .previous, .next])
    func returningFromReadOnlyRestoresNavigationKeys(kind: KeyKind) throws {
        try usingStore(allowingExposure: true) { model, _ in
            let saved = try saveVisibleNavigationKey(kind, in: model)
            var modeSwitch = InputModeSwitch()
            model.chooseInput(.readOnly, with: &modeSwitch)
            #expect(model.draft.kind == .regular && model.isDirty)
            model.chooseInput(.press, with: &modeSwitch)
            #expect(model.draft == TileDraft(entry: saved) && !model.isDirty)
        }
    }

    /// A visible key whose inputs and display all have a lock permission.
    private func enterPermittedKey(in model: EditorModel) {
        var draft = TileDraft(title: "조명", symbol: "bolt.fill", colorIndex: 4)
        draft.visible = true
        draft.action = .ha(HABinding(serverID: server, entityID: "light.a", controlLocked: true))
        draft.longAction = .discord(DiscordBinding(.mute, muteWhileLocked: true))
        draft.cancelOverride = true
        draft.display = sensor
        model.draft = draft
        model.setDisplayShownWhileLocked(true)
    }

    @Test func returningFromReadOnlyRestoresUnsavedInputs() throws {
        try usingStore { model, _ in
            enterPermittedKey(in: model)
            var expected = model.draft
            #expect(expected.ha?.controlLocked == true && expected.display?.showLocked == true)
            var modeSwitch = InputModeSwitch()
            model.chooseInput(.readOnly, with: &modeSwitch)
            #expect(model.draft.action == nil && model.draft.longAction == nil)
            model.draft.title = "새 이름"
            model.chooseInput(.press, with: &modeSwitch)
            expected.title = "새 이름"
            #expect(model.draft == expected)
        }
    }

    @Test func editingOnlyBackgroundKeepsRestoredInputPermissions() throws {
        try usingStore { model, _ in
            enterPermittedKey(in: model)
            model.draft.appBackground = AppBackground(target: AppTarget(path: "/A.app", bundleID: "test.a", identity: "a"))
            model.draft.appBackground?.showLocked = true
            let expected = model.draft
            var modeSwitch = InputModeSwitch()
            model.chooseInput(.readOnly, with: &modeSwitch)
            model.draft.appBackground?.running = 0x012345
            model.chooseInput(.press, with: &modeSwitch)
            #expect(model.draft.action == expected.action && model.draft.longAction == expected.longAction)
            #expect(model.draft.appBackground?.showLocked == true)
            #expect(model.draft.appBackground?.running == 0x012345)
            model.chooseInput(.readOnly, with: &modeSwitch)
            model.draft.appBackground?.target = AppTarget(path: "/B.app", bundleID: "test.b", identity: "b")
            model.chooseInput(.press, with: &modeSwitch)
            #expect(model.draft.action == expected.action && model.draft.longAction == expected.longAction)
            #expect(model.draft.appBackground?.showLocked == false)
        }
    }

    @Test func hidingTheKeyMeanwhileWithdrawsRestoredPermissions() throws {
        try usingStore { model, _ in
            enterPermittedKey(in: model)
            var modeSwitch = InputModeSwitch()
            model.chooseInput(.readOnly, with: &modeSwitch)
            model.draft.visible = false
            model.draft.visible = true
            model.chooseInput(.press, with: &modeSwitch)
            #expect(model.draft.action == .ha(HABinding(serverID: server, entityID: "light.a")))
            #expect(model.draft.longAction == .discord(DiscordBinding(.mute)))
            #expect(model.draft.visible && model.draft.display == sensor)
        }
    }

    @Test func holdReturnsOnlyToHold() throws {
        try usingStore { model, _ in
            let talk = KeyAction.discord(DiscordBinding(.talk))
            model.draft.title = "말하기"
            model.draft.bind(talk, longPress: false)
            var modeSwitch = InputModeSwitch()
            model.chooseInput(.readOnly, with: &modeSwitch)
            model.chooseInput(.press, with: &modeSwitch)
            #expect(model.draft.action == nil && !modeSwitch.isPending(for: model.draft))
            model.chooseInput(.hold, with: &modeSwitch)
            #expect(model.draft.action == talk && !modeSwitch.isPending(for: model.draft))

            // A newer choice replaces what was removed.
            model.chooseInput(.readOnly, with: &modeSwitch)
            model.draft.bind(.nextPage, longPress: false)
            model.draft.bind(nil, longPress: false)
            model.restoreInputs(of: .hold)
            #expect(model.draft.action == nil)
        }
    }

    @Test func removedInputsNeverComeBackLater() throws {
        let endings: [@MainActor (EditorModel) -> Void] = [
            { $0.saveDraft() },
            { $0.revertDraft() },
            { $0.select(1); $0.select(0) },
            { $0.activeProfile = .locked; $0.activeProfile = .normal },
            { $0.reload() },
            { $0.clearSelection() }
        ]
        for end in endings {
            try usingStore { model, _ in
                model.draft.title = "메모"
                model.saveDraft()
                model.draft.title = "이동"
                model.draft.bind(.nextPage, longPress: false)
                var modeSwitch = InputModeSwitch()
                model.chooseInput(.readOnly, with: &modeSwitch)
                end(model)
                model.restoreInputs(of: .press)
                #expect(model.draft.action == nil)
            }
        }
    }

    // MARK: Replaced keys

    /// The inspector ends an unfinished switch when this changes, even if the selection does not.
    @Test func droppingOntoTheSelectionStartsOver() throws {
        try usingStore { model, _ in
            model.draft.title = "이동"
            model.draft.bind(.nextPage, longPress: false)
            model.saveDraft()
            model.select(4)
            let revision = model.slotRevision
            #expect(!model.acceptDrop(["external"], at: 4))
            #expect(model.slotRevision == revision)
            #expect(model.acceptDrop([model.dragPayload(for: 0)], at: 4))
            #expect(model.selection == 4 && model.draft.action == .nextPage)
            #expect(model.slotRevision != revision)

            let dropped = model.slotRevision
            model.draft.title = "새 이름"
            model.saveDraft()
            #expect(model.slotRevision == dropped) // Still the same key.
            model.reload()
            #expect(model.slotRevision != dropped)
        }
    }

    @Test func readOnlyFolderKeyCanBeReverted() throws {
        try usingStore { model, _ in
            let saved = try saveNavigationKey(.folder, in: model)
            let child = try #require(saved.child)
            var modeSwitch = InputModeSwitch()
            model.chooseInput(.readOnly, with: &modeSwitch)
            #expect(model.draft.kind == .regular && model.draft.action == nil && model.draft.child == nil)
            #expect(model.draft.display == sensor && model.removesSavedInputs)
            #expect(model.selectedEntry == saved)

            model.revertDraft()
            #expect(model.draft == TileDraft(entry: saved))

            modeSwitch.reset()
            model.chooseInput(.readOnly, with: &modeSwitch)
            model.saveDraft()
            #expect(model.selectedEntry?.kind == .regular && model.selectedEntry?.action == nil)
            #expect(model.layout.contains(child)) // Only the link is gone.
        }
    }

    @Test func backKeyStaysProtected() throws {
        try usingStore { model, _ in
            let folder = try #require(model.createFolder(name: "폴더"))
            model.navigate(to: folder)
            let before = model.draft
            #expect(before.kind == .back)
            var modeSwitch = InputModeSwitch()
            for choice in InputChoice.allCases {
                model.chooseInput(choice, with: &modeSwitch)
            }
            #expect(model.draft == before && !model.isDirty && modeSwitch == InputModeSwitch())

            var draft = before
            draft.removeInputs()
            draft.becomeRegular()
            #expect(draft == before)
        }
    }
}

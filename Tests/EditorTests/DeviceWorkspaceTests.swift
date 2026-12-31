import DeckCore
import Foundation
import SwiftUI
import Testing
@testable import ColaDeck

// AC-070. Both editors on temporary files. No window, alert, device or service is used.
@MainActor
struct DeviceWorkspaceTests {
    private func using(prepare: (URL) throws -> Void = { _ in },
                       _ check: (EditorWorkspace) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try BoardStore(url: root.appending(path: "board.json")).save(Board(first: []))
        try prepare(root)
        try check(EditorWorkspace(root: root))
    }

    private func key(_ title: String, action: KeyAction? = nil, visible: Bool = false) -> Entry {
        var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 0), visible: visible)
        entry.action = action
        return entry
    }

    /// Answers in order, then cancels. Never shows an alert.
    @MainActor private final class Answers {
        var choices: [QuitGuard.Choice] = []
        private(set) var devices: [String?] = []
        private(set) var reports = 0

        func quit(_ workspace: EditorWorkspace) -> Bool {
            QuitGuard(ask: { question in
                self.devices.append(question.device)
                return self.choices.isEmpty ? .cancel : self.choices.removeFirst()
            }, confirmTiming: { _ in false }, report: { _ in self.reports += 1 })
                .allowsQuit(workspace, settings: OpenSettings(), reveal: {})
        }
    }

    // MARK: Switching

    @Test func draftsUndoAndUnfinishedChoicesStayWithTheirEditor() throws {
        try using { workspace in
            let mk2 = workspace.mk2, d200 = workspace.d200
            mk2.select(3)
            mk2.draft.title = "엠케이"
            workspace.mk2Session.modeSwitch.open(.ha, longPress: false)
            #expect(workspace.select(.d200) && workspace.current === d200)
            #expect(!d200.isDirty && d200.undoTitle == nil && !workspace.session.isUnfinished(in: d200))

            d200.select(14)
            d200.draft.title = "디이백"
            #expect(workspace.session.perform(.undo, in: d200) && !d200.hasUnsavedInput)
            #expect(mk2.draft.title == "엠케이" && mk2.selection == 3)
            #expect(workspace.session.perform(.redo, in: d200) && d200.draft.title == "디이백")

            #expect(workspace.select(.mk2) && workspace.session.isUnfinished(in: mk2))
            workspace.session.cancelSelection(in: mk2)
            #expect(workspace.session.perform(.undo, in: mk2) && !mk2.hasUnsavedInput)
            #expect(d200.draft.title == "디이백" && d200.selection == 14)
        }
    }

    @Test func compositionRecordingAndSheetsKeepTheEditor() throws {
        try using { workspace in
            let model = workspace.mk2
            var input = NavigationInput.composing
            model.navigationInput = { input }
            let nonce = model.dragNonce
            #expect(!workspace.select(.d200))
            input = .recording
            #expect(!workspace.select(.d200))
            input = .text
            model.finishTextInput = { false }
            #expect(!workspace.select(.d200) && workspace.selected == .mk2 && model.dragNonce == nonce)

            model.finishTextInput = {
                model.typeCaption("마지막", into: \.title, session: nil)
                input = .idle
                return true
            }
            workspace.mk2Session.startReview()
            #expect(!workspace.select(.d200) && !model.isDirty)
            workspace.mk2Session.dismissSheet(in: model)
            #expect(workspace.select(.d200) && model.draft.title == "마지막")
            #expect(!workspace.d200.isDirty)
        }
    }

    @Test func switchingRetiresGesturesAndPendingMoves() throws {
        try using { workspace in
            let model = workspace.mk2
            model.draft.title = "키"
            model.saveDraft()
            let nonce = model.dragNonce, payload = model.dragPayload(for: 0), scope = model.pickScope
            model.navigationInput = { .composing }
            #expect(!model.selectGridSlot(2, nonce: nonce) && model.navigationPause == .composition)
            model.navigationInput = { .idle }
            #expect(workspace.select(.d200) && workspace.select(.mk2))
            #expect(model.navigationPause == nil && model.pendingGridSelection == nil && model.pickScope != scope)
            #expect(!model.selectGridSlot(2, nonce: nonce) && model.selection == 0)
            #expect(!model.acceptDrop([payload], at: 5) && !workspace.d200.acceptDrop([payload], at: 5))
            #expect(model.tile(at: 0)?.title == "키")
        }
    }

    @Test func aDamagedBoardNeverBlocksTheOther() throws {
        for damaged in DeckGrid.allCases {
            try using(prepare: { root in
                let folder = damaged == .mk2 ? root : root.appending(path: "D200")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data("broken".utf8).write(to: folder.appending(path: "board.json"))
            }) { workspace in
                let healthy = damaged == .mk2 ? workspace.d200 : workspace.mk2
                #expect(workspace.mk2.isProtected == (damaged == .mk2))
                #expect(workspace.d200.isProtected == (damaged == .d200))
                #expect(workspace.select(.d200) && workspace.select(.mk2) && workspace.select(healthy.grid))
                healthy.draft.title = "저장됨"
                healthy.saveDraft()
                let saved = try healthy.store.load()
                #expect(saved.slots(healthy.page)[0]?.tile.title == "저장됨")
            }
        }
    }

    // MARK: Quitting

    @Test func cancellingTheSecondQuestionKeepsBothInputs() throws {
        try using { workspace in
            workspace.mk2.draft.title = "하나"
            workspace.d200.draft.title = "둘"
            workspace.select(.d200)
            let answers = Answers()
            answers.choices = [.discard, .cancel]
            let cancelled = answers.quit(workspace)
            #expect(!cancelled && answers.devices == ["프로필 2", "프로필 1"])
            #expect(workspace.mk2.draft.title == "하나" && workspace.d200.draft.title == "둘")

            answers.choices = [.saveAll, .saveAll]
            let quits = answers.quit(workspace)
            #expect(quits && !workspace.mk2.needsReview && !workspace.d200.needsReview)
            let mk2 = try workspace.mk2.store.load(), d200 = try workspace.d200.store.load()
            #expect(mk2.slots(mk2.normalStart)[0]?.tile.title == "하나")
            #expect(d200.slots(d200.normalStart)[0]?.tile.title == "둘")
        }
    }

    @Test func quittingFinishesTypingButNeverDropsAComposition() throws {
        try using { workspace in
            let model = workspace.mk2, answers = Answers()
            var input = NavigationInput.composing
            model.navigationInput = { input }
            model.finishTextInput = {
                model.typeCaption("한글", into: \.title, session: nil)
                input = .idle
                return true
            }
            let composing = answers.quit(workspace)
            #expect(!composing && answers.reports == 1 && answers.devices.isEmpty)
            input = .text
            let finish = model.finishTextInput
            model.finishTextInput = { false }
            let unfinished = answers.quit(workspace)
            #expect(!unfinished && answers.reports == 2 && answers.devices.isEmpty && !model.needsReview)
            model.finishTextInput = finish
            let typed = answers.quit(workspace)
            #expect(!typed && answers.devices == ["프로필 1"] && model.draft.title == "한글")
        }
    }

    // MARK: D200

    @Test func everyProfileCanBeLinkedWithItsDecks() throws {
        try using { workspace in
            let model = workspace.d200
            var sent: [UUID] = []
            let first = model.page
            let folder = try #require(model.createFolder(name: "폴더"))
            model.select(13)
            model.draft.title = "열기"
            model.draft.action = .folder(folder)
            model.saveDraft()
            model.onBrowse = { sent.append($0.page) }
            #expect(model.canSendBrowse && model.navigationPlace?.page == first)
            model.browseOnDoubleClick(13, nonce: model.dragNonce)
            #expect(model.page == folder && model.showsStorage && sent == [folder])
            // Following a deck sends nothing back.
            model.receiveDevicePlace(DeviceScreen.Place(session: .unlocked, page: first, path: []))
            #expect(model.page == first && model.selection == 13 && sent == [folder])

            model.navigationLinked = false
            model.browseOnDoubleClick(13, nonce: model.dragNonce)
            #expect(!model.canSendBrowse && model.page == folder && sent == [folder])
            model.receiveDevicePlace(DeviceScreen.Place(session: .unlocked, page: first, path: []))
            #expect(model.page == folder)
        }
    }

    @Test func theDeviceScreenHasFourteenKeysAndNoStorage() throws {
        var board = Board(first: [], grid: .d200)
        let root = board.normalStart
        let folder = try board.createFolder(name: "폴더")
        try board.set(key("안", visible: true), at: 1, on: folder)
        try board.set(key("보관", action: .folder(folder), visible: true), at: 14, on: root)
        try board.set(key("표시", visible: true), at: 0, on: root)
        try board.setPageLocked(root, enabled: true)
        for state in [ConsoleSession.unlocked, .locked, .unknown] {
            var screen = DeviceScreen()
            screen.transition(to: state, board: board)
            #expect(screen.entries.count == 14)
            let pressed = screen.press([14], board: board)
            let opened = screen.open(14, longPress: false, board: board)
            #expect(!pressed && !opened && screen.path.isEmpty)
        }
        #expect(LockCatalog(board).keys(on: root).map(\.index) == [0])
        #expect(LockCatalog(board).places.first { $0.id == folder }?.uses == 0)
        #expect(FolderUsage.active(of: folder, in: board).isEmpty)
        #expect(FolderUsage.saved(of: folder, in: board).count == 1)
        #expect(throws: LockPolicyError.missingKey) { try LockPolicy.plan(.visible(root, 14, false), in: board) }

        // The same key works once it is on a real position.
        try board.move(from: 14, to: 13, on: root)
        var screen = DeviceScreen()
        screen.transition(to: .unlocked, board: board)
        let opened = screen.press([13], board: board)
        #expect(opened && screen.page == folder && FolderUsage.active(of: folder, in: board).count == 1)
    }

    @Test func storageIsOnEveryUnlockedPageAndLeadsNowhere() throws {
        try using { workspace in
            let model = workspace.d200, first = model.page
            #expect(model.showsStorage && model.isStorage(14) && !model.isStorage(13) && model.slots[14] == nil)
            #expect(!workspace.mk2.showsStorage && !workspace.mk2.isStorage(14))
            let folder = try #require(model.createFolder(name: "폴더"))
            model.select(14)
            model.draft.title = "보관"
            model.draft.action = .folder(folder)
            model.saveDraft()
            #expect(model.tile(at: 14)?.title == "보관" && !model.linkOpens(14, longPress: false))
            model.browseOnDoubleClick(14, nonce: model.dragNonce)
            #expect(model.page == first)
            #expect(GridSlotStatus(model, at: 14).lockText == nil)

            model.addPage()
            #expect(model.page != first && model.showsStorage && model.slots[14] == nil)
            model.navigate(to: folder)
            #expect(model.showsStorage && model.slots[14] == nil)
            model.activeProfile = .locked
            #expect(!model.showsStorage && model.slots[14] == nil)
        }
    }

    // MARK: Geometry

    @Test func theLastKeyIsTwiceAsWideIncludingTheGap() {
        #expect(DeckGrid.d200.editorWidth(of: 13, side: 80, gap: 14) == 174)
        for index in [0, 12, 14] { #expect(DeckGrid.d200.editorWidth(of: index, side: 80, gap: 14) == 80) }
        for index in [13, 14] { #expect(DeckGrid.mk2.editorWidth(of: index, side: 80, gap: 14) == 80) }
        #expect(DeckGrid.d200.keys(inRow: 2) == [10, 11, 12, 13])
    }

    @Test func arrowsReachTheStorageAndLeaveItAgain() throws {
        for index in [4, 9, 13] { #expect(DeckSpec.neighbor(of: index, toward: .right, grid: .d200) == 14) }
        #expect(DeckSpec.neighbor(of: 14, toward: .left, grid: .d200) == 13)
        for direction in [MoveCommandDirection.right, .up, .down] {
            #expect(DeckSpec.neighbor(of: 14, toward: direction, grid: .d200) == nil)
        }
        #expect(DeckSpec.neighbor(of: 9, toward: .down, grid: .d200) == 13)
        try using { workspace in
            let model = workspace.d200
            model.select(13)
            model.draft.title = "키"
            model.saveDraft()
            let move = try #require(GridMove(model, toward: .right))
            #expect(move.target == 14 && model.moveText(move).contains("보관함"))
            #expect(model.moveKey(from: move.source, to: move.target))
            #expect(model.selection == 14 && model.slots[13] == nil && model.slots[14]?.tile.title == "키")
            model.moveSelection(.left)
            #expect(model.selection == 13)
        }
    }
}

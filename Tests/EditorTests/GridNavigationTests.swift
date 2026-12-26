import DeckCore
import Foundation
import SwiftUI
import Testing
@testable import ColaDeck

// AC-052

/// The grid by keyboard and VoiceOver, without a window, a device or speech.
@MainActor
struct GridNavigationTests {
    private func using(_ check: (EditorModel, BoardStore) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(Board(first: []))
        try check(EditorModel(store: store), store)
    }

    private func save(_ title: String, at index: Int, in model: EditorModel) {
        model.select(index)
        model.draft.title = title
        model.saveDraft()
        #expect(model.tile(at: index)?.title == title)
    }

    private func saveIcon(_ symbol: String, at index: Int, in model: EditorModel) {
        model.select(index)
        model.draft.chooseIcon(symbol, isNew: true)
        model.saveDraft()
        #expect(model.tile(at: index)?.symbol == symbol)
    }

    private func text(at index: Int, in model: EditorModel) -> String {
        GridSlotStatus(model, at: index).text(for: model.slots[index].map { KeyPreview($0) })
    }

    // MARK: Keys

    @Test func keysMapToCommands() {
        func command(_ key: KeyEquivalent, _ modifiers: SwiftUI.EventModifiers = []) -> GridCommand? {
            GridCommand(key, modifiers: modifiers, isRepeat: false)
        }
        #expect(command(.leftArrow) == .select(.left) && command(.downArrow, [.numericPad]) == .select(.down))
        #expect(command(.rightArrow, .option) == .move(.right))
        #expect(command(.downArrow, .command) == .open && command(.upArrow, .command) == .back)
        #expect(command(.return) == .activate && command(.space) == .activate)
        #expect(command(KeyEquivalent("\u{7F}")) == .clear && command(.deleteForward) == .clear)
        #expect(command(.escape) == .cancel && command("s", .command) == .save)
        #expect(command("s") == nil && command("z", .command) == nil && command(.tab) == nil)
    }

    @Test func voiceOverKeysAreLeftAlone() {
        for key in [KeyEquivalent.leftArrow, .rightArrow, .upArrow, .downArrow, .space, .return, .delete] {
            #expect(GridCommand(key, modifiers: [.control, .option], isRepeat: false) == nil)
            #expect(GridCommand(key, modifiers: [.control, .option, .shift], isRepeat: true) == nil)
        }
    }

    @Test func heldKeysOnlyKeepSelecting() {
        #expect(GridCommand(.leftArrow, modifiers: [], isRepeat: true) == .select(.left))
        #expect(GridCommand(.leftArrow, modifiers: .option, isRepeat: true) == .held)
        #expect(GridCommand(.return, modifiers: [], isRepeat: true) == .held)
        #expect(GridCommand(.deleteForward, modifiers: [], isRepeat: true) == .held)
        #expect(GridCommand("s", modifiers: .command, isRepeat: true) == .held)
        #expect(GridCommand("x", modifiers: [], isRepeat: true) == nil)
    }

    // MARK: Moving

    @Test func aimingChangesNothing() throws {
        try using { model, store in
            save("가", at: 0, in: model)
            save("나", at: 1, in: model)
            model.select(0)
            let saved = try store.load()
            var move = try #require(GridMove(model, toward: .right))
            #expect(move.target == 1 && model.moveText(move).contains("바꾸기 · 나"))
            #expect(move.step(.right) && model.moveText(move).contains("3번 빈 칸으로 이동"))
            #expect(!move.step(.up) && move.target == 2)
            let beforeMove = try store.load()
            #expect(model.selection == 0 && beforeMove == saved)

            #expect(model.moveKeyAndAnnounce(from: move.source, to: move.target))
            #expect(model.selection == 2 && model.tile(at: 2)?.title == "가" && model.tile(at: 0) == nil)
            #expect(!move.isCurrent(in: model))
        }
    }

    @Test func otherEditsEndTheMove() throws {
        try using { model, _ in
            save("가", at: 0, in: model)
            let move = try #require(GridMove(model, toward: .down))
            #expect(move.isCurrent(in: model))
            model.select(1)
            #expect(!move.isCurrent(in: model))
            model.select(0)
            model.draft.title = "다른 이름"
            model.undo()
            #expect(model.selection == 0 && !move.isCurrent(in: model))
        }
    }

    @Test func refusedMovesTellWhy() throws {
        try using { model, _ in
            save("키", at: 0, in: model)
            model.select(5)
            model.draft.title = "숨은 입력"
            #expect(model.keyDrop(at: 5) == nil && model.dropText(at: 5).contains("먼저 저장하거나"))
            #expect(model.moveBlock(from: 0, to: 5)?.contains("먼저 저장하거나") == true)
            #expect(model.moveBlock(from: 5, to: 6)?.contains("먼저 저장") == true)
            #expect(GridMove(model, toward: .right) == nil)
            #expect(!model.moveKeyAndAnnounce(from: 0, to: 5) && model.draft.title == "숨은 입력")
            #expect(model.moveBlock(from: 0, to: nil)?.contains("가장자리") == true)
            #expect(model.moveBlock(from: 7, to: 8)?.contains("빈 칸") == true)

            let folder = try #require(model.createFolder(name: "폴더"))
            model.navigate(to: folder)
            save("안", at: 1, in: model)
            #expect(model.moveBlock(from: 0, to: 2)?.contains("뒤로 키") == true)
            #expect(model.moveBlock(from: 1, to: 0)?.contains("뒤로 키") == true)
            for source in 0..<DeckSpec.slotCount {
                for target in 0..<DeckSpec.slotCount {
                    #expect((model.moveBlock(from: source, to: target) == nil)
                        == (model.keyMove(from: source, to: target) != nil))
                }
            }
        }
    }

    @Test func dragPreviewTellsMoveFromExchange() throws {
        try using { model, _ in
            save("가", at: 0, in: model)
            #expect(model.keyDrop(at: 0) == .swap && model.dropText(at: 0).contains("바꿉니다"))
            #expect(model.keyDrop(at: 3) == .move && model.dropText(at: 3).contains("이동"))
            #expect(SlotDrop.allowed(.move).symbol != SlotDrop.allowed(.swap).symbol)
        }
    }

    // MARK: Speech

    @Test func slotsTellPositionStateAndLock() throws {
        try using { model, _ in
            #expect(text(at: 6, in: model) == "빈 칸, 2행 2열")
            save("키", at: 6, in: model)
            #expect(text(at: 6, in: model) == "키, 잠금 중 숨김, 2행 2열")
            model.draft.title = "새 이름"
            #expect(text(at: 6, in: model).contains("저장 안 된 변경 있음"))
            #expect(model.selectionText.hasPrefix("7번 키, 키,"))
            model.setIncomplete(true)
            #expect(text(at: 6, in: model).contains("고르던 동작 있음"))
            #expect(!text(at: 5, in: model).contains("고르던 동작 있음"))
        }
    }

    @Test func iconOnlyKeysAreIdentified() throws {
        try using { model, _ in
            saveIcon("record.circle", at: 0, in: model)
            save("키", at: 1, in: model)
            #expect(text(at: 0, in: model).hasPrefix("녹화 아이콘"))
            #expect(model.moveTitle(from: 1, to: 0).contains("녹화 아이콘"))
            #expect(KeyIconName.name(of: "") == nil && KeyIconName.name(of: "unknown") == nil)
        }
    }

    @Test func lockedPreviewDoesNotTellHiddenKeysFromEmptySlots() throws {
        try using { model, _ in
            save("비밀", at: 0, in: model)
            model.activeProfile = .locked
            #expect(text(at: 0, in: model) == "꺼짐, 1행 1열" && text(at: 1, in: model) == "꺼짐, 1행 2열")
            #expect(GridSlotStatus(model, at: 0).hint == GridSlotStatus(model, at: 1).hint)
            #expect(model.moveBlock(from: 0, to: 1) == model.moveBlock(from: 1, to: 2))
            #expect(!model.selectionText.contains("비밀") && model.clearBlock == model.editBlock)
        }
    }

    // MARK: Results and focus

    @Test func everyEditReportsItsResult() throws {
        try using { (model, store) throws in
            #expect(model.saveReport() == SaveBlock.missingTitle(isNew: true).text)
            #expect(model.clearBlock == "이미 빈 칸입니다.")
            model.draft.title = "키"
            #expect(model.clearBlock?.contains("되돌리기") == true)
            #expect(model.saveReport() == "1번 키를 추가했습니다.")

            model.draft.title = "바뀜"
            #expect(model.revertReport().contains("되돌렸습니다") && model.draft.title == "키" && !model.isDirty)

            #expect(model.clearBlock == nil && model.clearReport() == "1번 키를 비웠습니다.")
            let cleared = try store.load()
            #expect(model.selection == 0 && cleared.slots(model.page)[0] == nil)
            model.undo()
            #expect(model.selection == 0 && model.tile(at: 0)?.title == "키")
        }
    }

    @Test func backCannotBeCleared() throws {
        try using { model, _ in
            let folder = try #require(model.createFolder(name: "폴더"))
            model.navigate(to: folder)
            #expect(model.selectedEntry?.kind == .back)
            #expect(model.clearBlock?.contains("뒤로 키") == true && model.clearReport() == model.clearBlock)
            #expect(model.slots[0]?.kind == .back && text(at: 0, in: model).contains("위치 고정"))
        }
    }

    @Test func returningSelectsTheKeyThatWasLeft() throws {
        try using { model, _ in
            let page = model.page
            let folder = try #require(model.createFolder(name: "폴더"))
            model.select(8)
            model.draft.title = "열기"
            model.draft.action = .folder(folder)
            model.saveDraft()
            #expect(model.linkOpens(8, longPress: false))
            model.follow(8)
            #expect(model.page == folder && model.canGoBack)
            model.goBack()
            #expect(model.page == page && model.selection == 8)
        }
    }

    @Test func returningToTheGridDropsTheRequest() {
        var link = GridLink()
        link.request = .edit
        link.returnToGrid()
        #expect(link.request == nil && link.returns == 1)
        link.returnToGrid()
        #expect(link.returns == 2)
    }
}

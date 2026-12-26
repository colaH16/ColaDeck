import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-052: keyboard and VoiceOver in the secondary editors. Nothing is run, sent or connected.
@MainActor
struct SecondaryAccessTests {
    private func step(_ command: MultiCommand = .delay(5)) -> MultiStep { MultiStep(command: command) }

    private func edit(_ steps: [MultiStep]) -> MultiListEdit {
        MultiListEdit(editing: MultiAction(name: "목록", steps: steps))
    }

    // MARK: Steps

    @Test func movedStepsTellTheirPlaceAndNewProblem() {
        let board = Board(first: [])
        let first = step(), last = step(.page(board.pages[0]))
        var list = edit([first, last])
        #expect(list.placement(of: last.id, title: "이동", in: board) == "이동, 2개 중 2번째")
        list.shift(last.id, by: -1)
        let text = list.placement(of: last.id, title: "이동", in: board)
        #expect(text == "이동, 2개 중 1번째. \(MultiListProblem.Step.notLast.text)")
        #expect(!list.canShift(last.id, by: -1) && list.canShift(last.id, by: 1))
        #expect(list.placement(of: UUID(), title: "이동", in: board) == nil)
    }

    @Test func removingAStepKeepsASelectionNearby() {
        let steps = [step(), step(), step()]
        let list = edit(steps)
        #expect(list.neighbor(ofRemoved: steps[0].id) == steps[1].id)
        #expect(list.neighbor(ofRemoved: steps[1].id) == steps[2].id)
        #expect(list.neighbor(ofRemoved: steps[2].id) == steps[1].id)
        #expect(edit([steps[0]]).neighbor(ofRemoved: steps[0].id) == nil)
        #expect(list.neighbor(ofRemoved: UUID()) == nil)
    }

    // MARK: Devices

    @Test func deviceSearchWorksFromTheKeyboard() {
        var results = MultiStepDeviceResults()
        results.show(["light.a", "light.b", "fan.a"], for: "")
        #expect(results.choice(for: "") == nil, "Return must not pick anything before a row is chosen")
        let first = results.move(1), second = results.move(1), end = results.move(9), top = results.move(-9)
        #expect(first == "light.a" && second == "light.b" && end == "fan.a" && top == "light.a")

        results.show(["fan.a"], for: "팬")
        #expect(results.choice(for: "팬") == "fan.a")
        #expect(results.choice(for: "팬 ") == nil, "The rows belong to older text")
        results.show([], for: "없음")
        let none = results.move(1)
        #expect(none == nil && results.choice(for: "없음") == nil)
    }

    @Test func changedDevicesNeverReplaceTheHighlight() {
        var results = MultiStepDeviceResults()
        results.show(["light.a", "light.b"], for: "조명")
        results.show(["light.c", "light.a"], for: "조명")
        #expect(results.choice(for: "조명") == "light.a")
        results.show(["light.c"], for: "조명")
        #expect(results.choice(for: "조명") == nil)
    }

    // MARK: Reasons

    @Test func searchRowsTellTheCurrentActionAndTheRestriction() throws {
        let item = try #require(ActionSearchItem.all.first)
        #expect(item.spokenDetail(isCurrent: false, blockedReason: nil) == item.detail)
        #expect(item.spokenDetail(isCurrent: true, blockedReason: nil) == "현재 동작. \(item.detail)")
        #expect(item.spokenDetail(isCurrent: true, blockedReason: "사유") == "현재 동작. 선택할 수 없음. 사유")
    }

    @Test func disabledLockSwitchesTellWhy() {
        func item(_ note: String?) -> LockSwitch {
            LockSwitch(id: .visible, title: "잠금 중 표시", isOn: true, note: note, canSwitch: true)
        }
        #expect(item(nil).hint(block: nil).isEmpty)
        #expect(item("설명").hint(block: nil) == "설명")
        #expect(item("설명").hint(block: "먼저 저장하세요.") == "지금은 바꿀 수 없습니다. 먼저 저장하세요. 설명")
    }

    // MARK: Lock preview

    private func key(_ title: String, visible: Bool = true, action: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 1), visible: visible)
        entry.action = action
        return entry
    }

    @Test func lockPreviewSpeaksOnlyDrawnFaces() throws {
        var board = Board(first: [])
        let page = board.pages[0], folder = try board.createFolder(name: "비밀 폴더")
        try board.set(key("안쪽"), at: 3, on: folder)
        try board.set(key("보임"), at: 0, on: page)
        try board.set(key("비밀", visible: false), at: 1, on: page)
        try board.set(key("열기", action: .folder(folder)), at: 2, on: page)
        try board.setPageLocked(page, enabled: true)
        try board.setLockedStart(page)
        var session = LockPreviewSession()
        session.show(.success(board), from: .saved)

        func faces() -> [DeviceFace?] {
            session.screen.entries.map { entry in
                entry.map { DeviceFace(tile: Tile(title: "그림 \($0.tile.title)", symbol: "star", colorIndex: 0)) }
            }
        }

        #expect(session.announcement(moved: false, faces: faces()) == nil)
        session.select(1)
        #expect(session.selection == nil, "A hidden key takes no selection")
        session.moveSelection(.right)
        #expect(session.announcement(moved: false, faces: faces()) == "1번 키, 그림 보임")
        #expect(session.announcement(moved: false, faces: []) == nil, "Never falls back to the stored key")
        session.moveSelection(.right)
        #expect(session.selection == 2, "The arrow skips the hidden key without a word")

        let moved = session.press(2)
        let text = try #require(session.announcement(moved: true, faces: faces()))
        #expect(moved && text == session.place && !text.contains("비밀"))
    }

    @Test func aDarkLockScreenNamesNothing() throws {
        var board = Board(first: [])
        try board.set(key("비밀"), at: 0, on: board.pages[0])
        try board.setLockedStart(nil)
        var session = LockPreviewSession()
        session.show(.success(board), from: .saved)
        session.moveSelection(.down)
        #expect(session.isBlackout && session.selection == nil)
        #expect(session.announcement(moved: true, faces: Array(repeating: nil, count: 15)) == "모든 키 꺼짐")
    }
}

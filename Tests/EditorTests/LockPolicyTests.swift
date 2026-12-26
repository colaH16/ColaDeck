import Foundation
import Testing
import DeckCore
@testable import ColaDeck

// AC-049

/// Which lock screen permissions can be given or withdrawn, and what is said about it first. Nothing is ever run.
struct LockPolicyTests {
    private let server = UUID()

    private func key(_ title: String, visible: Bool = true, tap: KeyAction? = nil, long: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 1), visible: visible)
        entry.action = tap
        entry.longAction = long
        return entry
    }

    private func device(_ id: String, isAllowed: Bool = false) -> KeyAction {
        .ha(HABinding(serverID: server, entityID: id, controlLocked: isAllowed))
    }

    private func sensor(_ id: String = "sensor.room", isShown: Bool = false) -> KeyDisplay {
        KeyDisplay(kind: .sensor, serverID: server, entityID: id, showLocked: isShown)
    }

    /// Pages with a visible key at 14 each, all switched on for the lock screen. No key leads on from the first.
    private func pages(_ count: Int = 1) throws -> Board {
        var board = Board(first: [])
        while board.pages.count < count { _ = try board.addPage() }
        for page in board.pages {
            try board.set(key("보임"), at: 14, on: page)
            try board.setPageLocked(page, enabled: true)
        }
        return board
    }

    private func input(_ index: Int, on page: UUID, long: Bool = false) -> LockInput {
        LockInput(page: page, index: index, longPress: long)
    }

    private func says(_ plan: LockPlan, _ parts: String...) -> Bool {
        plan.details.contains { line in parts.allSatisfy { line.contains($0) } }
    }

    private func isBlocked(_ change: LockChange, in board: Board) -> Bool {
        do {
            _ = try LockPolicy.plan(change, in: board)
            return false
        } catch LockPolicyError.blocked(let reason) {
            return !reason.isEmpty
        } catch {
            return false
        }
    }

    // MARK: Execution

    @Test func onlyTheSelectedGestureIsAllowed() throws {
        var board = try pages()
        let page = board.pages[0]
        var entry = key("거실", tap: device("fan.room"), long: device("switch.plug"))
        entry.display = sensor()
        try board.set(entry, at: 0, on: page)

        let plan = try LockPolicy.plan(.execute([input(0, on: page)], true), in: board)
        entry.action = device("fan.room", isAllowed: true)
        #expect(plan.before == board && plan.after.slots(page)[0] == entry)
        #expect(says(plan, "허용", "페이지 1 · 1번 ‘거실’", "짧게 누르기 팬 전원 실행"))
        #expect(!plan.details.contains { $0.contains("fan.room") || $0.contains(server.uuidString) })
        #expect(LockPolicy.check(input(0, on: page), in: plan.after).granted)
        #expect(!LockPolicy.check(input(0, on: page, long: true), in: plan.after).granted)

        let undone = try LockPolicy.plan(.execute([input(0, on: page)], false), in: plan.after)
        #expect(undone.after == board)
    }

    @Test func unsupportedInputsStayBlocked() throws {
        var board = try pages()
        let page = board.pages[0]
        let actions: [KeyAction?] = [
            nil, device("sensor.room"), .discord(DiscordBinding(.deafen)), .discord(DiscordBinding(.talk)),
            .discord(DiscordBinding(.silence)), .obs(.record), .nextPage,
        ]
        for (index, action) in actions.enumerated() { try board.set(key("키", tap: action), at: index, on: page) }
        for index in actions.indices {
            for long in [false, true] {
                let target = input(index, on: page, long: long)
                let check = LockPolicy.check(target, in: board)
                #expect(!check.granted && !check.canGrant && !check.reason.isEmpty)
                #expect(isBlocked(.execute([target], true), in: board))
            }
        }
        #expect(LockPolicy.check(input(3, on: page, long: true), in: board).reason.contains("누르는 동안"))
        #expect(LockPolicy.check(input(5, on: page, long: true), in: board).reason.contains("OBS"))
    }

    @Test func hiddenOrUnreachableInputsCannotBeAllowed() throws {
        var board = try pages(2)
        try board.set(key("숨김", visible: false, tap: device("fan.a")), at: 0, on: board.pages[0])
        try board.set(key("먼 키", tap: device("fan.b", isAllowed: true)), at: 0, on: board.pages[1])
        try board.set(key("먼 키 2", tap: device("fan.c")), at: 1, on: board.pages[1])
        #expect(isBlocked(.execute([input(0, on: board.pages[0])], true), in: board))
        #expect(isBlocked(.execute([input(1, on: board.pages[1])], true), in: board))

        // A permission that is out of reach can still be withdrawn.
        let remote = input(0, on: board.pages[1])
        let check = LockPolicy.check(remote, in: board)
        #expect(check.granted && !check.canGrant)
        let plan = try LockPolicy.plan(.execute([remote], false), in: board)
        #expect(!LockPolicy.check(remote, in: plan.after).granted)
    }

    @Test func aBatchFailsAsAWhole() throws {
        var board = try pages()
        let page = board.pages[0]
        try board.set(key("팬", tap: device("fan.a"), long: .discord(DiscordBinding(.mute))), at: 0, on: page)
        try board.set(key("녹화", tap: .obs(.record)), at: 1, on: page)
        let good: Set = [input(0, on: page), input(0, on: page, long: true)]
        #expect(isBlocked(.execute(good.union([input(1, on: page)]), true), in: board))
        #expect(throws: LockPolicyError.missingKey) {
            _ = try LockPolicy.plan(.execute(good.union([input(9, on: page)]), true), in: board)
        }

        let plan = try LockPolicy.plan(.execute(good, true), in: board)
        #expect(good.allSatisfy { LockPolicy.check($0, in: plan.after).granted })
        #expect(says(plan, "음소거만 켤 수 있고"))
        #expect(throws: LockPolicyError.unchanged) { _ = try LockPolicy.plan(.execute(good, true), in: plan.after) }
        #expect(throws: LockPolicyError.unchanged) { _ = try LockPolicy.plan(.execute([], true), in: board) }
    }

    // MARK: Presets

    @Test func presetsNeedTheirClimateKey() throws {
        var board = try pages()
        let page = board.pages[0]
        var climate = HABinding(serverID: server, entityID: "climate.room")
        climate.presets[0] = HAPreset(entityID: "scene.sleep", title: "취침", visible: true)
        try board.setClimateKey(key("에어컨"), binding: climate, at: 0, on: page)
        let folder = try #require(board.folderIDs.first)
        let parent = input(0, on: page), preset = input(climate.presetCells[0], on: folder)

        #expect(!LockPolicy.check(preset, in: board).canGrant)
        #expect(isBlocked(.execute([preset], true), in: board))
        // Choosing both at once does not stand in for the climate's own permission.
        #expect(isBlocked(.execute([parent, preset], true), in: board))

        let opened = try LockPolicy.plan(.execute([parent], true), in: board)
        #expect(says(opened, "새로 열림", "길게 누르기 폴더 에어컨 열기"))
        #expect(LockPolicy.check(preset, in: opened.after).canGrant)
        let allowed = try LockPolicy.plan(.execute([preset], true), in: opened.after)
        #expect(says(allowed, "프리셋 ‘취침’") && says(allowed, "장면·스크립트"))

        // The preset keeps its permission, so giving the climate's back has to mention it.
        let closed = try LockPolicy.plan(.execute([parent], false), in: allowed.after)
        #expect(says(closed, "닫힘", "프리셋 ‘취침’") && says(closed, "다시 적용"))
        #expect(LockPolicy.check(preset, in: closed.after).granted)
        let reopened = try LockPolicy.plan(.execute([parent], true), in: closed.after)
        #expect(says(reopened, "새로 열림", "프리셋 ‘취침’"))
        let withdrawn = try LockPolicy.plan(.execute([preset], false), in: closed.after)
        #expect(!LockPolicy.check(preset, in: withdrawn.after).granted)
    }

    // MARK: Usage

    @Test func aRefreshNeedsItsAccountOnTheLockScreen() throws {
        var board = try pages()
        let page = board.pages[0]
        var shown = key("사용량")
        shown.serviceDisplay = .codex
        try board.set(shown, at: 0, on: page)
        try board.set(key("갱신", tap: .quota(QuotaBinding(.codex)), long: .quota(QuotaBinding(.all))), at: 1, on: page)
        try board.set(key("다른 계정", tap: .quota(QuotaBinding(.claudeMax))), at: 2, on: page)
        let refresh: Set = [input(1, on: page), input(1, on: page, long: true)]
        #expect(refresh.allSatisfy { !LockPolicy.check($0, in: board).canGrant })

        let visible = try LockPolicy.plan(.service(page, 0, true), in: board)
        #expect(says(visible, "허용", "Codex 사용량 표시"))
        #expect(!LockPolicy.check(input(2, on: page), in: visible.after).canGrant)
        let allowed = try LockPolicy.plan(.execute(refresh, true), in: visible.after)
        let hidden = try LockPolicy.plan(.service(page, 0, false), in: allowed.after)
        #expect(says(hidden, "닫힘", "‘갱신’") && hidden.after.quotaAccounts(locked: true).isEmpty)
        #expect(refresh.allSatisfy { LockPolicy.check($0, in: hidden.after).granted })
    }

    // MARK: What keys show

    @Test func hidingDropsEveryPermissionForGood() throws {
        var board = try pages()
        let page = board.pages[0]
        var entry = key("전부", tap: device("fan.a", isAllowed: true),
                        long: .discord(DiscordBinding(.mute, muteWhileLocked: true)))
        entry.display = sensor(isShown: true)
        entry.homeStatusLocked = true
        try board.set(entry, at: 0, on: page)

        let hidden = try LockPolicy.plan(.visible(page, 0, false), in: board)
        #expect(says(hidden, "함께 해제", "팬 전원", "Discord 음소거", "센서 값", "기기 상태"))
        #expect(hidden.after.lockedPages == [page])
        let shown = try LockPolicy.plan(.visible(page, 0, true), in: hidden.after)
        let result = try #require(shown.after.slots(page)[0])
        #expect(result.visible && result.display?.showLocked == false && !result.homeStatusLocked)
        for long in [false, true] { #expect(!LockPolicy.check(input(0, on: page, long: long), in: shown.after).granted) }
    }

    @Test func aLeftoverPermissionDoesNotReturnWithTheKey() throws {
        var board = try pages()
        var entry = key("센서", visible: false)
        entry.display = sensor(isShown: true)
        try board.set(entry, at: 0, on: board.pages[0])
        let plan = try LockPolicy.plan(.visible(board.pages[0], 0, true), in: board)
        #expect(plan.after.slots(board.pages[0])[0]?.shownDisplay(locked: true) == nil)
        #expect(says(plan, "함께 해제", "센서 값"))
    }

    @Test func statesArePermittedOneByOne() throws {
        var board = try pages()
        let page = board.pages[0]
        var entry = key("에어컨", tap: device("climate.room"))
        entry.display = KeyDisplay(kind: .temperature, serverID: server, entityID: "climate.room",
                                   attribute: "current_temperature")
        try board.set(entry, at: 0, on: page)
        let target = input(0, on: page)
        // The state would give away the same device whose value is hidden.
        #expect(isBlocked(.home(target, true), in: board))

        let value = try LockPolicy.plan(.sensor(page, 0, true), in: board)
        #expect(value.after.slots(page)[0]?.homeStatusLocked == false)
        let state = try LockPolicy.plan(.home(target, true), in: value.after)
        #expect(state.after.slots(page)[0]?.homeStatusAllowed(longPress: false) == true)
        #expect(!LockPolicy.check(target, in: state.after).granted)
        let hidden = try LockPolicy.plan(.sensor(page, 0, false), in: state.after)
        #expect(says(hidden, "닫힘", "기기 상태 표시"))

        #expect(isBlocked(.home(input(0, on: page, long: true), true), in: board))
        #expect(isBlocked(.service(page, 0, true), in: board))
        #expect(isBlocked(.sensor(page, 14, true), in: board))
    }

    // MARK: Folders and pages

    @Test func sharedFoldersNameEveryUseAndPath() throws {
        var board = try pages(2)
        let first = board.pages[0], second = board.pages[1]
        let folder = try board.createFolder(name: "공용")
        try board.set(key("안", tap: device("light.a")), at: 1, on: folder)
        var opener = Entry(tile: Tile(title: "열기", symbol: "folder", colorIndex: 0), kind: .folder)
        opener.child = folder
        opener.display = sensor(isShown: true)
        try board.set(opener, at: 0, on: first)
        let hiddenValue = try LockPolicy.plan(.sensor(first, 0, false), in: board)
        let restored = try LockPolicy.plan(.sensor(first, 0, true), in: hiddenValue.after)
        #expect(restored.after == board)
        #expect(isBlocked(.visible(first, 0, false), in: board))
        try board.set(key("둘째", long: .folder(folder)), at: 3, on: second)

        let allowed = try LockPolicy.plan(.execute([input(1, on: folder)], true), in: board)
        #expect(says(allowed, "폴더 공용", "2곳"))
        #expect(says(allowed, "사용 위치", "페이지 1 · 1번 키") && says(allowed, "사용 위치", "페이지 2 · 4번 키"))
        #expect(allowed.details.contains("연결된 페이지: 페이지 1, 페이지 2 · 잠금 중 경로: 페이지 1"))

        // Without a visible key inside, the folder key disappears together with its value.
        let hidden = try LockPolicy.plan(.visible(folder, 1, false), in: allowed.after)
        #expect(says(hidden, "닫힘", "‘열기’", "폴더 공용 열기") && says(hidden, "함께 해제", "‘열기’", "센서 값"))
        let shown = try LockPolicy.plan(.visible(folder, 1, true), in: hidden.after)
        #expect(says(shown, "새로 열림", "‘열기’", "폴더 공용 열기"))
        #expect(shown.after.slots(first)[0]?.shownDisplay(locked: true) == nil)

        #expect(isBlocked(.visible(first, 0, false), in: board))
        #expect(isBlocked(.execute([input(0, on: first)], true), in: board))
    }

    @Test func pagesReportTheirKeysAndStart() throws {
        var board = try pages(3)
        let ids = board.pages
        try board.set(key("다음", tap: .nextPage), at: 0, on: ids[0])
        try board.set(key("팬", tap: device("fan.c", isAllowed: true)), at: 0, on: ids[2])

        // Without the second page, the same key leads to the third.
        let skipped = try LockPolicy.plan(.page(ids[1], false), in: board)
        #expect(skipped.details.contains("페이지 경로 닫힘: 페이지 2"))
        #expect(skipped.details.contains("페이지 경로 열림: 페이지 3") && says(skipped, "새로 열림", "팬 전원"))

        let blank = try LockPolicy.plan(.page(ids[0], false), in: board)
        #expect(blank.after.activeLockedStart == nil && says(blank, "모든 키가 꺼집니다"))
        let restarted = try LockPolicy.plan(.page(ids[0], true), in: blank.after)
        #expect(restarted.after == board && restarted.details.contains("잠금 시작 페이지: 페이지 1"))

        // Hiding the last visible key switches its page off, and showing it again does not undo that.
        let hidden = try LockPolicy.plan(.visible(ids[1], 14, false), in: board)
        #expect(!hidden.after.lockedPages.contains(ids[1]) && says(hidden, "페이지 2", "꺼짐"))
        #expect(isBlocked(.page(ids[1], true), in: hidden.after))
        let shown = try LockPolicy.plan(.visible(ids[1], 14, true), in: hidden.after)
        #expect(!shown.after.lockedPages.contains(ids[1]) && says(shown, "갈 수 없습니다"))
    }

    @Test func mistakesAreExplained() throws {
        let board = try pages()
        #expect(throws: LockPolicyError.missingPage) { _ = try LockPolicy.plan(.page(UUID(), true), in: board) }
        #expect(throws: LockPolicyError.missingKey) { _ = try LockPolicy.plan(.visible(UUID(), 0, true), in: board) }
        #expect(throws: LockPolicyError.missingKey) {
            _ = try LockPolicy.plan(.visible(board.pages[0], 99, true), in: board)
        }
        #expect(throws: LockPolicyError.unchanged) {
            _ = try LockPolicy.plan(.visible(board.pages[0], 14, true), in: board)
        }
        for error in [LockPolicyError.missingKey, .missingPage, .unchanged, .invalid, .blocked("이유")] {
            #expect(error.errorDescription?.isEmpty == false)
        }
    }
}

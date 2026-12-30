import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-067, AC-049. Temporary stores and synthetic targets only. No device queries.
@MainActor
struct BatteryLockTests {
    private let first = BatteryTarget(kind: .keyboard, id: String(repeating: "a", count: 64))
    private let other = BatteryTarget(kind: .keyboard, id: String(repeating: "b", count: 64))

    private func key(allowed: Bool = false, icon: Bool = true) -> Entry {
        var entry = Entry(tile: Tile(title: "잔량", symbol: "keyboard", colorIndex: 1), visible: true)
        entry.action = .local(.media(.mute))
        if icon { entry.serviceDisplay = .fixed }
        entry.battery = BatteryRule(target: first, icon: icon, background: BatteryPalette(), showLocked: allowed)
        return entry
    }

    private func using(_ board: Board, _ check: (EditorModel, BoardStore) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = BoardStore(url: directory.appending(path: "board.json"))
        try store.save(board)
        try check(EditorModel(store: store, clipboardSession: { .unlocked }), store)
    }

    @Test(arguments: [false, true])
    func oneSwitchControlsBothFaces(icon: Bool) throws {
        var board = Board(first: [])
        let page = board.normalStart
        let entry = key(icon: icon)
        try board.set(entry, at: 0, on: page)
        try board.setPageLocked(page, enabled: true)
        let item = LockKey(page: page, index: 0, entry: entry, isShown: true)
        let switches = item.switches.filter { $0.id == .battery }
        #expect(switches.count == 1 && switches.first?.isOn == false)
        let change = item.change(.battery, to: true)
        let grant = try LockPolicy.plan(change, in: board)
        #expect(grant.details.contains { $0.contains("배터리") })
        let permitted = try #require(grant.after.slots(page)[0])
        #expect(permitted.battery?.showLocked == true && permitted.action == entry.action)
        #expect(permitted.serviceLocked != true)
        let hide = try LockPolicy.plan(.visible(page, 0, false), in: grant.after)
        #expect(hide.details.contains { $0.contains("배터리") })
        #expect(hide.after.slots(page)[0]?.battery?.showLocked == false)
        #expect(throws: LockPolicyError.self) { try LockPolicy.plan(change, in: hide.after) }
        let show = try LockPolicy.plan(.visible(page, 0, true), in: hide.after)
        #expect(show.after.slots(page)[0]?.battery?.showLocked == false)
    }

    @Test func backgroundAndServiceDisclosuresStayIndependent() throws {
        var board = Board(first: [])
        var entry = key(icon: false)
        entry.serviceDisplay = .recording
        entry.serviceLocked = true
        let page = board.normalStart
        try board.set(entry, at: 0, on: page)
        let granted = try LockPolicy.plan(.battery(page, 0, true), in: board).after
        #expect(granted.slots(page)[0]?.serviceLocked == true)
        let revoked = try LockPolicy.plan(.service(page, 0, false), in: granted).after
        #expect(revoked.slots(page)[0]?.battery?.showLocked == true)
    }

    @Test func batteryIconGrantDoesNotChangeAppBackgroundGrant() throws {
        var board = Board(first: [])
        var entry = key()
        entry.battery?.background = nil
        entry.appBackground = AppBackground(target: AppTarget(path: "/Sample.app", bundleID: "test.sample",
                                                               identity: "synthetic"), showLocked: true)
        let page = board.normalStart
        try board.set(entry, at: 0, on: page)
        let grant = try LockPolicy.plan(.battery(page, 0, true), in: board)
        try using(board) { model, store in
            #expect(model.applyLockPlan(grant, unlocked: { true }))
            let saved = try #require(try store.load().slots(page)[0])
            #expect(saved.battery?.showLocked == true && saved.appBackground == entry.appBackground)
            model.draft.battery?.target = other
            #expect(model.draft.battery?.showLocked == false && model.draft.appBackground == entry.appBackground)
        }
    }

    // AC-045, AC-065, AC-067. Copying a grant or restoring it to another target widens access.
    @Test func pasteAndTargetReplacementRequireConsent() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let original = key(allowed: true)
        try board.set(original, at: 0, on: page)
        try using(board) { model, store in
            #expect(model.copyKey(at: 0, cut: false))
            #expect(!model.pasteKey(at: 1, move: false))
            #expect(model.pasteQuestion?.contains("잠금") == true && model.layout == board)
            #expect(model.confirmPaste())
            let copied = try store.load()
            #expect(copied.slots(page)[1]?.battery == original.battery)
            model.select(1)
            model.draft.title = "새 이름"
            #expect(model.draft.battery?.showLocked == true)
            model.draft.battery = BatteryRule(target: other, background: BatteryPalette(), showLocked: true)
            #expect(model.draft.battery?.showLocked == false)
            model.draft.battery?.showLocked = true
            model.saveDraft()
            let saved = try #require(try store.load().slots(page)[1])
            #expect(saved.battery?.target == other && saved.battery?.showLocked == true)
            #expect(LockGrants(saved).exceeds(LockGrants(original)))
            model.undo()
            #expect(model.historyWarning != nil && model.layout.slots(page)[1] == saved)
        }
    }

    @Test func hidingLastChildWithdrawsDraftGrantAndBlocksStalePlan() throws {
        var board = Board(first: [])
        let page = board.normalStart, folder = try board.createFolder(name: "안")
        try board.set(key(icon: false), at: 1, on: folder)
        var link = Entry(tile: Tile(title: "열기", symbol: "folder", colorIndex: 0), kind: .folder)
        link.child = folder
        link.battery = BatteryRule(target: first, background: BatteryPalette(), showLocked: true)
        try board.set(link, at: 0, on: page)
        let plan = try LockPolicy.plan(.battery(page, 0, false), in: board)
        try using(board) { model, store in
            model.draft.title = "편집 중"
            #expect(!model.applyLockPlan(plan, unlocked: { true }))
            #expect(model.draft.battery?.showLocked == true && model.layout == board)
            model.navigate(to: folder)
            model.select(1)
            model.draft.visible = false
            model.saveDraft()
            model.navigate(to: page)
            model.select(0)
            #expect(model.draft.title == "편집 중" && model.draft.battery?.showLocked == false)
            let updated = try store.load()
            #expect(updated.slots(page)[0]?.battery?.showLocked == false)
        }
    }

    // AC-058, AC-067. Both full and page-only restore compare dynamic grants separately.
    @Test func restoringAnotherDeviceNeedsDynamicConsent() throws {
        var current = Board(first: [])
        let page = current.normalStart
        let entry = key(allowed: true)
        try current.set(entry, at: 0, on: page)
        let unchanged = try BoardRestore.plan(current: current, backup: current, pages: nil, trusted: true)
        #expect(unchanged.dynamicChanges.isEmpty && unchanged.board.slots(page)[0]?.battery == entry.battery)
        var backup = current, changed = entry
        changed.battery?.target = other
        changed.battery?.showLocked = true
        try backup.set(changed, at: 0, on: page)
        for pages: Set<UUID>? in [nil, [page]] {
            for allow in [false, true] {
                let restored = try BoardRestore.plan(current: current, backup: backup, pages: pages,
                                                     trusted: true, allowDisplay: true, allowDynamic: allow)
                let destination = try #require(restored.board.pages.last)
                let rule = try #require(restored.board.slots(destination)[0]?.battery)
                #expect(restored.dynamicChanges.count == 1)
                #expect(rule.target == other && rule.showLocked == allow)
            }
            let foreign = try BoardRestore.plan(current: current, backup: backup, pages: pages,
                                                 trusted: false, allowDisplay: true, allowDynamic: true)
            let destination = try #require(foreign.board.pages.last)
            if pages == nil {
                // The current battery rule stays intact. No grant is taken from the incoming device.
                #expect(foreign.board.slots(destination)[0] == entry)
                #expect(foreign.issues.first?.retained == true)
                #expect(foreign.board.activeLockedStart == nil && foreign.board.lockedPages.isEmpty)
            } else {
                #expect(foreign.board.slots(destination)[0]?.battery == nil)
            }
        }
    }
}

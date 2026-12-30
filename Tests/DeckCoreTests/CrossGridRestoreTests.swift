import Foundation
import XCTest
@testable import DeckCore

/// AC-071. Stored keys are graph roots even when unreachable on the physical device.
final class CrossGridRestoreTests: XCTestCase {
    func testFullAndSelectedRoundTripKeepsDormantReferences() throws {
        var mk2 = Board(first: [])
        let root = mk2.normalStart
        let folder = try mk2.createFolder(name: "Nested")
        let list = MultiAction(name: "Wait", steps: [MultiStep(command: .delay(3)), MultiStep(command: .delay(2))])
        try mk2.saveMulti(list)
        let tile = Tile(title: "Stored", symbol: "", colorIndex: 0)
        var stored = Entry(tile: tile)
        stored.action = .folder(folder)
        stored.longAction = .multi(list.id)
        try mk2.set(stored, at: 14, on: root)
        var nested = Entry(tile: tile)
        nested.action = .multi(list.id)
        try mk2.set(nested, at: 14, on: folder)
        for index in 0..<14 {
            try mk2.set(Entry(tile: Tile(title: "Key \(index + 1)", symbol: "", colorIndex: 0)), at: index, on: root)
        }
        for append in [false, true] {
            let d200 = try BoardRestore.plan(current: Board(first: [], grid: .d200), backup: mk2,
                                             pages: append ? [root] : nil, trusted: true).board
            XCTAssertEqual(d200.grid, .d200)
            let added = try XCTUnwrap(d200.pages.last)
            XCTAssertEqual(d200.activeSlots(added), Array(mk2.slots(root).prefix(14)))
            let result = try BoardRestore.plan(current: Board(first: []), backup: d200,
                                               pages: append ? [added] : nil, trusted: true).board
            XCTAssertEqual(result.grid, .mk2)
            let last = try XCTUnwrap(result.pages.last)
            let copy = try XCTUnwrap(result.slots(last)[14])
            let copyFolder = try XCTUnwrap(result.folderIDs.first)
            let copyList = try XCTUnwrap(result.multis.first)
            XCTAssertEqual(copy.action, .folder(copyFolder))
            XCTAssertEqual(copy.longAction, .multi(copyList.id))
            XCTAssertEqual(result.slots(copyFolder)[14]?.action, .multi(copyList.id))
            XCTAssertEqual(result.multis.count, 1)
            if append {
                XCTAssertNotEqual(folder, copyFolder)
                XCTAssertNotEqual(list.id, copyList.id)
            } else {
                XCTAssertEqual(result, mk2)
            }
        }
    }

    func testReactivatedFifteenthRequiresDisplayDynamicAndExecutionConsent() throws {
        var backup = Board(first: [], grid: .d200)
        let root = backup.normalStart
        var entry = Entry(tile: Tile(title: "Mute", symbol: "", colorIndex: 0), visible: true)
        entry.action = .discord(DiscordBinding(.mute, muteWhileLocked: true))
        try backup.set(entry, at: 14, on: root)
        let current = Board(first: [])
        for pages: Set<UUID>? in [nil, [root]] {
            let denied = try BoardRestore.plan(current: current, backup: backup, pages: pages, trusted: true)
            XCTAssertTrue(denied.displayChanges.contains { $0.contains("15번") })
            XCTAssertFalse(denied.dynamicChanges.isEmpty)
            XCTAssertFalse(denied.executionChanges.isEmpty)
            let page = try XCTUnwrap(denied.board.pages.last)
            XCTAssertEqual(denied.board.slots(page)[14]?.visible, false)
            XCTAssertEqual(denied.board.slots(page)[14]?.action, .discord(DiscordBinding(.mute, muteWhileLocked: false)))
            let approved = try BoardRestore.plan(current: current, backup: backup, pages: pages, trusted: true,
                                                 allowDisplay: true, allowDynamic: true, allowExecution: true)
            let approvedPage = try XCTUnwrap(approved.board.pages.last)
            XCTAssertEqual(approved.board.slots(approvedPage)[14], backup.slots(root)[14])
        }
    }

    func testTrustedFullRoundTripKeepsFifteenthKeysAndAsksBeforeUnlockingThem() throws {
        var mk2 = Board(first: [])
        let root = mk2.normalStart
        let folder = try mk2.createFolder(name: "Shared")
        var mute = Entry(tile: Tile(title: "Mute", symbol: "", colorIndex: 0), visible: true)
        mute.action = .discord(DiscordBinding(.mute, muteWhileLocked: true))
        mute.longAction = .nextPage
        for panel in [root, folder] { try mk2.set(mute, at: 14, on: panel) }
        var open = Entry(tile: Tile(title: "Open", symbol: "", colorIndex: 0), visible: true)
        open.action = .folder(folder)
        try mk2.set(open, at: 0, on: root)
        try mk2.setPageLocked(root, enabled: true)

        let empty = Board(first: [], grid: .d200)
        let stored = try BoardRestore.plan(current: empty, backup: mk2, pages: nil, trusted: true).board
        for panel in [root, folder] {
            XCTAssertEqual(stored.slots(panel)[14], mute)
            XCTAssertEqual(stored.activeSlots(panel).count, 14)
        }
        let d200 = try BoardRestore.plan(current: empty, backup: mk2, pages: nil, trusted: true,
                                         allowDisplay: true, allowDynamic: true, allowExecution: true).board
        // Even a target with the same grants does not stand in for consent across models.
        for current in [Board(first: []), mk2] {
            let denied = try BoardRestore.plan(current: current, backup: d200, pages: nil, trusted: true)
            XCTAssertTrue(denied.board.lockedPages.isEmpty)
            XCTAssertNil(denied.board.activeLockedStart)
            XCTAssertEqual(denied.executionChanges.count, 2)
            for panel in [root, folder] {
                let key = try XCTUnwrap(denied.board.slots(panel)[14])
                XCTAssertFalse(key.visible)
                XCTAssertEqual(key.action, .discord(DiscordBinding(.mute, muteWhileLocked: false)))
                XCTAssertEqual(key.longAction, .nextPage)
            }
            let approved = try BoardRestore.plan(current: current, backup: d200, pages: nil, trusted: true,
                                                 allowDisplay: true, allowDynamic: true, allowExecution: true)
            XCTAssertEqual(approved.board, mk2)
        }
    }

    func testRepairNeverCopiesAStoredLockGrantIntoALiveSlot() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "board.json")
        let store = BoardStore(url: url, grid: .d200)
        var board = Board(first: [Tile(title: "First", symbol: "", colorIndex: 0)], grid: .d200)
        let root = board.normalStart
        var mute = Entry(tile: Tile(title: "Mute", symbol: "", colorIndex: 0), visible: true)
        mute.action = .discord(DiscordBinding(.mute, muteWhileLocked: true))
        try board.set(mute, at: 14, on: root)
        try store.save(board)

        typealias Object = [String: Any]
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Object)
        var body = try XCTUnwrap(document["board"] as? Object)
        var panels = try XCTUnwrap(body["panels"] as? [Object])
        var slots = try XCTUnwrap(panels[0]["slots"] as? [Any])
        slots[0] = "damaged"
        panels[0]["slots"] = slots
        body["panels"] = panels
        document["board"] = body
        try JSONSerialization.data(withJSONObject: document).write(to: url)

        let revoked = KeyAction.discord(DiscordBinding(.mute, muteWhileLocked: false))
        for backup in [board, try board.forGrid(.mk2)] {
            let plan = try store.planRepair(from: backup, trusted: true, source: .init(panel: root, index: 14))
            let repaired = try XCTUnwrap(plan.board)
            XCTAssertFalse(plan.isFull)
            XCTAssertEqual(repaired.grid, .d200)
            XCTAssertEqual(repaired.slots(root)[0]?.visible, false)
            XCTAssertEqual(repaired.slots(root)[0]?.action, revoked)
            XCTAssertEqual(repaired.slots(root)[14], mute)
            let full = try XCTUnwrap(store.planRepair(from: backup, trusted: true, full: true).board)
            XCTAssertEqual(full.grid, .d200)
            XCTAssertEqual(full.slots(root)[14]?.visible, false)
            XCTAssertEqual(full.slots(root)[14]?.action, revoked)
        }
    }
}

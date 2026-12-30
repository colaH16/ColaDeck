import Foundation
import XCTest
@testable import DeckCore

/// An unverified full restore must not strip, expose or redirect the keys that are already there.
final class RestoreProtectionTests: XCTestCase {
    private let site = KeyAction.local(.url("https://example.com"))

    private func key(_ title: String, _ action: KeyAction?, hold: KeyAction? = nil, visible: Bool = false) -> Entry {
        var entry = Entry(tile: Tile(title: title, symbol: "", colorIndex: 0), visible: visible)
        entry.action = action
        entry.longAction = hold
        return entry
    }

    private func folderKey(_ child: UUID) -> Entry {
        var entry = Entry(tile: Tile(title: "Folder", symbol: "", colorIndex: 0), kind: .folder)
        entry.child = child
        return entry
    }

    private func restore(_ backup: Board, onto current: Board, pages: Set<UUID>? = nil) throws -> BoardRestore {
        // The flags must have no effect without trust.
        try BoardRestore.plan(current: current, backup: backup, pages: pages, trusted: false,
                              allowDisplay: true, allowDynamic: true, allowExecution: true)
    }

    private func assertConflict(_ backup: Board, onto current: Board, line: UInt = #line) {
        XCTAssertThrowsError(try restore(backup, onto: current), line: line) {
            XCTAssertEqual($0 as? RestoreConflict, .unsafeReplacement, line: line)
        }
    }

    func testPartialLossRetainsTheWholeCurrentKey() throws {
        var current = Board(first: []), backup = Board(first: [])
        let page = current.normalStart
        let mine = key("Now", .nextPage, hold: site)
        try current.set(mine, at: 0, on: page)
        try backup.set(key("Old", .previousPage, hold: .obs(.record)), at: 0, on: page)
        try backup.set(key("Next", .nextPage), at: 2, on: page)
        let plan = try restore(backup, onto: current)
        XCTAssertEqual(plan.board.slots(page)[0], mine)
        XCTAssertEqual(plan.board.slots(page)[2], backup.slots(page)[2])
        XCTAssertEqual(plan.issues, [RestoreIssue(panel: page, index: 0, retained: true, fields: ["길게 · OBS"])])
        XCTAssertTrue(plan.warnings.contains { $0.contains("‘Now’") && $0.contains("현재 키 유지") })
        XCTAssertTrue(plan.summary.contains("키 추가 1개 · 변경 0개 · 삭제 0개"))
        XCTAssertTrue(plan.summary.contains("현재 키 유지 1개 · 다시 지정 필요 0개"))
    }

    func testEmptySlotsClearAndOmittedPanelsGoWhileNewKeysStaySafe() throws {
        var current = Board(first: []), backup = Board(first: [])
        let page = current.normalStart, omitted = try current.addPage()
        try current.set(key("Mine", site), at: 1, on: page)
        try current.set(key("Other", site), at: 1, on: omitted)
        try backup.set(key("Record", .obs(.record), hold: .nextPage), at: 2, on: page)
        let plan = try restore(backup, onto: current)
        XCTAssertNil(plan.board.slots(page)[1])
        XCTAssertFalse(plan.board.contains(omitted))
        let safe = try XCTUnwrap(plan.board.slots(page)[2])
        XCTAssertEqual(safe.tile.title, "Record")
        XCTAssertNil(safe.action)
        XCTAssertEqual(safe.longAction, .nextPage)
        XCTAssertEqual(plan.issues, [RestoreIssue(panel: page, index: 2, retained: false, fields: ["짧게 · OBS"])])
    }

    func testAmbiguousCorrespondenceIsRefused() throws {
        let id = UUID(), record = key("Record", .obs(.record))
        func board(folder: Bool) throws -> Board {
            var board = Board(first: [])
            try board.append([(id: id, name: folder ? "Folder" : nil, keys: [(index: 1, entry: record)])])
            return board
        }
        let folder = try board(folder: true)
        assertConflict(try board(folder: false), onto: folder)

        var movedBack = folder
        try movedBack.swapSlots(0, 1, on: id)
        assertConflict(folder, onto: movedBack)

        // The backup clears the slot that the key was moved to.
        var moved = Board(first: []), backup = Board(first: [])
        try moved.set(record, at: 5, on: moved.normalStart)
        try backup.set(record, at: 3, on: backup.normalStart)
        assertConflict(backup, onto: moved)

        // A copy of a key that stays is only a copy.
        try backup.set(record, at: 5, on: backup.normalStart)
        XCTAssertEqual(try restore(backup, onto: moved).issues.map(\.retained), [false, true])
        XCTAssertFalse(try restore(folder, onto: Board(first: [])).issues.contains(where: \.retained))
    }

    func testRetainedGrantsNeedTheirOldRoute() throws {
        var current = Board(first: [])
        let page = current.normalStart, folder = try current.createFolder(name: "Folder")
        let mute = key("Mute", .discord(DiscordBinding(.mute, muteWhileLocked: true)), visible: true)
        try current.set(mute, at: 1, on: folder)
        try current.set(folderKey(folder), at: 2, on: page)
        try current.setPageLocked(page, enabled: true)
        var backup = current
        let plan = try restore(backup, onto: current)
        XCTAssertEqual(plan.board.slots(folder)[1], mute)
        XCTAssertTrue(plan.board.lockedPages.isEmpty)
        XCTAssertNil(plan.board.activeLockedStart)
        XCTAssertTrue(plan.board.slots(folder, locked: true).allSatisfy { $0 == nil })

        try backup.set(folderKey(folder), at: 3, on: page)
        assertConflict(backup, onto: current)

        // The new entrance can also be further up.
        let outer = try current.createFolder(name: "Outer")
        try current.set(folderKey(folder), at: 1, on: outer)
        try current.set(folderKey(outer), at: 2, on: page)
        backup = current
        XCTAssertNoThrow(try restore(backup, onto: current))
        try backup.set(folderKey(outer), at: 4, on: page)
        assertConflict(backup, onto: current)
    }

    func testRetainedKeyKeepsItsListButNeverReplacesOneTheBackupRuns() throws {
        var current = Board(first: [])
        let page = current.normalStart
        let list = MultiAction(name: "List", steps: [MultiStep(command: .delay(1)), MultiStep(command: .obs(.startRecord))])
        try current.saveMulti(list)
        try current.set(key("Run", .multi(list.id)), at: 0, on: page)
        let plan = try restore(current, onto: current)
        XCTAssertEqual(plan.board, current)
        XCTAssertFalse(plan.warnings.contains { $0.contains("전체 제외") })
        XCTAssertTrue(plan.summary.contains("다중 동작 0개\n"))

        // The backup reuses the ID for harmless steps, so that its key would run the current list.
        var backup = Board(first: [])
        try backup.saveMulti(MultiAction(id: list.id, name: "List", steps: [
            MultiStep(command: .delay(1)), MultiStep(command: .delay(2))
        ]))
        try backup.set(key("Run", .obs(.record)), at: 0, on: page)
        try backup.set(key("Trap", .multi(list.id)), at: 1, on: page)
        assertConflict(backup, onto: current)
    }

    func testRetainedFolderReferences() throws {
        var current = Board(first: [])
        let page = current.normalStart, folder = try current.createFolder(name: "Folder")
        try current.set(key("Open", site, hold: .folder(folder)), at: 0, on: page)
        XCTAssertEqual(try restore(current, onto: current).board, current)
        var backup = Board(first: [])
        try backup.set(key("Old", .obs(.record)), at: 0, on: page)
        assertConflict(backup, onto: current) // The backup omits the folder.
    }

    func testKeptKeysCannotOpenChangedDescendants() throws {
        var current = Board(first: [])
        let parent = try current.createFolder(name: "Parent")
        let inner = try current.createFolder(name: "Inner")
        try current.set(key("Run", site, hold: .folder(parent)), at: 0, on: current.normalStart)
        try current.set(folderKey(inner), at: 1, on: parent)
        try current.set(key("Record", .obs(.record)), at: 1, on: inner)
        var backup = current
        try backup.set(nil, at: 1, on: inner)
        assertConflict(backup, onto: current)
    }

    func testRetainingAnOccupiedDestinationCannotEraseMovedKey() throws {
        var current = Board(first: [])
        let recording = key("Record", .obs(.record))
        try current.set(key("Mine", site), at: 0, on: current.normalStart)
        try current.set(recording, at: 1, on: current.normalStart)
        var backup = Board(first: [])
        try backup.set(recording, at: 0, on: backup.normalStart)
        assertConflict(backup, onto: current)
    }

    func testNewUnlockedRouteAndChangedRelativeDestinationAreRefused() throws {
        var current = Board(first: [])
        let folder = try current.createFolder(name: "Dormant")
        try current.set(key("Run", site), at: 1, on: folder)
        var backup = current
        try backup.set(folderKey(folder), at: 4, on: backup.normalStart)
        assertConflict(backup, onto: current)
        _ = try current.addPage()
        let last = try current.addPage()
        try current.set(key("Go", .nextPage, hold: site), at: 0, on: current.normalStart)
        backup = current
        try backup.movePage(last, to: 1)
        assertConflict(backup, onto: current)
    }

    func testLegacyNavigationCannotChangeDestination() throws {
        var current = Board(first: [])
        _ = try current.addPage()
        let last = try current.addPage()
        for kind in [KeyKind.next, .previous] {
            let entry = Entry(tile: key("Go", nil).tile, kind: kind)
            try current.set(entry, at: 0, on: current.normalStart)
            var backup = current
            try backup.set(key("Record", .obs(.record)), at: 0, on: backup.normalStart)
            XCTAssertEqual(try restore(backup, onto: current).board, current)
            try backup.movePage(last, to: 1)
            assertConflict(backup, onto: current)
        }
    }

    func testRetainedFolderCannotRedirectLegacyNavigation() throws {
        var current = Board(first: [])
        _ = try current.addPage()
        let last = try current.addPage()
        let folder = try current.createFolder(name: "Navigation")
        try current.set(Entry(tile: key("Next", nil).tile, kind: .next), at: 1, on: folder)
        try current.set(key("Open", site, hold: .folder(folder)), at: 2, on: current.normalStart)
        var backup = current
        try backup.movePage(last, to: 1)
        assertConflict(backup, onto: current)
    }

    func testRetainedPresetsKeepTheirClimate() throws {
        var current = Board(first: [])
        let climate = HABinding(serverID: UUID(), entityID: "climate.room")
        let folder = try current.createFolder(name: "Presets", climate: climate)
        let preset = ClimatePreset(serverID: climate.serverID, climateID: climate.entityID,
                                   item: HAPreset(entityID: "scene.a", title: "Cool"))
        try current.set(key("Cool", .preset(preset)), at: 1, on: folder)
        try current.set(key("Room", .ha(climate), hold: .folder(folder)), at: 0, on: current.normalStart)
        let plan = try restore(current, onto: current)
        XCTAssertEqual(plan.board, current)
        XCTAssertEqual(plan.issues.map(\.retained), [true, true])
    }

    func testAppendNeverRetainsAndReportsNewPanels() throws {
        var current = Board(first: []), backup = Board(first: [])
        let page = current.normalStart
        try current.set(key("Mine", site), at: 0, on: page)
        try backup.set(key("Record", .obs(.record)), at: 0, on: page)
        let plan = try restore(backup, onto: current, pages: [page])
        let added = try XCTUnwrap(plan.board.pages.last)
        XCTAssertNotEqual(added, page)
        XCTAssertEqual(plan.board.slots(page), current.slots(page))
        XCTAssertNil(plan.board.slots(added)[0]?.action)
        XCTAssertEqual(plan.issues, [RestoreIssue(panel: added, index: 0, retained: false, fields: ["짧게 · OBS"])])
    }
}

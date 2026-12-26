import Foundation
import XCTest
@testable import DeckCore

/// AC-043 and AC-048: names, order and deletion of pages, and which of them open while locked.
final class PageTests: XCTestCase {
    private let blank = [Entry?](repeating: nil, count: 15)

    // MARK: - Helpers

    private func key(
        kind: KeyKind = .regular, tap: KeyAction? = nil, long: KeyAction? = nil, visible: Bool = true
    ) -> Entry {
        var entry = Entry(tile: Tile(title: "Key", symbol: "star", colorIndex: 0), kind: kind, visible: visible)
        entry.action = tap
        entry.longAction = long
        return entry
    }

    private func usage(_ service: ServiceDisplay) -> Entry {
        var entry = key()
        entry.serviceDisplay = service
        entry.serviceLocked = true
        return entry
    }

    /// Pages with a visible key at 0 and optionally page keys at 13 and 14. All are off for the lock screen.
    private func makeBoard(pages count: Int, navigation: Bool = true) throws -> Board {
        var board = Board(first: [])
        for _ in 1..<count { _ = try board.addPage() }
        for page in board.pages {
            try board.set(key(), at: 0, on: page)
            guard navigation else { continue }
            try board.set(key(kind: .previous), at: 13, on: page)
            try board.set(key(kind: .next), at: 14, on: page)
        }
        return board
    }

    private func enable(_ pages: [UUID], in board: inout Board) throws {
        for page in pages { try board.setPageLocked(page, enabled: true) }
    }

    /// A rejected edit must throw and leave the board untouched.
    private func assertRejected(
        _ board: Board, _ expected: BoardError, line: UInt = #line, _ edit: (inout Board) throws -> Void
    ) {
        var copy = board
        XCTAssertThrowsError(try edit(&copy), line: line) {
            XCTAssertEqual($0 as? BoardError, expected, line: line)
        }
        XCTAssertEqual(copy, board, line: line)
    }

    /// Edits the stored JSON, bypassing every check, and decodes it without validating.
    private func tampered(_ board: Board, _ change: (inout [String: Any]) throws -> Void) throws -> Board {
        let data = try JSONEncoder().encode(board)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        try change(&object)
        return try JSONDecoder().decode(Board.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func editingSettings(
        _ board: Board, _ change: (inout [String: Any], inout [[String: Any]]) -> Void
    ) throws -> Board {
        try tampered(board) { object in
            var settings = try XCTUnwrap(object["pageSettings"] as? [String: Any])
            var records = try XCTUnwrap(settings["pages"] as? [[String: Any]])
            change(&settings, &records)
            settings["pages"] = records
            object["pageSettings"] = settings
        }
    }

    /// The same board as a file from before v6 would give it.
    private func legacy(_ board: Board, start: UUID) throws -> Board {
        try tampered(board) {
            $0["pageSettings"] = nil
            $0["lockedStart"] = start.uuidString
        }
    }

    // MARK: - Lock screen switches

    func testNewPagesAreOffAndNothingIsShown() throws {
        let board = try makeBoard(pages: 3)
        XCTAssertEqual(board.lockedPages, [])
        XCTAssertNil(board.activeLockedStart)
        XCTAssertEqual(board.lockedStart, board.pages[0], "Kept, but not in effect")
        XCTAssertEqual(board.reachableLockedPages, [])
        for page in board.pages {
            XCTAssertEqual(board.lockableKeyCount(page), 3)
            XCTAssertEqual(board.slots(page, locked: true), blank)
            XCTAssertNil(board.destination(from: page, index: 14, locked: true))
        }
    }

    func testAppendedPagesAreOffEvenWithVisibleKeys() throws {
        var board = try makeBoard(pages: 1)
        try enable(board.pages, in: &board)
        let start = board.activeLockedStart
        let added = UUID()
        try board.append([(id: added, name: nil, keys: [(index: 0, entry: key())])])
        XCTAssertEqual(board.pages.last, added)
        XCTAssertEqual(board.lockableKeyCount(added), 1)
        XCTAssertEqual(board.lockedPages, [board.pages[0]])
        XCTAssertEqual(board.activeLockedStart, start)
        XCTAssertNil(board.pageName(added))
    }

    func testFirstEnabledPageBecomesTheStart() throws {
        var board = try makeBoard(pages: 3)
        let pages = board.pages
        try board.setPageLocked(pages[1], enabled: true)
        XCTAssertEqual(board.activeLockedStart, pages[1])
        try board.setPageLocked(pages[0], enabled: true)
        XCTAssertEqual(board.activeLockedStart, pages[1], "Only a missing start is filled in")
        XCTAssertEqual(board.lockedPages, [pages[0], pages[1]])

        assertRejected(board, .pageNotLocked) { try $0.setStart(pages[2], locked: true) }
        assertRejected(board, .pageNotLocked) { try $0.setLockedStart(pages[2]) }
        assertRejected(board, .unknownPage) { try $0.setLockedStart(UUID()) }
        assertRejected(board, .unknownPage) { try $0.setPageLocked(UUID(), enabled: true) }
        try board.setStart(pages[0], locked: true)
        XCTAssertEqual(board.activeLockedStart, pages[0])

        try board.setLockedStart(nil)
        XCTAssertNil(board.activeLockedStart)
        XCTAssertEqual(board.lockedPages, [pages[0], pages[1]], "The switches stay")
        XCTAssertEqual(board.reachableLockedPages, [])
        for page in pages { XCTAssertEqual(board.slots(page, locked: true), blank) }
    }

    func testSwitchingOffTheStartLeavesNone() throws {
        var board = try makeBoard(pages: 2)
        let pages = board.pages
        try enable(pages, in: &board)
        try board.setPageLocked(pages[0], enabled: false)
        XCTAssertNil(board.activeLockedStart)
        XCTAssertEqual(board.lockedPages, [pages[1]])
        XCTAssertEqual(board.slots(pages[1], locked: true), blank)
    }

    func testLosingTheLastVisibleKeySwitchesThePageOffForGood() throws {
        var board = try makeBoard(pages: 2, navigation: false)
        let pages = board.pages
        try enable(pages, in: &board)
        for replacement in [nil, key(visible: false)] {
            var edited = board
            try edited.set(replacement, at: 0, on: pages[0])
            XCTAssertNil(edited.activeLockedStart)
            XCTAssertEqual(edited.lockedPages, [pages[1]])
            assertRejected(edited, .noLockableKeys) { try $0.setPageLocked(pages[0], enabled: true) }

            try edited.set(key(), at: 0, on: pages[0])
            XCTAssertNil(edited.activeLockedStart, "Neither comes back by itself")
            XCTAssertEqual(edited.lockedPages, [pages[1]])
            XCTAssertEqual(edited.slots(pages[0], locked: true), blank)
        }
    }

    func testFolderKeysCountByTheirContents() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let folder = try board.createFolder(name: "Folder")
        var link = key(kind: .folder)
        link.child = folder
        try board.set(link, at: 0, on: page)
        XCTAssertEqual(board.lockableKeyCount(page), 0)
        try board.set(key(), at: 1, on: folder)
        XCTAssertEqual(board.lockableKeyCount(page), 1)
        XCTAssertEqual([folder, UUID()].map(board.lockableKeyCount), [0, 0])

        try board.setPageLocked(page, enabled: true)
        XCTAssertNotNil(board.slots(folder, locked: true)[1])
        try board.set(nil, at: 1, on: folder)
        XCTAssertNil(board.activeLockedStart, "An edit inside the folder counts too")
        XCTAssertEqual(board.lockedPages, [])
    }

    // MARK: - Locked navigation

    func testLockedNavigationSkipsPagesThatAreOff() throws {
        var board = try makeBoard(pages: 4)
        let pages = board.pages
        try enable([pages[0], pages[2], pages[3]], in: &board)
        XCTAssertEqual(board.reachableLockedPages, [pages[0], pages[2], pages[3]])
        XCTAssertEqual([0, 2, 3].map { board.destination(from: pages[$0], index: 14, locked: true) },
                       [pages[2], pages[3], pages[0]])
        XCTAssertEqual([0, 2, 3].map { board.destination(from: pages[$0], index: 13, locked: true) },
                       [pages[3], pages[0], pages[2]])
        XCTAssertEqual(board.slots(pages[1], locked: true), blank)
        XCTAssertEqual(board.destination(from: pages[0], index: 14, locked: false), pages[1])
    }

    func testUnreachablePagesStaySwitchedOnButBlank() throws {
        var board = try makeBoard(pages: 3, navigation: false)
        let pages = board.pages
        try board.set(usage(.codex), at: 1, on: pages[2])
        try enable(pages, in: &board)
        XCTAssertEqual(board.lockedPages, pages)
        XCTAssertEqual(board.reachableLockedPages, [pages[0]])
        for page in pages.dropFirst() { XCTAssertEqual(board.slots(page, locked: true), blank) }
        XCTAssertEqual(board.quotaAccounts(locked: true), [])

        try board.set(key(kind: .previous), at: 1, on: pages[0])
        XCTAssertEqual(board.reachableLockedPages, [pages[0], pages[2]])
        XCTAssertNotNil(board.slots(pages[2], locked: true)[0])
        XCTAssertEqual(board.quotaAccounts(locked: true), [.codex])
    }

    func testPageKeysInASharedFolderFollowTheRootInUse() throws {
        var board = try makeBoard(pages: 4, navigation: false)
        let pages = board.pages
        let folder = try board.createFolder(name: "Shared")
        try board.set(key(tap: .nextPage, long: .previousPage), at: 1, on: folder)
        for page in [pages[0], pages[1], pages[2]] { try board.set(key(tap: .folder(folder)), at: 1, on: page) }
        try enable([pages[0], pages[2], pages[3]], in: &board)

        XCTAssertEqual(board.reachableLockedPages, [pages[0], pages[2], pages[3]])
        XCTAssertEqual(board.destination(from: folder, index: 1, locked: true, path: [pages[0]]), pages[2])
        XCTAssertEqual(board.destination(from: folder, index: 1, locked: true, path: [pages[2]]), pages[3])
        XCTAssertEqual(board.destination(from: folder, index: 1, locked: true, longPress: true, path: [pages[0]]), pages[3])
        XCTAssertNil(board.destination(from: folder, index: 1, locked: true, path: [pages[1]]), "That page is off")
        XCTAssertEqual(board.destination(from: folder, index: 0, locked: true, path: [pages[2]]), pages[2])
        XCTAssertEqual(board.destination(from: folder, index: 0, locked: true), pages[0])
    }

    func testFoldersOpenOnlyBelowAReachablePage() throws {
        var board = try makeBoard(pages: 2, navigation: false)
        let pages = board.pages
        let folder = try board.createFolder(name: "Folder")
        try board.set(usage(.claudeMax), at: 1, on: folder)
        try board.set(key(tap: .folder(folder)), at: 1, on: pages[1])
        try enable(pages, in: &board)
        XCTAssertEqual(board.slots(folder, locked: true), blank)
        XCTAssertFalse(board.canEnter(from: pages[1], index: 1, longPress: false, locked: true))
        XCTAssertNil(board.destination(from: folder, index: 0, locked: true, path: [pages[1]]))
        XCTAssertEqual(board.quotaAccounts(locked: true), [])

        try board.setLockedStart(pages[1])
        XCTAssertNotNil(board.slots(folder, locked: true)[1])
        XCTAssertEqual(board.destination(from: pages[1], index: 1, locked: true), folder)
        XCTAssertEqual(board.quotaAccounts(locked: true), [.claudeMax])
    }

    func testPageExitLooksIntoNestedFolders() throws {
        var board = try makeBoard(pages: 2, navigation: false)
        let pages = board.pages
        let outer = try board.createFolder(name: "Outer"), inner = try board.createFolder(name: "Inner")
        try board.set(key(tap: .folder(inner)), at: 1, on: outer)
        try board.set(key(tap: .folder(outer)), at: 1, on: pages[0])
        XCTAssertFalse(board.hasPageExit(pages[0], locked: false))
        try board.set(key(tap: .nextPage, visible: false), at: 1, on: inner)
        try board.set(key(), at: 2, on: inner)
        XCTAssertTrue(board.hasPageExit(pages[0], locked: false))
        XCTAssertFalse(board.hasPageExit(pages[1], locked: false))

        try enable([pages[0]], in: &board)
        try board.set(key(tap: .nextPage), at: 1, on: inner)
        XCTAssertFalse(board.hasPageExit(pages[0], locked: true), "There is no other page to go to")
        try enable([pages[1]], in: &board)
        XCTAssertTrue(board.hasPageExit(pages[0], locked: true))
        try board.set(key(tap: .nextPage, visible: false), at: 1, on: inner)
        XCTAssertFalse(board.hasPageExit(pages[0], locked: true))

        let list = MultiAction(name: "List", steps: [
            MultiStep(command: .delay(1)), MultiStep(command: .page(pages[0])),
        ])
        try board.saveMulti(list)
        try board.set(key(tap: .multi(list.id)), at: 1, on: pages[1])
        XCTAssertTrue(board.hasPageExit(pages[1], locked: false))
        XCTAssertFalse(board.hasPageExit(pages[1], locked: true), "Lists never run while locked")
        XCTAssertFalse(board.hasPageExit(outer, locked: false))
    }

    // MARK: - Names

    func testNamesAreTrimmedAndFallBackToTheNumber() throws {
        var board = try makeBoard(pages: 2)
        let pages = board.pages
        XCTAssertNil(board.pageName(pages[1]))
        XCTAssertEqual(pages.map(board.pageLabel), ["페이지 1", "페이지 2"])
        try board.renamePage(pages[1], to: "  방송 \n")
        XCTAssertEqual(board.pageName(pages[1]), "방송")
        try board.movePage(pages[1], to: 0)
        XCTAssertEqual(board.pages.map(board.pageLabel), ["방송", "페이지 2"])
        try board.renamePage(pages[1], to: " ")
        XCTAssertNil(board.pageName(pages[1]))
        XCTAssertEqual(board.pageLabel(pages[1]), "페이지 1")
    }

    func testAmbiguousNamesAreRejected() throws {
        var board = try makeBoard(pages: 2)
        let pages = board.pages
        try board.renamePage(pages[0], to: "Home")
        for name in ["Home", " home ", "ＨＯＭＥ"] {
            assertRejected(board, .duplicatePageName) { try $0.renamePage(pages[1], to: name) }
        }
        for name in ["페이지 1", "페이지2", "페이지  99", "페이지 ３"] {
            assertRejected(board, .reservedPageName) { try $0.renamePage(pages[1], to: name) }
        }
        assertRejected(board, .unknownPage) { try $0.renamePage(UUID(), to: "X") }
        XCTAssertThrowsError(try board.renamePage(pages[1], to: String(repeating: "가", count: 65))) {
            XCTAssertEqual($0 as? DeckError, .invalidTitle)
        }
        for name in ["페이지", "페이지 1번", "2"] {
            try board.renamePage(pages[1], to: name)
            XCTAssertEqual(board.pageLabel(pages[1]), name)
        }
        XCTAssertNoThrow(try board.renamePage(pages[0], to: "home"), "A page may change its own case")
    }

    // MARK: - Order and deletion

    func testMoveUsesTheFinalIndex() throws {
        var board = try makeBoard(pages: 3)
        let pages = board.pages
        try enable(pages, in: &board)
        try board.renamePage(pages[0], to: "Home")
        let before = board
        try board.movePage(pages[0], to: 2)
        XCTAssertEqual(board.pages, [pages[1], pages[2], pages[0]])
        XCTAssertEqual(board.lockedPages, board.pages)
        XCTAssertEqual(board.activeLockedStart, pages[0])
        XCTAssertEqual(board.normalStart, pages[0])
        XCTAssertEqual(board.pageName(pages[0]), "Home")
        for locked in [false, true] {
            XCTAssertEqual(board.destination(from: pages[2], index: 14, locked: locked), pages[0])
        }
        for page in pages { XCTAssertEqual(board.slots(page), before.slots(page)) }
        try board.movePage(pages[0], to: 0)
        XCTAssertEqual(board, before)
        for index in [-1, 3] { assertRejected(board, .invalidIndex) { try $0.movePage(pages[0], to: index) } }
        assertRejected(board, .unknownPage) { try $0.movePage(UUID(), to: 0) }
    }

    func testDeleteProtectsStartsAndKeepsSharedItems() throws {
        var board = try makeBoard(pages: 3)
        let pages = board.pages
        let folder = try board.createFolder(name: "Folder")
        let list = MultiAction(name: "List", steps: [MultiStep(command: .delay(1)), MultiStep(command: .delay(2))])
        try board.saveMulti(list)
        try board.set(key(tap: .folder(folder), long: .multi(list.id)), at: 1, on: pages[1])
        try enable([pages[1], pages[2]], in: &board)

        assertRejected(board, .protectedStart) { try $0.deletePage(pages[0]) }
        assertRejected(board, .protectedStart) { try $0.deletePage(pages[1]) }
        for id in [folder, UUID()] { assertRejected(board, .unknownPage) { try $0.deletePage(id) } }

        // Without an active start, the page that was one can go, and nothing else opens instead.
        try board.setLockedStart(nil)
        try board.deletePage(pages[1])
        XCTAssertEqual(board.pages, [pages[0], pages[2]])
        XCTAssertFalse(board.contains(pages[1]))
        XCTAssertNil(board.activeLockedStart)
        XCTAssertEqual(board.lockedStart, pages[0])
        XCTAssertEqual(board.lockedPages, [pages[2]])
        XCTAssertEqual(board.folderIDs, [folder])
        XCTAssertEqual(board.multis.map(\.id), [list.id])
        XCTAssertEqual(try board.validated(), board)
    }

    func testListsProtectTheirPageEvenWithoutAKey() throws {
        var board = try makeBoard(pages: 2)
        let page = board.pages[1]
        let list = MultiAction(name: "List", steps: [MultiStep(command: .delay(1)), MultiStep(command: .page(page))])
        try board.saveMulti(list)
        XCTAssertEqual(board.multis(toPage: page).map(\.id), [list.id])
        assertRejected(board, .pageInUse) { try $0.deletePage(page) }
        try board.deleteMulti(list.id)
        XCTAssertNoThrow(try board.deletePage(page))
    }

    // MARK: - Storage

    func testSettingsRoundTrip() throws {
        var board = try makeBoard(pages: 3)
        try enable([board.pages[2], board.pages[0]], in: &board)
        try board.renamePage(board.pages[1], to: "방송")
        for start in [board.pages[0], nil] {
            try board.setLockedStart(start)
            let decoded = try tampered(board) { _ in }.validated()
            XCTAssertEqual(decoded, board)
            XCTAssertEqual(decoded.activeLockedStart, start)
            XCTAssertEqual(decoded.lockedPages, board.lockedPages)
            XCTAssertEqual(decoded.reachableLockedPages, board.reachableLockedPages)
            XCTAssertEqual(decoded.pageName(board.pages[1]), "방송")
        }
    }

    func testMalformedSettingsAreRejected() throws {
        var board = try makeBoard(pages: 2)
        try enable([board.pages[0]], in: &board)
        XCTAssertNoThrow(try editingSettings(board) { _, _ in }.validated())
        let changes: [(name: String, change: (inout [String: Any], inout [[String: Any]]) -> Void)] = [
            ("missing", { $1.removeLast() }),
            ("repeated", { $1[1] = $1[0] }),
            ("extra", { $1.append($1[0]) }),
            ("unknown page", { $1[1]["id"] = UUID().uuidString }),
            ("start on a page that is off", { $1[0]["locked"] = false }),
            ("same names", { $1[0]["name"] = "A"; $1[1]["name"] = "a" }),
            ("number as name", { $1[1]["name"] = "페이지 1" }),
            ("no start field", { settings, _ in settings["hasLockedStart"] = nil }),
            ("no lock field", { $1[1]["locked"] = nil }),
            ("no name field", { $1[1]["name"] = nil }),
            ("lock type", { $1[1]["locked"] = "true" }),
        ]
        for item in changes {
            XCTAssertThrowsError(try editingSettings(board, item.change).validated(), item.name)
        }
        XCTAssertThrowsError(try tampered(board) { $0["pageSettings"] = nil }.validated(), "absent")
        XCTAssertThrowsError(try tampered(board) { $0["pageSettings"] = NSNull() }.validated(), "null")
    }

    func testStoredSwitchOnAPageWithoutVisibleKeysIsTurnedOff() throws {
        let board = Board(first: [])
        let stored = try editingSettings(board) { settings, records in
            settings["hasLockedStart"] = true
            records[0]["locked"] = true
        }
        XCTAssertEqual(try stored.validated(), board)
    }

    // MARK: - Boards from before v6

    func testMigrationKeepsOnlyWhatTheOldStartLedTo() throws {
        // The start leads back to the last page. The blank third page was a dead end for the second.
        var old = try makeBoard(pages: 5, navigation: false)
        let pages = old.pages
        try old.set(key(kind: .previous), at: 1, on: pages[0])
        try old.set(key(kind: .next), at: 1, on: pages[1])
        try old.set(nil, at: 0, on: pages[2])
        var migrated = try legacy(old, start: pages[0])
        XCTAssertFalse(migrated.hasPageSettings)
        XCTAssertThrowsError(try migrated.validated())
        try migrated.migratePageSettings()
        XCTAssertTrue(migrated.hasPageSettings)
        XCTAssertEqual(migrated.activeLockedStart, pages[0])
        XCTAssertEqual(migrated.lockedPages, [pages[0], pages[4]])
        XCTAssertEqual(migrated.reachableLockedPages, [pages[0], pages[4]])
        for page in pages { XCTAssertEqual(migrated.slots(page), old.slots(page)) }

        var second = try legacy(old, start: pages[1])
        try second.migratePageSettings()
        XCTAssertEqual(second.lockedPages, [pages[1]], "The page beyond the blank one was out of reach")
    }

    func testMigrationFollowsSharedFoldersAndTheirPermissions() throws {
        let server = UUID()
        for controlLocked in [false, true] {
            var old = try makeBoard(pages: 2, navigation: false)
            let pages = old.pages
            let climate = HABinding(serverID: server, entityID: "climate.room")
            let folder = try old.createFolder(name: "Presets", climate: climate)
            try old.set(key(tap: .nextPage), at: 1, on: folder)
            let binding = HABinding(serverID: server, entityID: "climate.room", controlLocked: controlLocked)
            try old.set(key(tap: .ha(binding), long: .folder(folder)), at: 1, on: pages[0])
            var migrated = try legacy(old, start: pages[0])
            try migrated.migratePageSettings()
            XCTAssertEqual(migrated.lockedPages, controlLocked ? pages : [pages[0]])
            XCTAssertEqual(migrated.slots(folder, locked: true) == blank, !controlLocked)
        }
    }

    func testMigrationOfABlankStartOpensNothing() throws {
        var old = try makeBoard(pages: 3)
        let pages = old.pages
        for index in [0, 13, 14] { try old.set(nil, at: index, on: pages[1]) }
        var migrated = try legacy(old, start: pages[1])
        try migrated.migratePageSettings()
        XCTAssertNil(migrated.activeLockedStart)
        XCTAssertEqual(migrated.lockedStart, pages[1])
        XCTAssertEqual(migrated.lockedPages, [])
        XCTAssertEqual(migrated.pages, pages)
    }

    func testMigrationRejectsDamageAndKeepsExistingSettings() throws {
        let old = try makeBoard(pages: 2)
        var damaged = try legacy(old, start: UUID())
        let before = damaged
        XCTAssertThrowsError(try damaged.migratePageSettings())
        XCTAssertEqual(damaged, before)

        var current = old
        try current.migratePageSettings()
        XCTAssertEqual(current, old, "Nothing is switched on for a board that has settings")
    }

    // MARK: - Import issues

    func testAnActionClearsTheImportIssue() throws {
        var board = Board(first: [])
        let page = board.normalStart
        var entry = key(visible: false)
        entry.importIssue = .unsupported
        try board.set(entry, at: 0, on: page)
        XCTAssertEqual(board.slots(page)[0]?.importIssue, .unsupported)
        entry.action = .nextPage
        try board.set(entry, at: 0, on: page)
        XCTAssertNil(board.slots(page)[0]?.importIssue)
        XCTAssertEqual(board.slots(page)[0]?.action, .nextPage)
    }
}

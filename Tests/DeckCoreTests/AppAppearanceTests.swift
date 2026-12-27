import Foundation
import XCTest
@testable import DeckCore

/// AC-061, AC-062, AC-058. Synthetic pixels and targets only.
final class AppAppearanceTests: XCTestCase {
    private let target = AppTarget(path: "/Example.app", bundleID: "test.example", identity: "original")
    private let changed = AppTarget(path: "/Example.app", bundleID: "test.example", identity: "replaced")
    private let bytes = Data(repeating: 123, count: 64 * 64 * 4)

    private func makeEntry() throws -> Entry {
        var tile = Tile(title: "", symbol: "", colorIndex: 0)
        tile.appIcon = try XCTUnwrap(AppIcon(rgba: bytes))
        var key = Entry(tile: tile, visible: true)
        key.appBackground = AppBackground(target: target, running: 0, stopped: 0xFFFFFF, showLocked: true)
        return key
    }

    func testStrictIconSizeAndColors() throws {
        XCTAssertNil(AppIcon(rgba: bytes.dropLast()))
        XCTAssertNil(AppIcon(rgba: bytes + Data([0])))
        var straightAlpha = bytes
        straightAlpha[straightAlpha.endIndex - 1] = 0
        XCTAssertNil(AppIcon(rgba: straightAlpha))
        let bad = try JSONEncoder().encode(bytes.dropLast())
        XCTAssertThrowsError(try JSONDecoder().decode(AppIcon.self, from: bad))
        var board = Board(first: [])
        let initial = board
        var entry = try makeEntry()
        let badTarget = AppTarget(path: "bad", bundleID: "test.example", identity: "bad")
        let disguised = AppTarget(path: "/Site.app", bundleID: "com.apple.Safari.WebApp.\(UUID().uuidString)",
                                  identity: "web")
        let malformed = AppTarget(path: "/Site.app", bundleID: "com.apple.Safari.WebApp.invalid",
                                  identity: "web", isWebApp: true)
        let fake = AppTarget(path: "/Site.app", bundleID: "com.apple.Safari", identity: "web", isWebApp: true)
        for invalid in [AppBackground(target: badTarget), AppBackground(target: disguised),
                        AppBackground(target: malformed), AppBackground(target: fake),
                        AppBackground(target: target, running: -1),
                        AppBackground(target: target, stopped: 0x1000000)] {
            entry.appBackground = invalid
            XCTAssertThrowsError(try board.set(entry, at: 0, on: board.normalStart))
            XCTAssertEqual(board, initial)
        }
    }

    // AC-062. Even a change of UUID alone must require fresh disclosure consent.
    func testWebAppBackgroundIdentityAndLockConsent() throws {
        func site() -> AppTarget {
            AppTarget(path: "/Site.app", bundleID: "com.apple.Safari.WebApp.\(UUID().uuidString)",
                      identity: "fixture", isWebApp: true)
        }
        let first = site(), second = site()
        var board = Board(first: [])
        let page = board.normalStart
        var entry = try makeEntry()
        entry.appBackground = AppBackground(target: first)
        XCTAssertEqual(entry.appBackground?.showLocked, false)
        entry.appBackground?.showLocked = true
        try board.set(entry, at: 0, on: page)
        let current = board
        entry.appBackground?.target = second
        XCTAssertEqual(entry.appBackground?.showLocked, false)
        try board.set(entry, at: 1, on: page)
        let stored = try StoredBoard(board: StoredBoard.encode(board))
        XCTAssertEqual(stored.version, 6)
        let slots = stored.board.slots(page)
        XCTAssertEqual(slots[0]?.appBackground, AppBackground(target: first, showLocked: true))
        XCTAssertEqual(slots[1]?.appBackground, AppBackground(target: second))

        entry.appBackground?.showLocked = true
        try board.set(entry, at: 0, on: page)
        let restored = try BoardRestore.plan(current: current, backup: board, pages: nil,
                                             trusted: true, allowDisplay: true, allowExecution: true)
        XCTAssertEqual(restored.dynamicChanges.count, 1)
        XCTAssertEqual(restored.board.slots(page)[0]?.appBackground, AppBackground(target: second))
    }

    func testV6RoundTripWithoutNewFieldsAndWithIndependentInputs() throws {
        var board = Board(first: [Tile(title: "기존", symbol: "star", colorIndex: 2)])
        let page = board.normalStart
        let previous = try StoredBoard.encode(board)
        for field in ["appIcon", "appBackground"] { XCTAssertNil(previous.range(of: Data(field.utf8))) }
        XCTAssertEqual(try StoredBoard(board: previous).board, board)
        var entry = try makeEntry()
        try board.set(entry, at: 1, on: page)
        entry.tile.title = "이름"
        entry.tile.subtitle = "둘째 줄"
        entry.action = .discord(DiscordBinding(.mute, muteWhileLocked: true))
        entry.longAction = .nextPage
        entry.serviceDisplay = .recording
        entry.serviceLocked = true
        try board.set(entry, at: 2, on: page)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "board.json")
        try BoardStore(url: url).save(board)
        XCTAssertEqual(try BoardStore(url: url).load(), board)
        let file = try StoredBoard(board: Data(contentsOf: url))
        XCTAssertEqual(file.version, 6)
        XCTAssertEqual(file.board, board)
        let slots = file.board.slots(page)
        XCTAssertNil(slots[1]?.tile.firstCaption)
        XCTAssertEqual(slots[1]?.tile.appIcon?.rgba, bytes)
        XCTAssertNil(slots[1]?.action)
        entry.tile.symbol = "app.fill"
        XCTAssertEqual(slots[2], entry)
    }

    func testRetargetAndHidingEndPermission() throws {
        var entry = try makeEntry()
        entry.appBackground?.target = changed
        XCTAssertEqual(entry.appBackground?.showLocked, false)
        entry.appBackground?.showLocked = true
        entry.visible = false
        var board = Board(first: [])
        let page = board.normalStart
        try board.set(entry, at: 0, on: page)
        XCTAssertEqual(board.slots(page)[0]?.appBackground?.showLocked, false)
        let folder = try board.createFolder(name: "Folder")
        try board.set(try makeEntry(), at: 1, on: folder)
        entry.kind = .folder
        entry.child = folder
        try board.set(entry, at: 2, on: page)
        XCTAssertEqual(board.slots(page)[2]?.appBackground?.showLocked, true)
        try board.set(nil, at: 1, on: folder)
        XCTAssertEqual(board.slots(page)[2]?.appBackground?.showLocked, false)
    }

    func testNavigationAndFolderPermissionsFollowServiceRules() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let folder = try board.createFolder(name: "Folder")
        try board.set(try makeEntry(), at: 1, on: folder)
        var key = try makeEntry()
        key.serviceDisplay = .recording
        key.serviceLocked = true
        let keys: [(UUID, Int, KeyKind)] = [(page, 0, .next), (page, 1, .previous),
                                           (page, 2, .folder), (folder, 0, .back)]
        for (panel, index, kind) in keys {
            key.kind = kind
            key.visible = false // Always derived for these keys.
            key.child = kind == .folder ? folder : nil
            try board.set(key, at: index, on: panel)
        }
        try board.setPageLocked(page, enabled: true)
        try board.setLockedStart(page)
        let stored = try StoredBoard(board: StoredBoard.encode(board)).board
        for allowed in [false, true] {
            let restored = try BoardRestore.plan(current: Board(first: []), backup: stored, pages: nil,
                                                 trusted: true, allowDisplay: true, allowDynamic: allowed)
            for (panel, index, _) in keys {
                let slot = try XCTUnwrap(restored.board.slots(panel, locked: true)[index])
                XCTAssertEqual(slot.serviceLocked == true, allowed)
                XCTAssertEqual(slot.appBackground?.showLocked, allowed)
            }
        }
        try board.set(nil, at: 1, on: folder)
        let hidden = try XCTUnwrap(board.slots(page)[2])
        XCTAssertFalse(hidden.visible)
        XCTAssertEqual(hidden.serviceLocked, false)
        XCTAssertEqual(hidden.appBackground?.showLocked, false)
    }

    func testLockComparisonSeparatesIconFromAppStatus() throws {
        var board = Board(first: [])
        let page = board.normalStart
        var entry = try makeEntry()
        try board.set(entry, at: 0, on: page)
        let current = board
        let same = try BoardRestore.plan(current: current, backup: board, pages: nil, trusted: true)
        XCTAssertEqual(same.board, current)
        XCTAssertTrue(same.dynamicChanges.isEmpty)
        entry.appBackground?.running = 0x345678
        try board.set(entry, at: 0, on: page)
        let recolored = try BoardRestore.plan(current: current, backup: board, pages: nil, trusted: true)
        XCTAssertTrue(recolored.dynamicChanges.isEmpty)
        XCTAssertEqual(recolored.board, board)
        entry.appBackground?.target = changed
        entry.appBackground?.showLocked = true
        try board.set(entry, at: 0, on: page)
        let denied = try BoardRestore.plan(current: current, backup: board, pages: nil, trusted: true,
                                           allowDisplay: true, allowExecution: true)
        XCTAssertEqual(denied.dynamicChanges.count, 1)
        XCTAssertTrue(denied.displayChanges.isEmpty)
        XCTAssertEqual(denied.board.slots(page)[0]?.appBackground?.showLocked, false)
        entry.tile.appIcon = AppIcon(rgba: Data(repeating: 13, count: bytes.count))
        try board.set(entry, at: 0, on: page)
        let hidden = try BoardRestore.plan(current: current, backup: board, pages: nil, trusted: true,
                                           allowDynamic: true, allowExecution: true)
        XCTAssertEqual(hidden.displayChanges.count, 1)
        XCTAssertEqual(hidden.board.slots(page)[0]?.visible, false)
        XCTAssertEqual(hidden.board.slots(page)[0]?.appBackground?.showLocked, false)
    }
}

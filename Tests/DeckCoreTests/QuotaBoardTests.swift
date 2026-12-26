import Foundation
import XCTest
@testable import DeckCore

/// Usage keys: what they show, what they may do while locked, which accounts a board needs, and how they are stored.
final class QuotaBoardTests: XCTestCase {
    private let server = UUID()
    private let displays: [ServiceDisplay] = [.claudeMax, .claudePro, .codex]

    // MARK: - Helpers

    private func key(
        _ service: ServiceDisplay? = nil, locked: Bool? = nil, kind: KeyKind = .regular,
        tap: KeyAction? = nil, long: KeyAction? = nil, visible: Bool = true
    ) -> Entry {
        var entry = Entry(tile: Tile(title: "Key", symbol: "star", colorIndex: 0), kind: kind, visible: visible)
        entry.action = tap
        entry.longAction = long
        entry.serviceDisplay = service
        entry.serviceLocked = locked
        return entry
    }

    private func refresh(_ target: QuotaTarget, allowLocked: Bool = false) -> KeyAction {
        .quota(QuotaBinding(target, allowLocked: allowLocked))
    }

    private func assertRejected(_ entry: Entry, on board: Board, _ name: String, line: UInt = #line) {
        var copy = board
        XCTAssertThrowsError(try copy.set(entry, at: 9, on: board.normalStart), name, line: line) {
            XCTAssertEqual($0 as? BoardError, .invalidStructure, name, line: line)
        }
        XCTAssertEqual(copy, board, name, line: line)
    }

    private func entryJSON(_ fields: String, kind: String = "regular", visible: Bool = true) -> String {
        #"{"tile":{"title":"키","symbol":"star","colorIndex":0},"kind":"\#(kind)","visible":\#(visible),"suppressDefaultLong":false\#(fields)}"#
    }

    private func slotsJSON(_ entries: [String]) -> String {
        "[" + (entries + Array(repeating: "null", count: 15 - entries.count)).joined(separator: ",") + "]"
    }

    /// The board part of a v5 file with one page, followed by any other panels.
    /// With `showsPage`, it has the page settings of v6, and the page is the active locked start.
    private func boardJSON(_ entries: [String], others: String = "", showsPage: Bool = false) -> String {
        let page = #"{"id":"\#(BoardFixtures.first)","name":"","locked":true}"#
        let settings = showsPage ? #""pageSettings":{"hasLockedStart":true,"pages":[\#(page)]},"# : ""
        return """
        {"pages":["\(BoardFixtures.first)"],"normalStart":"\(BoardFixtures.first)",
        "lockedStart":"\(BoardFixtures.first)","usesCommonTiming":true,\(settings)
        "panels":[{"id":"\(BoardFixtures.first)","slots":\(slotsJSON(entries))}\(others)]}
        """
    }

    private func file(_ entries: String...) -> Data {
        Data(#"{"version":5,"board":\#(boardJSON(entries))}"#.utf8)
    }

    // MARK: - Showing usage

    func testAccountsAndDisplaysMapToEachOther() {
        XCTAssertEqual(ServiceDisplay.allCases.filter { $0.quotaTarget != nil }, displays)
        XCTAssertEqual(displays.map(\.quotaTarget), [.claudeMax, .claudePro, .codex])
        XCTAssertNil(QuotaTarget.all.quotaDisplay)
        for target in QuotaTarget.allCases {
            XCTAssertEqual(ServiceDisplay.suggested(for: refresh(target)), target.quotaDisplay)
            if target != .all { XCTAssertEqual(target.quotaDisplay?.quotaTarget, target) }
        }
    }

    func testRefreshActionNeverReplacesAChoice() {
        XCTAssertEqual(key(tap: refresh(.claudePro)).effectiveService, .claudePro)
        XCTAssertEqual(key(long: refresh(.codex)).effectiveService, .codex)
        XCTAssertNil(key(tap: refresh(.all), long: refresh(.codex)).effectiveService)
        XCTAssertNil(key(.fixed, tap: refresh(.claudeMax)).effectiveService)
        XCTAssertEqual(key(.codex, tap: refresh(.claudeMax)).effectiveService, .codex)
        XCTAssertEqual(key(.recording, tap: refresh(.claudeMax)).effectiveService, .recording)
    }

    // MARK: - Permissions

    func testLockedRefreshNeedsAVisibleKey() throws {
        var board = Board(first: [])
        let page = board.normalStart
        for target in QuotaTarget.allCases {
            let allowed = refresh(target, allowLocked: true)
            for entry in [key(tap: allowed), key(long: allowed), key(tap: refresh(target), visible: false)] {
                try board.set(entry, at: 0, on: page)
                XCTAssertEqual(board.slots(page)[0], entry)
            }
            assertRejected(key(tap: allowed, visible: false), on: board, "hidden tap")
            assertRejected(key(long: allowed, visible: false), on: board, "hidden long press")
        }
        XCTAssertFalse(QuotaBinding(.all).allowLocked)
        // A temporary Discord hold leaves no room for a long press, whatever it does.
        let hold = KeyAction.discord(DiscordBinding(.talk))
        assertRejected(key(tap: hold, long: refresh(.codex)), on: board, "long press on a hold")
    }

    func testRefreshAndDisplayPermissionsAreSeparate() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let allowed = refresh(.claudeMax, allowLocked: true)
        assertRejected(key(locked: true, tap: allowed), on: board, "inferred state")
        assertRejected(key(.fixed, locked: true, tap: allowed), on: board, "fixed")
        assertRejected(key(.claudeMax, locked: true, visible: false), on: board, "hidden")

        for entry in [key(tap: allowed), key(.claudeMax, tap: allowed), key(.claudeMax, locked: false, tap: allowed)] {
            try board.set(entry, at: 0, on: page)
            XCTAssertNotEqual(board.slots(page)[0]?.serviceLocked, true)
            XCTAssertEqual(board.quotaAccounts(locked: false), [.claudeMax])
            try board.setPageLocked(page, enabled: true)
            XCTAssertEqual(board.quotaAccounts(locked: true), [], "Refreshing must not reveal the value")
        }
        let shown = key(.claudeMax, locked: true, tap: refresh(.claudeMax))
        try board.set(shown, at: 0, on: page)
        XCTAssertEqual(board.slots(page, locked: true)[0], shown, "Showing must not allow refreshing")
        XCTAssertEqual(board.quotaAccounts(locked: true), [.claudeMax])
    }

    // MARK: - Accounts of a board

    func testOnlyShownAccountsCount() throws {
        var board = Board(first: [])
        let first = board.normalStart, second = try board.addPage()
        XCTAssertEqual(board.quotaAccounts(locked: false), [])

        var home = key(tap: refresh(.claudePro))
        home.display = KeyDisplay(kind: .sensor, serverID: server, entityID: "sensor.power", showLocked: true)
        let others = [
            key(.fixed, tap: refresh(.claudeMax, allowLocked: true)), key(tap: refresh(.all, allowLocked: true)),
            key(.microphone, locked: true, tap: refresh(.codex)), key(tap: .nextPage, long: refresh(.codex)), home,
        ]
        for (index, entry) in others.enumerated() { try board.set(entry, at: index, on: first) }
        try board.setPageLocked(first, enabled: true)
        for locked in [false, true] { XCTAssertEqual(board.quotaAccounts(locked: locked), []) }

        // Every page counts, not just the start pages, and so does a key that does nothing else.
        try board.set(key(.codex, locked: true, kind: .next), at: 14, on: second)
        try board.setPageLocked(second, enabled: true)
        try board.set(key(.claudePro, visible: false), at: 13, on: second)
        XCTAssertEqual(board.quotaAccounts(locked: false), [.claudePro, .codex])
        XCTAssertEqual(board.quotaAccounts(locked: true), [.codex])
    }

    /// Three pages that show Claude Max, Claude Pro and Codex while locked, without any navigation.
    private func threePages() throws -> Board {
        var board = Board(first: [])
        for _ in 0..<2 { _ = try board.addPage() }
        for (page, display) in zip(board.pages, displays) { try board.set(key(display, locked: true), at: 0, on: page) }
        for id in board.pages { try board.setPageLocked(id, enabled: true) }
        return board
    }

    func testLockedPagesCountOnlyIfAVisibleKeyLeadsThere() throws {
        let board = try threePages()
        XCTAssertEqual(board.quotaAccounts(locked: false), [.claudeMax, .claudePro, .codex])
        for (page, account) in zip(board.pages, [QuotaTarget.claudeMax, .claudePro, .codex]) {
            var moved = board
            try moved.setStart(page, locked: true)
            XCTAssertEqual(moved.quotaAccounts(locked: true), [account], "Only the locked start page")
        }

        let start = board.lockedStart
        let forward = [key(kind: .next), key(tap: .nextPage), key(tap: refresh(.all), long: .nextPage)]
        let backward = [key(kind: .previous), key(tap: .previousPage), key(tap: refresh(.all), long: .previousPage)]
        for (entries, neighbor) in [(forward, QuotaTarget.claudePro), (backward, QuotaTarget.codex)] {
            for entry in entries {
                var linked = board
                try linked.set(entry, at: 1, on: start)
                XCTAssertEqual(linked.quotaAccounts(locked: true), [.claudeMax, neighbor])
                guard entry.kind == .regular else { continue }
                var hidden = entry
                hidden.visible = false
                try linked.set(hidden, at: 1, on: start)
                XCTAssertEqual(linked.quotaAccounts(locked: true), [.claudeMax])
                XCTAssertEqual(linked.quotaAccounts(locked: false), [.claudeMax, .claudePro, .codex])
            }
        }
    }

    func testLockedPagesWrapAround() throws {
        var board = try threePages()
        let last = board.pages[2]
        try board.setStart(last, locked: true)
        try board.set(key(kind: .next), at: 1, on: last)
        XCTAssertEqual(board.destination(from: last, index: 1, locked: true), board.pages[0])
        XCTAssertEqual(board.quotaAccounts(locked: true), [.codex, .claudeMax])
        // Going on from there closes the circle.
        try board.set(key(tap: .nextPage), at: 1, on: board.pages[0])
        try board.set(key(kind: .next), at: 1, on: board.pages[1])
        XCTAssertEqual(board.quotaAccounts(locked: true), [.claudeMax, .claudePro, .codex])
    }

    func testPageKeysInSharedFoldersStartFromTheRouteTaken() throws {
        var board = try threePages()
        let first = board.pages[0], second = board.pages[1]
        let outer = try board.createFolder(name: "Outer")
        let inner = try board.createFolder(name: "Inner")
        try board.set(key(tap: .nextPage), at: 1, on: inner)
        try board.set(key(long: .folder(inner)), at: 1, on: outer)
        XCTAssertEqual(board.quotaAccounts(locked: true), [.claudeMax], "Nothing opens the folders")

        try board.set(key(tap: .folder(outer)), at: 1, on: first)
        XCTAssertEqual(board.destination(from: inner, index: 1, locked: true, path: [first, outer]), second)
        XCTAssertEqual(board.quotaAccounts(locked: true), [.claudeMax, .claudePro])

        // The same folder leads one page further from the second page.
        try board.set(key(tap: .folder(inner)), at: 1, on: second)
        XCTAssertEqual(board.destination(from: inner, index: 1, locked: true, path: [second]), board.pages[2])
        XCTAssertEqual(board.quotaAccounts(locked: true), [.claudeMax, .claudePro, .codex])

        // Without the first step, the second page and its own link are out of reach.
        try board.set(key(tap: .folder(outer), visible: false), at: 1, on: first)
        XCTAssertEqual(board.quotaAccounts(locked: true), [.claudeMax])
        XCTAssertEqual(board.quotaAccounts(locked: false), [.claudeMax, .claudePro, .codex])
    }

    func testFoldersCountOnlyThroughAnOpenRoute() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let outer = try board.createFolder(name: "Outer")
        let inner = try board.createFolder(name: "Inner")
        try board.set(key(.codex, locked: true), at: 1, on: inner)
        try board.set(key(long: .folder(inner)), at: 1, on: outer)
        XCTAssertEqual(board.quotaAccounts(locked: false), [], "No page leads here")
        try board.set(key(), at: 5, on: page) // Keeps the page on once the link is hidden.

        for long in [false, true] {
            func link(visible: Bool) -> Entry {
                long ? key(tap: .nextPage, long: .folder(outer), visible: visible)
                    : key(tap: .folder(outer), visible: visible)
            }
            try board.set(link(visible: true), at: 0, on: page)
            try board.setPageLocked(page, enabled: true)
            XCTAssertTrue(board.canEnter(from: outer, index: 1, longPress: true, locked: true))
            for locked in [false, true] { XCTAssertEqual(board.quotaAccounts(locked: locked), [.codex]) }

            try board.set(link(visible: false), at: 0, on: page)
            XCTAssertEqual(board.activeLockedStart, page)
            XCTAssertFalse(board.canEnter(from: page, index: 0, longPress: long, locked: true))
            XCTAssertEqual(board.quotaAccounts(locked: false), [.codex])
            XCTAssertEqual(board.quotaAccounts(locked: true), [])
        }

        // Hidden halfway: the outer folder opens, the inner one does not.
        try board.set(key(tap: .folder(outer)), at: 0, on: page)
        try board.setPageLocked(page, enabled: true)
        try board.set(key(.claudeMax, locked: true), at: 2, on: outer)
        try board.set(key(long: .folder(inner), visible: false), at: 1, on: outer)
        XCTAssertEqual(board.quotaAccounts(locked: false), [.claudeMax, .codex])
        XCTAssertEqual(board.quotaAccounts(locked: true), [.claudeMax])
    }

    func testPresetFolderCountsWhileLockedOnlyForItsOwnClimate() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let climate = HABinding(serverID: server, entityID: "climate.room")
        let folder = try board.createFolder(name: "Presets", climate: climate)
        try board.set(key(.claudePro, locked: true), at: 1, on: folder)
        for controlLocked in [false, true] {
            let binding = HABinding(serverID: server, entityID: "climate.room", controlLocked: controlLocked)
            try board.set(key(tap: .ha(binding), long: .folder(folder)), at: 0, on: page)
            try board.setPageLocked(page, enabled: true)
            XCTAssertEqual(board.canEnter(from: page, index: 0, longPress: true, locked: true), controlLocked)
            XCTAssertEqual(board.quotaAccounts(locked: false), [.claudePro])
            XCTAssertEqual(board.quotaAccounts(locked: true), controlLocked ? [.claudePro] : [])
        }
    }

    func testFolderKeyStopsShowingUsageWhenItsContentsAreHidden() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let folder = try board.createFolder(name: "Folder")
        try board.set(key(), at: 1, on: folder)
        var link = key(.claudeMax, locked: true, kind: .folder)
        link.child = folder
        try board.set(link, at: 0, on: page)
        try board.set(key(), at: 5, on: page) // Keeps the page on while the folder key is hidden.
        try board.setPageLocked(page, enabled: true)
        XCTAssertEqual(board.quotaAccounts(locked: true), [.claudeMax])
        for visible in [false, true] {
            try board.set(key(visible: visible), at: 1, on: folder)
            XCTAssertEqual(board.slots(page, locked: true)[0] != nil, visible)
            XCTAssertEqual(board.quotaAccounts(locked: false), [.claudeMax])
            XCTAssertEqual(board.quotaAccounts(locked: true), [], "The permission does not come back by itself")
        }
    }

    func testDenselySharedFoldersAreVisitedOnce() throws {
        // Over 100 million routes lead to the leaf.
        var board = Board(first: [])
        var target = try board.createFolder(name: "Leaf")
        try board.set(key(.codex, locked: true), at: 1, on: target)
        for level in 0..<7 {
            let folder = try board.createFolder(name: "Level \(level)")
            for index in 1..<15 { try board.set(key(tap: .folder(target), long: .folder(target)), at: index, on: folder) }
            target = folder
        }
        try board.set(key(tap: .folder(target)), at: 0, on: board.normalStart)
        try board.setPageLocked(board.normalStart, enabled: true)
        for locked in [false, true] { XCTAssertEqual(board.quotaAccounts(locked: locked), [.codex]) }
    }

    func testCyclesInUncheckedBoardsEnd() throws {
        let link = #","action":{"folder":{"_0":"\#(BoardFixtures.child)"}}"#
        let inside = [
            entryJSON("", kind: "back"), entryJSON(link), entryJSON(#","serviceDisplay":"codex","serviceLocked":true"#),
        ]
        let folder = #",{"id":"\#(BoardFixtures.child)","name":"Loop","slots":\#(slotsJSON(inside))}"#
        for showsPage in [false, true] {
            let json = boardJSON([entryJSON(link)], others: folder, showsPage: showsPage)
            let board = try JSONDecoder().decode(Board.self, from: Data(json.utf8))
            XCTAssertThrowsError(try board.validated()) { XCTAssertEqual($0 as? BoardError, .invalidStructure) }
            XCTAssertEqual(board.quotaAccounts(locked: false), [.codex])
            // Without page settings it is unknown what may show while locked, so nothing does.
            XCTAssertEqual(board.quotaAccounts(locked: true), showsPage ? [.codex] : [])
        }
    }

    // MARK: - Files

    func testStoredFormAndRoundTrip() throws {
        let data = file(
            entryJSON(#","action":{"quota":{"_0":{"target":"claudeMax","allowLocked":true}}},"serviceDisplay":"claudeMax","serviceLocked":true"#),
            entryJSON(#","longAction":{"quota":{"_0":{"target":"all","allowLocked":false}}},"serviceDisplay":"codex""#),
            entryJSON(#","action":{"quota":{"_0":{"target":"claudePro","allowLocked":false}}}"#, visible: false)
        )
        let board = try StoredBoard(board: data).board
        XCTAssertEqual(board.slots(board.normalStart).compactMap { $0?.action ?? $0?.longAction }, [
            refresh(.claudeMax, allowLocked: true), refresh(.all), refresh(.claudePro),
        ])
        XCTAssertEqual(board.quotaAccounts(locked: false), [.claudeMax, .claudePro, .codex])
        XCTAssertEqual(board.quotaAccounts(locked: true), [.claudeMax])
        XCTAssertEqual(try StoredBoard(board: StoredBoard.encode(board)).board, board)

        var copied = board
        let folder = try copied.createFolder(name: "Folder")
        try copied.set(key(.codex, locked: true, tap: refresh(.codex, allowLocked: true)), at: 1, on: folder)
        let copy = try copied.duplicateFolder(folder, name: "Copy")
        XCTAssertEqual(copied.slots(copy), copied.slots(folder))
    }

    func testMalformedUsageKeysAreRejected() {
        let cases: [(name: String, entry: String, code: String)] = [
            ("target", entryJSON(#","action":{"quota":{"_0":{"target":"SYNTHETIC","allowLocked":false}}}"#), "damaged"),
            ("missing permission", entryJSON(#","action":{"quota":{"_0":{"target":"codex"}}}"#), "damaged"),
            ("permission type", entryJSON(#","action":{"quota":{"_0":{"target":"codex","allowLocked":"SYNTHETIC"}}}"#), "damaged"),
            ("extra field", entryJSON(#","action":{"quota":{"_0":{"target":"codex","allowLocked":false,"SYNTHETIC":1}}}"#), "unknownField"),
            ("hidden", entryJSON(#","action":{"quota":{"_0":{"target":"codex","allowLocked":true}}}"#, visible: false), "invalidContent"),
            ("display for all", entryJSON(#","serviceDisplay":"all""#), "damaged"),
            ("inferred permission", entryJSON(
                #","action":{"quota":{"_0":{"target":"codex","allowLocked":true}}},"serviceLocked":true"#
            ), "invalidContent"),
        ]
        for item in cases {
            XCTAssertThrowsError(try StoredBoard(board: file(item.entry)), item.name) {
                let failure = $0 as? BoardMigrationFailure
                XCTAssertEqual(failure?.code, item.code, item.name)
                XCTAssertEqual(failure?.location, "panels[0].slots[0]", item.name)
                XCTAssertFalse(String(reflecting: $0).contains("SYNTHETIC"), item.name)
            }
        }
    }

    func testOlderBoardsHaveNoUsageKeys() throws {
        let buffer = #""action":{"obs":{"_0":"buffer"}}"#
        let quota = #""action":{"quota":{"_0":{"target":"codex","allowLocked":false}}}"#
        for (version, fixture) in [(2, BoardFixtures.v2), (3, BoardFixtures.v3), (4, BoardFixtures.v4)] {
            let board = try StoredBoard(board: Data(fixture.utf8)).board
            for locked in [false, true] { XCTAssertEqual(board.quotaAccounts(locked: locked), [], "v\(version)") }
            guard version > 2 else { continue }
            let changed = fixture.replacingOccurrences(of: buffer, with: quota)
            XCTAssertNotEqual(changed, fixture)
            XCTAssertThrowsError(try StoredBoard(board: Data(changed.utf8))) {
                let failure = $0 as? BoardMigrationFailure
                XCTAssertEqual(failure?.code, "unknownField", "v\(version)")
                XCTAssertEqual(failure?.location, "panels[0].slots[7]", "v\(version)")
            }
        }
    }
}

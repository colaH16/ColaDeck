import Foundation
import XCTest
@testable import DeckCore

/// AC-049: a Home Assistant key tells its own state while locked only with a permission of its own.
/// Boards from before v6 keep exactly what their lock screen told.
final class HomeStatusTests: XCTestCase {
    private let server = UUID()
    private let slot = "panels[0].slots[0]"
    private let fields = ["homeStatusLocked", "longHomeStatusLocked"]

    // MARK: - Helpers

    private func home(_ entity: String, controlLocked: Bool = false) -> KeyAction {
        .ha(HABinding(serverID: server, entityID: entity, controlLocked: controlLocked))
    }

    private func value(_ entity: String, showLocked: Bool) -> KeyDisplay {
        KeyDisplay(kind: .sensor, serverID: server, entityID: entity, showLocked: showLocked)
    }

    private func key(
        _ tap: KeyAction? = nil, long: KeyAction? = nil, display: KeyDisplay? = nil,
        service: ServiceDisplay? = nil, visible: Bool = true
    ) -> Entry {
        var entry = Entry(tile: Tile(title: "키", symbol: "star", colorIndex: 0), visible: visible)
        entry.action = tap
        entry.longAction = long
        entry.display = display
        entry.serviceDisplay = service
        return entry
    }

    private func granted(_ entry: Entry) -> Entry {
        var entry = entry
        entry.homeStatusLocked = true
        entry.longHomeStatusLocked = true
        return entry
    }

    private func flags(_ entry: Entry?) -> [Bool?] {
        [entry?.homeStatusLocked, entry?.longHomeStatusLocked]
    }

    private func allEntries(_ board: Board) -> [Entry] {
        (board.pages + board.folderIDs).flatMap { board.slots($0) }.compactMap { $0 }
    }

    private func id(_ text: String) throws -> UUID {
        try XCTUnwrap(UUID(uuidString: text))
    }

    private func editBoard(_ data: Data, _ change: (inout [String: Any]) throws -> Void) throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var board = try XCTUnwrap(root["board"] as? [String: Any])
        try change(&board)
        root["board"] = board
        return try JSONSerialization.data(withJSONObject: root)
    }

    /// Changes one key of the first panel, or every key of the file.
    private func editKeys(_ data: Data, onlyFirst: Bool, _ change: (inout [String: Any]) -> Void) throws -> Data {
        try editBoard(data) { board in
            var panels = try XCTUnwrap(board["panels"] as? [[String: Any]])
            for panel in panels.indices where !onlyFirst || panel == 0 {
                var slots = try XCTUnwrap(panels[panel]["slots"] as? [Any])
                for index in slots.indices where !onlyFirst || index == 0 {
                    guard var entry = slots[index] as? [String: Any] else { continue }
                    change(&entry)
                    slots[index] = entry
                }
                panels[panel]["slots"] = slots
            }
            board["panels"] = panels
        }
    }

    /// The same board as a file from before v6 would give it, converted.
    private func migrated(_ board: Board, start: UUID) throws -> Board {
        let data = try JSONEncoder().encode(board)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["pageSettings"] = nil
        object["lockedStart"] = start.uuidString
        var result = try JSONDecoder().decode(Board.self, from: JSONSerialization.data(withJSONObject: object))
        try result.migratePageSettings()
        return result
    }

    private func assertFailure(_ data: Data, _ code: String, version: Int, _ name: String, line: UInt = #line) {
        XCTAssertThrowsError(try StoredBoard(board: data), name, line: line) {
            let failure = $0 as? BoardMigrationFailure
            XCTAssertEqual(failure?.code, code, name, line: line)
            XCTAssertEqual(failure?.sourceVersion, version, name, line: line)
            XCTAssertEqual(failure?.location, slot, name, line: line)
        }
    }

    // MARK: - Permission

    func testStatusNeedsVisibilityAndItsOwnPermission() {
        let both = key(home("switch.a", controlLocked: true), long: home("light.b", controlLocked: true))
        for longPress in [false, true] {
            XCTAssertFalse(both.homeStatusAllowed(longPress: longPress), "Control is no permission to show")
            XCTAssertTrue(granted(both).homeStatusAllowed(longPress: longPress))
            var hidden = granted(both)
            hidden.visible = false
            XCTAssertFalse(hidden.homeStatusAllowed(longPress: longPress))
            XCTAssertFalse(granted(key(.nextPage, long: .obs(.record))).homeStatusAllowed(longPress: longPress))
        }
        var tapOnly = both
        tapOnly.homeStatusLocked = true
        XCTAssertTrue(tapOnly.homeStatusAllowed(longPress: false))
        XCTAssertFalse(tapOnly.homeStatusAllowed(longPress: true))

        let preset = ClimatePreset(serverID: server, climateID: "climate.a",
                                   item: HAPreset(entityID: "scene.a", title: "키", visible: true))
        XCTAssertTrue(granted(key(.preset(preset))).homeStatusAllowed(longPress: false))
    }

    func testHiddenValueAlsoHidesTheStatusOfItsEntity() {
        let action = home("sensor.a")
        let same = granted(key(action, long: home("switch.b"), display: value("sensor.a", showLocked: false)))
        XCTAssertFalse(same.homeStatusAllowed(longPress: false))
        XCTAssertTrue(same.homeStatusAllowed(longPress: true), "Another entity")
        XCTAssertTrue(granted(key(action, display: value("sensor.a", showLocked: true))).homeStatusAllowed(longPress: false))
        var foreign = value("sensor.a", showLocked: false)
        foreign.serverID = UUID()
        XCTAssertTrue(granted(key(action, display: foreign)).homeStatusAllowed(longPress: false))
    }

    func testPermissionNeverMovesToAnotherDevice() {
        let start = granted(key(home("switch.a"), long: home("light.b")))
        var entry = start
        entry.ha?.controlLocked = true
        entry.tile.title = "새 이름"
        XCTAssertEqual(flags(entry), [true, true])
        entry.action = home("switch.c")
        XCTAssertEqual(flags(entry), [false, true])
        entry.longAction = nil
        entry.longAction = home("light.b")
        XCTAssertEqual(flags(entry), [false, false], "Removing the action ends it for good")

        // A preset tells less than the same entity as an ordinary action.
        let preset = ClimatePreset(serverID: server, climateID: "climate.a",
                                   item: HAPreset(entityID: "scene.a", title: "키", visible: true))
        entry = granted(key(.preset(preset)))
        entry.action = home("scene.a")
        XCTAssertFalse(entry.homeStatusLocked)
    }

    func testBoardDropsPermissionsWithoutUse() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let kept = granted(key(home("switch.a"), long: home("light.b")))
        try board.set(kept, at: 0, on: page)
        XCTAssertEqual(board.slots(page)[0], kept)

        var hidden = kept
        hidden.visible = false
        try board.set(hidden, at: 0, on: page)
        XCTAssertEqual(flags(board.slots(page)[0]), [false, false])
        var shownAgain = try XCTUnwrap(board.slots(page)[0])
        shownAgain.visible = true
        try board.set(shownAgain, at: 0, on: page)
        XCTAssertEqual(flags(board.slots(page)[0]), [false, false], "It does not come back by itself")

        try board.set(granted(key(.nextPage)), at: 1, on: page)
        XCTAssertEqual(flags(board.slots(page)[1]), [false, false])
        try board.set(granted(key(home("switch.a"))), at: 2, on: page)
        XCTAssertEqual(flags(board.slots(page)[2]), [true, false])
    }

    // MARK: - Files

    func testPermissionsRoundTripAndDefaultToFalse() throws {
        var board = Board(first: [])
        let page = board.normalStart
        try board.set(granted(key(home("switch.a"), long: home("light.b"))), at: 0, on: page)
        try board.setPageLocked(page, enabled: true)
        let data = try StoredBoard.encode(board)
        XCTAssertEqual(try StoredBoard(board: data).board, board)

        // A v6 file from before these fields is current, so nothing is granted for it.
        let older = try editKeys(data, onlyFirst: false) { entry in
            for field in self.fields { entry[field] = nil }
        }
        let loaded = try StoredBoard(board: older)
        XCTAssertEqual(loaded.version, 6)
        XCTAssertEqual(loaded.board.activeLockedStart, page)
        XCTAssertEqual(flags(loaded.board.slots(page)[0]), [false, false])

        let hidden = try editKeys(data, onlyFirst: true) { $0["visible"] = false }
        XCTAssertEqual(flags(try StoredBoard(board: hidden).board.slots(page)[0]), [false, false])
        for field in fields {
            assertFailure(try editKeys(data, onlyFirst: true) { $0[field] = "yes" }, "damaged", version: 6, field)
        }
    }

    func testOlderVersionsCannotHoldThePermissions() throws {
        let fixtures = [(2, BoardFixtures.v2), (3, BoardFixtures.v3), (4, BoardFixtures.v4), (5, BoardFixtures.v5)]
        for (version, fixture) in fixtures {
            for field in fields {
                for value in [true, false, NSNull()] as [Any] {
                    let data = try editKeys(Data(fixture.utf8), onlyFirst: true) { $0[field] = value }
                    assertFailure(data, "unknownField", version: version, "v\(version) \(field) \(value)")
                }
            }
        }
    }

    // MARK: - Converting older boards

    func testFixturesKeepOnlyWhatTheirLockScreenTold() throws {
        let fixtures: [(name: String, file: String, granted: Set<String>)] = [
            ("v2", BoardFixtures.v2, ["에어컨", "냉방"]),
            ("v3", BoardFixtures.v3, ["에어컨", "냉방"]),
            // The hidden climate in the bedroom and its preset stay silent.
            ("v4", BoardFixtures.v4, ["에어컨", "냉방", "제습", "조명"]),
            ("v5", BoardFixtures.v5, ["에어컨", "냉방", "조명"]),
        ]
        for item in fixtures {
            let board = try StoredBoard(board: Data(item.file.utf8)).board
            let entries = allEntries(board)
            XCTAssertEqual(Set(entries.filter(\.homeStatusLocked).map(\.tile.title)), item.granted, item.name)
            XCTAssertTrue(entries.allSatisfy { !$0.longHomeStatusLocked }, item.name)
            XCTAssertEqual(try StoredBoard(board: StoredBoard.encode(board)).board, board, item.name)
        }
    }

    func testBlankLockScreenGrantsNothing() throws {
        let data = try editBoard(Data(BoardFixtures.v5.utf8)) { $0["lockedStart"] = BoardFixtures.second }
        let board = try StoredBoard(board: data).board
        XCTAssertNil(board.activeLockedStart)
        XCTAssertTrue(allEntries(board).allSatisfy { !$0.homeStatusLocked && !$0.longHomeStatusLocked })
    }

    func testConversionFollowsWhatEachKeyDrew() throws {
        let light = home("light.b"), controlled = home("light.b", controlLocked: true)
        let cases: [(name: String, entry: Entry, expected: [Bool?])] = [
            ("power", key(home("switch.a")), [true, false]),
            ("sensor", key(home("sensor.a")), [true, false]),
            ("hidden key", key(home("switch.a"), visible: false), [false, false]),
            ("hidden value of the same sensor",
             key(home("sensor.a"), display: value("sensor.a", showLocked: false)), [false, false]),
            ("hidden value of another sensor",
             key(home("sensor.a"), display: value("sensor.c", showLocked: false)), [true, false]),
            ("value in place of the label",
             key(home("sensor.a"), display: value("sensor.c", showLocked: true)), [false, false]),
            ("color next to a value", key(home("switch.a"), display: value("sensor.c", showLocked: true)), [true, false]),
            ("long action only", key(long: light), [false, true]),
            ("long action never drawn", key(home("switch.a"), long: controlled), [true, false]),
            ("long action that could warn", key(.obs(.record), long: controlled, service: .fixed), [false, true]),
            ("long action without control", key(.obs(.record), long: light, service: .fixed), [false, false]),
            ("warning of the tap", key(home("switch.a"), service: .fixed), [true, false]),
            ("sensor behind a chosen state", key(home("sensor.a"), service: .recording), [false, false]),
            ("no home action", key(.obs(.record)), [false, false]),
        ]
        var old = Board(first: [])
        let first = old.normalStart, second = try old.addPage()
        let linked = try old.createFolder(name: "열림"), loose = try old.createFolder(name: "보관")
        for (index, item) in cases.enumerated() { try old.set(item.entry, at: index, on: first) }
        try old.set(key(.folder(linked)), at: 14, on: first)
        for panel in [second, linked, loose] { try old.set(key(home("switch.a")), at: 1, on: panel) }

        let board = try migrated(old, start: first)
        for (index, item) in cases.enumerated() {
            XCTAssertEqual(flags(board.slots(first)[index]), item.expected, item.name)
        }
        XCTAssertEqual(flags(board.slots(linked)[1]), [true, false])
        XCTAssertEqual(flags(board.slots(second)[1]), [false, false], "No locked route leads to this page")
        XCTAssertEqual(flags(board.slots(loose)[1]), [false, false], "No key opens this folder")

        // Opening the page later is a decision about the page, not about its devices.
        var opened = board
        try opened.setPageLocked(second, enabled: true)
        try opened.setLockedStart(second)
        XCTAssertEqual(opened.slots(second, locked: true)[1]?.homeStatusAllowed(longPress: false), false)

        // A board that has settings is only validated.
        var current = old
        try current.setPageLocked(first, enabled: true)
        let before = current
        try current.migratePageSettings()
        XCTAssertEqual(current, before)
    }

    func testPresetsBehindAForbiddenRouteStaySilent() throws {
        for controlLocked in [false, true] {
            var old = Board(first: [])
            let page = old.normalStart
            let folder = try old.createFolder(name: "프리셋", climate: HABinding(serverID: server, entityID: "climate.a"))
            let item = HAPreset(entityID: "scene.a", title: "키", visible: true)
            try old.set(key(.preset(ClimatePreset(serverID: server, climateID: "climate.a", item: item))), at: 1, on: folder)
            try old.set(key(home("climate.a", controlLocked: controlLocked), long: .folder(folder)), at: 0, on: page)
            let board = try migrated(old, start: page)
            XCTAssertEqual(flags(board.slots(page)[0]), [true, false])
            XCTAssertEqual(flags(board.slots(folder)[1]), [controlLocked, false])
        }
    }

    func testUnconvertedBoardCannotBringPermissions() throws {
        var old = Board(first: [])
        try old.set(granted(key(home("switch.a"))), at: 0, on: old.normalStart)
        XCTAssertThrowsError(try migrated(old, start: old.normalStart)) {
            XCTAssertEqual($0 as? BoardError, .invalidStructure)
        }
    }
}

import Foundation
import XCTest
@testable import DeckCore

/// Keys without a name or without an icon. An empty string stands for the missing part.
final class OptionalFaceTests: XCTestCase {
    private let server = UUID()

    private func key(_ title: String, _ symbol: String, subtitle: String? = nil) -> Entry {
        var tile = Tile(title: title, symbol: symbol, colorIndex: 2)
        tile.subtitle = subtitle
        return Entry(tile: tile, visible: true)
    }

    private func assertEmpty(_ entry: Entry, line: UInt = #line) {
        var board = Board(first: [])
        let before = board
        XCTAssertThrowsError(try board.set(entry, at: 0, on: board.normalStart), line: line) {
            XCTAssertEqual($0 as? DeckError, .emptyTile, line: line)
        }
        XCTAssertEqual(board, before, line: line)
    }

    func testACaptionOrAnIconIsEnough() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let keys = [key("", "star"), key("이름", ""), key("", "", subtitle: "둘째"), key("이름", "", subtitle: "둘째")]
        for (index, entry) in keys.enumerated() { try board.set(entry, at: index, on: page) }
        let stored = try StoredBoard(board: StoredBoard.encode(board))
        XCTAssertEqual(stored.version, StoredBoard.currentVersion)
        XCTAssertEqual(stored.board, board)
        XCTAssertEqual(Array(stored.board.slots(page).prefix(4)), keys)
    }

    func testAnEmptyKeyIsRejected() {
        assertEmpty(key("", ""))
        assertEmpty(key(" \n", "", subtitle: "\t"))
        // Hidden values and warnings need something to fall back on.
        var usage = key("", "")
        usage.serviceDisplay = .claudeMax
        assertEmpty(usage)
        var sensor = key("", "")
        sensor.display = KeyDisplay(kind: .sensor, serverID: server, entityID: "sensor.power")
        assertEmpty(sensor)
    }

    func testDynamicKeyNeedsNoName() throws {
        var board = Board(first: [])
        for (index, service) in [ServiceDisplay.claudeMax, .microphone].enumerated() {
            var entry = key("", "chart.bar.fill")
            entry.serviceDisplay = service
            entry.serviceLocked = true
            try board.set(entry, at: index, on: board.normalStart)
            XCTAssertEqual(board.slots(board.normalStart)[index], entry)
        }
    }

    func testOtherLimitsStay() {
        var board = Board(first: [])
        let page = board.normalStart
        let cases: [(Entry, DeckError)] = [
            (key(String(repeating: "가", count: 17), ""), .invalidTitle),
            (key("이름", "fan fill"), .invalidSymbol),
            (key("이름", String(repeating: "a", count: 65)), .invalidSymbol),
        ]
        for (entry, expected) in cases {
            XCTAssertThrowsError(try board.set(entry, at: 0, on: page)) {
                XCTAssertEqual($0 as? DeckError, expected)
            }
        }
    }

    func testFoldersOfNamelessKeysAreStillNamed() throws {
        var board = Board(first: [])
        let page = board.normalStart
        for (index, subtitle) in [nil, "거실"].enumerated() {
            var folder = key("", "folder.fill", subtitle: subtitle)
            folder.kind = .folder
            try board.set(folder, at: index, on: page)
        }
        let names = board.slots(page).compactMap { $0?.child }.map { board.folderName($0) }
        XCTAssertEqual(names, ["폴더", "거실"])
        XCTAssertThrowsError(try board.createFolder(name: " ")) { XCTAssertEqual($0 as? DeckError, .invalidTitle) }
    }

    func testPresetOfANamelessKeyKeepsItsName() throws {
        var board = Board(first: [])
        let folder = try board.createFolder(name: "에어컨", climate: HABinding(serverID: server, entityID: "climate.a"))
        func preset(_ name: String, on title: String) -> Entry {
            var entry = key(title, "sparkles")
            let item = HAPreset(entityID: "scene.cool", title: name, visible: true)
            entry.action = .preset(ClimatePreset(serverID: server, climateID: "climate.a", item: item))
            return entry
        }
        try board.set(preset("냉방", on: ""), at: 1, on: folder)
        XCTAssertEqual(board.slots(folder)[1], preset("냉방", on: ""))
        XCTAssertEqual(try StoredBoard(board: StoredBoard.encode(board)).board, board)

        let before = board
        XCTAssertThrowsError(try board.set(preset("냉방", on: "제습"), at: 1, on: folder))
        XCTAssertThrowsError(try board.set(preset("", on: ""), at: 1, on: folder))
        XCTAssertEqual(board, before)
    }

    /// Files from before v5 always had both, so a missing one still means damage.
    func testOldFilesStillNeedBoth() throws {
        func file(_ version: Int, title: String, symbol: String) -> Data {
            let key = #"{"tile":{"title":"\#(title)","symbol":"\#(symbol)","colorIndex":0},"kind":"regular","visible":false}"#
            let slots = ([key] + Array(repeating: "null", count: 14)).joined(separator: ",")
            let id = "00000000-0000-0000-0000-000000000000"
            return Data(#"""
            {"version":\#(version),"board":{"pages":["\#(id)"],"normalStart":"\#(id)","lockedStart":"\#(id)",
            "panels":[{"id":"\#(id)","slots":[\#(slots)]}]}}
            """#.utf8)
        }
        for version in 2...4 {
            XCTAssertNoThrow(try StoredBoard(board: file(version, title: "키", symbol: "star")), "v\(version)")
            for (title, symbol) in [("", "star"), ("키", "")] {
                XCTAssertThrowsError(try StoredBoard(board: file(version, title: title, symbol: symbol))) {
                    let failure = $0 as? BoardMigrationFailure
                    XCTAssertEqual(failure?.code, "invalidContent", "v\(version)")
                    XCTAssertEqual(failure?.location, "panels[0].slots[0]", "v\(version)")
                }
            }
        }
    }
}

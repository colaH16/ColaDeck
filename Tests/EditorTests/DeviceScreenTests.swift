import DeckCore
import Foundation
import XCTest
@testable import ColaDeck

// AC-002/004: navigation is independent of the editor and of the last session.
final class DeviceScreenTests: XCTestCase {
    private let tile = Tile(title: "예시", symbol: "star", colorIndex: 1)

    func testSeparateDefaultsOnEveryTransition() throws {
        var board = Board(first: [tile])
        let first = board.normalStart
        let second = try board.addPage()
        let third = try board.addPage()
        try board.setStart(second, locked: true)
        try board.setStart(third, locked: false)
        for page in board.pages {
            try board.set(Entry(tile: tile, kind: .next), at: 14, on: page)
        }
        var live = DeviceScreen()
        live.transition(to: .unlocked, board: board)
        XCTAssertEqual(live.page, third)
        XCTAssertTrue(live.press([14], board: board))
        XCTAssertEqual(live.page, first)
        live.transition(to: .locked, board: board)
        XCTAssertEqual(live.page, second)
        XCTAssertTrue(live.press([14], board: board))
        XCTAssertTrue(live.press([14], board: board))
        XCTAssertEqual(live.page, first)
        XCTAssertNil(live.entries[0])
        XCTAssertFalse(live.press([0], board: board))
        live.transition(to: .unknown, board: board)
        XCTAssertTrue(live.entries.allSatisfy { $0 == nil })
        XCTAssertFalse(live.press([14], board: board))
        live.transition(to: .unlocked, board: board)
        XCTAssertEqual(live.page, third)
    }

    func testFolderRevocationAndBack() throws {
        var board = Board(first: [])
        let home = board.lockedStart
        try board.set(Entry(tile: tile, kind: .folder), at: 3, on: home)
        let child = try XCTUnwrap(board.slots(home)[3]?.child)
        try board.set(Entry(tile: tile, visible: true), at: 7, on: child)
        var live = DeviceScreen()
        live.transition(to: .locked, board: board)
        XCTAssertTrue(live.press([3], board: board))
        XCTAssertEqual(live.page, child)
        XCTAssertTrue(live.press([0], board: board))
        XCTAssertEqual(live.page, home)
        XCTAssertTrue(live.press([3], board: board))
        try board.set(Entry(tile: tile), at: 7, on: child)
        live.refresh(board)
        XCTAssertEqual(live.page, home)
        XCTAssertNil(live.entries[3])
    }
}

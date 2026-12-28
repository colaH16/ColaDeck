import DeckCore
import Foundation
import XCTest
@testable import ColaDeck

// D-055: the device follows the pages and folders opened in the editor.
final class DeviceBrowseTests: XCTestCase {
    private let tile = Tile(title: "예시", symbol: "star", colorIndex: 1)

    private func key(_ tap: KeyAction?) -> Entry {
        var entry = Entry(tile: tile, visible: true)
        entry.action = tap
        return entry
    }

    private func place(_ page: UUID, _ path: [DeviceScreen.Step] = [],
                       session: ConsoleSession = .unlocked) -> DeviceScreen.Place {
        DeviceScreen.Place(session: session, page: page, path: path)
    }

    private func manager(_ page: UUID, _ index: Int = 0) -> DeviceScreen.Step {
        .init(page: page, index: index, longPress: false, manager: true)
    }

    /// A start page with a key to `linked`, a second page and a folder that no key opens.
    private func scene() throws -> (board: Board, home: UUID, second: UUID, linked: UUID, unused: UUID) {
        var board = Board(first: [])
        let home = board.normalStart
        let second = try board.addPage()
        let linked = try board.createFolder(name: "연결")
        let unused = try board.createFolder(name: "미사용")
        try board.set(key(.folder(linked)), at: 1, on: home)
        try board.set(key(nil), at: 7, on: linked)
        return (board, home, second, linked, unused)
    }

    func testStepIsNotAManagerStepByDefault() {
        XCTAssertFalse(DeviceScreen.Step(page: UUID(), index: 0, longPress: false).manager)
    }

    func testBrowsesToPagesAndKeyRoutes() throws {
        let (board, home, second, linked, _) = try scene()
        var live = DeviceScreen()
        live.transition(to: .unlocked, board: board)
        XCTAssertTrue(live.browse(to: place(second), board: board))
        XCTAssertEqual(live.place, place(second))
        XCTAssertEqual(live.entries, board.slots(second))

        let route = place(linked, [.init(page: home, index: 1, longPress: false)])
        XCTAssertTrue(live.browse(to: route, board: board))
        XCTAssertEqual(live.place, route)
        XCTAssertEqual(live.entries, board.slots(linked))
    }

    func testManagerOpensAFolderWithoutAKeyAndBackReturns() throws {
        let (board, _, second, linked, unused) = try scene()
        var live = DeviceScreen()
        live.transition(to: .unlocked, board: board)
        let route = place(unused, [manager(second, 5)])
        XCTAssertTrue(live.browse(to: route, board: board))
        live.refresh(board)
        XCTAssertEqual(live.place, route)
        XCTAssertTrue(live.press([0], board: board))
        XCTAssertEqual(live.place, place(second))

        // Another folder chosen in the manager keeps the place to return to.
        XCTAssertTrue(live.browse(to: place(linked, [manager(second, 5)]), board: board))
        XCTAssertTrue(live.press([0], board: board))
        XCTAssertEqual(live.place, place(second))
    }

    func testRejectionChangesNothing() throws {
        let (board, home, second, linked, unused) = try scene()
        var live = DeviceScreen()
        live.transition(to: .unlocked, board: board)
        XCTAssertTrue(live.browse(to: place(unused, [manager(second)]), board: board))
        let before = live.place, entries = live.entries
        let rejected = [
            place(UUID()),
            place(linked), // A folder needs the way to it.
            place(home, session: .locked),
            place(home, session: .unknown),
            place(UUID(), [manager(home)]),
            place(second, [manager(home)]), // The manager steps into folders only.
            place(linked, [manager(unused)]), // A route starts on a page.
            place(linked, [manager(home, -1)]),
            place(linked, [manager(home, 15)]),
            place(linked, [.init(page: home, index: 2, longPress: false)]),
            place(linked, [.init(page: home, index: 15, longPress: false)]),
            place(linked, [.init(page: home, index: 1, longPress: true)]),
            place(unused, [.init(page: home, index: 1, longPress: false)])
        ]
        for target in rejected {
            XCTAssertFalse(live.browse(to: target, board: board), "\(target)")
            XCTAssertEqual(live.place, before)
            XCTAssertEqual(live.entries, entries)
        }
    }

    func testRouteMustExistOnTheGivenBoard() throws {
        let (saved, home, _, linked, _) = try scene()
        var board = saved
        var live = DeviceScreen()
        live.transition(to: .unlocked, board: board)
        let route = place(linked, [.init(page: home, index: 1, longPress: false)])
        try board.set(key(nil), at: 1, on: home)
        XCTAssertFalse(live.browse(to: route, board: board))
        XCTAssertEqual(live.place, place(home))
    }

    func testBrowsingGrantsNothingWhileLocked() throws {
        let (saved, home, _, linked, unused) = try scene()
        var board = saved
        try board.setPageLocked(home, enabled: true)
        var live = DeviceScreen()
        XCTAssertFalse(live.browse(to: place(home), board: board), "No session yet")
        XCTAssertNil(live.place)

        live.transition(to: .unlocked, board: board)
        XCTAssertTrue(live.browse(to: place(unused, [manager(home)]), board: board))
        live.transition(to: .locked, board: board)
        XCTAssertEqual(live.place, place(home, session: .locked))

        // Not even to a place that a key may reach while locked.
        let byKey = [DeviceScreen.Step(page: home, index: 1, longPress: false)]
        for target in [place(home), place(home, session: .locked), place(linked, byKey, session: .locked),
                       place(unused, [manager(home)], session: .locked)] {
            XCTAssertFalse(live.browse(to: target, board: board))
            XCTAssertEqual(live.place, place(home, session: .locked))
        }
        for folder in [linked, unused] {
            XCTAssertFalse(live.restore(place(folder, [manager(home, 1)], session: .locked), board: board))
            XCTAssertEqual(live.place, place(home, session: .locked))
        }
    }
}

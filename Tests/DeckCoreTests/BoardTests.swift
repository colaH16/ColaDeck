import XCTest
import Foundation
import DeckCore

final class BoardTests: XCTestCase {
    private let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    private func tile(_ title: String) -> Tile { Tile(title: title, symbol: "star", colorIndex: 0) }
    private func abcd() -> Board { Board(first: ["A", "B", "C", "D"].map { tile($0) }) }
    private func titles(_ slots: [Entry?]) -> [String?] { slots.map { $0?.tile.title } }
    private func padded(_ values: [String?]) -> [String?] {
        values + Array(repeating: nil, count: 15 - values.count)
    }
    private func addFolder(_ board: inout Board, on page: UUID, at index: Int) throws -> UUID {
        try board.set(Entry(tile: tile("Folder"), kind: .folder), at: index, on: page)
        return try XCTUnwrap(board.slots(page)[index]?.child)
    }
    /// A rejected edit must throw and leave the board untouched.
    private func assertRejected(_ board: Board, line: UInt = #line, _ edit: (inout Board) throws -> Void) {
        var copy = board
        XCTAssertThrowsError(try edit(&copy), line: line)
        XCTAssertEqual(copy, board, line: line)
    }

    func testInitialBoardIsDeterministicHiddenAndBounded() throws {
        let board = abcd()
        XCTAssertEqual(board, abcd())
        XCTAssertEqual(board.pages, [zero])
        XCTAssertEqual([board.normalStart, board.lockedStart], [zero, zero])
        XCTAssertEqual(titles(board.slots(zero)), padded(["A", "B", "C", "D"]))
        XCTAssertTrue(board.slots(zero).compactMap { $0 }.allSatisfy { $0.kind == .regular && !$0.visible })
        XCTAssertEqual(board.slots(zero, locked: true), Array(repeating: nil, count: 15))
        XCTAssertEqual(titles(Board(first: [tile("A"), nil, tile("B")]).slots(zero)), padded(["A", nil, "B"]))
        for count in [0, 15, 40] {
            let sized = Board(first: Array(repeating: tile("X"), count: count))
            XCTAssertEqual(sized.slots(zero).count, 15)
            XCTAssertEqual(sized.slots(zero).compactMap { $0 }.count, min(count, 15))
            XCTAssertEqual(try sized.validated(), sized)
        }
    }

    func testAC002AndAC004OnlyVisibleKeysShowInPlaceAndHiddenKeysMove() throws {
        var board = abcd()
        try board.set(Entry(tile: tile("A"), visible: true), at: 0, on: zero)
        try board.setPageLocked(zero, enabled: true)
        XCTAssertEqual(titles(board.slots(zero, locked: true)), padded(["A"]))
        XCTAssertEqual(titles(board.slots(zero)), padded(["A", "B", "C", "D"]))
        try board.move(from: 1, to: 10, on: zero)
        XCTAssertNil(board.slots(zero)[1])
        XCTAssertEqual(board.slots(zero)[10], Entry(tile: tile("B")))
        XCTAssertEqual(titles(board.slots(zero, locked: true)), padded(["A"]))
        try board.move(from: 0, to: 14, on: zero)
        XCTAssertEqual(titles(board.slots(zero, locked: true)), Array(repeating: nil, count: 14) + ["A"])
    }

    func testNavigationWrapsInPageOrderAndStaysPresentWhenLocked() throws {
        var board = abcd()
        let second = try board.addPage(), third = try board.addPage()
        XCTAssertEqual(board.pages, [zero, second, third])
        for page in board.pages {
            try board.set(Entry(tile: tile("Next"), kind: .next), at: 13, on: page)
            try board.set(Entry(tile: tile("Previous"), kind: .previous), at: 14, on: page)
        }
        // Page keys are always visible, but new pages stay hidden until they are switched on.
        for page in board.pages {
            XCTAssertEqual(board.slots(page, locked: true), Array(repeating: nil, count: 15))
            for index in [13, 14] { XCTAssertNil(board.destination(from: page, index: index, locked: true)) }
        }
        for page in board.pages { try board.setPageLocked(page, enabled: true) }
        XCTAssertEqual(board.activeLockedStart, zero)
        for locked in [false, true] {
            XCTAssertEqual(board.pages.map { board.destination(from: $0, index: 13, locked: locked) }, [second, third, zero])
            XCTAssertEqual(board.pages.map { board.destination(from: $0, index: 14, locked: locked) }, [third, zero, second])
            XCTAssertEqual(board.slots(zero, locked: locked)[13]?.kind, .next)
            for index in [Int.min, -1, 0, 9, 15, Int.max] {
                XCTAssertNil(board.destination(from: zero, index: index, locked: locked))
            }
        }
    }

    func testNestedFoldersAppearOnlyWithAVisibleRegularLeaf() throws {
        var board = abcd()
        let outer = try addFolder(&board, on: zero, at: 5)
        let inner = try addFolder(&board, on: outer, at: 1)
        try board.set(Entry(tile: tile("Next"), kind: .next), at: 2, on: inner)
        try board.set(Entry(tile: tile("Folder"), kind: .folder, visible: true), at: 5, on: zero)
        // Another visible key keeps the page on, whatever happens to the folder.
        try board.set(Entry(tile: tile("A"), visible: true), at: 0, on: zero)
        try board.setPageLocked(zero, enabled: true)
        XCTAssertEqual(titles(board.slots(zero, locked: true)), padded(["A"]))
        XCTAssertNil(board.slots(zero, locked: true)[5], "Navigation alone must not reveal a folder")
        XCTAssertNil(board.destination(from: zero, index: 5, locked: true))
        for page in [outer, inner] {
            XCTAssertEqual(board.slots(page, locked: true), Array(repeating: nil, count: 15))
            XCTAssertNil(board.destination(from: page, index: 0, locked: true))
        }
        try board.set(Entry(tile: tile("Leaf"), visible: true), at: 3, on: inner)
        for locked in [false, true] {
            XCTAssertEqual(board.destination(from: zero, index: 5, locked: locked), outer)
            XCTAssertEqual(board.destination(from: outer, index: 1, locked: locked), inner)
            XCTAssertEqual(board.destination(from: inner, index: 0, locked: locked), outer)
        }
        XCTAssertEqual(board.slots(inner, locked: true)[3]?.tile.title, "Leaf")
        XCTAssertEqual([board.parent(of: inner), board.parent(of: outer), board.parent(of: zero)], [outer, zero, nil])
        // Removing or replacing the key detaches the folder without losing its contents.
        for replacement in [nil, Entry(tile: tile("X"))] {
            var detached = board
            try detached.set(replacement, at: 5, on: zero)
            XCTAssertNil(detached.parent(of: outer))
            XCTAssertEqual(detached.slots(outer), board.slots(outer))
            XCTAssertEqual(detached.slots(inner), board.slots(inner))
            XCTAssertEqual(detached.activeLockedStart, zero)
            XCTAssertEqual(detached.slots(outer, locked: true), Array(repeating: nil, count: 15))
        }
    }

    func testFolderLinksMustExistAndBackIsProtected() throws {
        var board = abcd()
        var folder = Entry(tile: tile("Folder"), kind: .folder)
        for invalid in [UUID(), zero] {
            folder.child = invalid
            assertRejected(board) { try $0.set(folder, at: 5, on: self.zero) }
        }
        folder.child = nil
        try board.set(folder, at: 5, on: zero)
        let child = try XCTUnwrap(board.slots(zero)[5]?.child)
        folder.tile.title = "Renamed"
        try board.set(folder, at: 5, on: zero)
        XCTAssertEqual(board.slots(zero)[5]?.child, child)
        XCTAssertEqual(board.slots(zero)[5]?.tile.title, "Renamed")
        XCTAssertEqual(board.slots(child).compactMap { $0?.kind }, [.back])
        assertRejected(board) { try $0.set(nil, at: 0, on: child) }
        assertRejected(board) { try $0.set(Entry(tile: self.tile("X")), at: 0, on: child) }
        assertRejected(board) { try $0.set(Entry(tile: self.tile("X"), kind: .back), at: 4, on: self.zero) }
        try board.move(from: 0, to: 14, on: child)
        XCTAssertEqual(board.destination(from: child, index: 14, locked: false), zero)
        try board.set(nil, at: 5, on: zero)
        XCTAssertEqual(board.folderIDs, [child], "Only an explicit deletion removes a folder")
        try board.deleteFolder(child)
        XCTAssertFalse(board.contains(child))
        XCTAssertEqual(try board.validated(), board)
    }

    func testInvalidIndicesAndUnknownPagesAreRejected() {
        let board = abcd(), unknown = UUID()
        for index in [Int.min, -1, 15, Int.max] {
            assertRejected(board) { try $0.set(nil, at: index, on: self.zero) }
            assertRejected(board) { try $0.move(from: index, to: 0, on: self.zero) }
            assertRejected(board) { try $0.move(from: 0, to: index, on: self.zero) }
        }
        assertRejected(board) { try $0.set(nil, at: 0, on: unknown) }
        assertRejected(board) { try $0.move(from: 0, to: 1, on: unknown) }
        for locked in [false, true] {
            assertRejected(board) { try $0.setStart(unknown, locked: locked) }
            XCTAssertEqual(board.slots(unknown, locked: locked), Array(repeating: nil, count: 15))
        }
    }

    func testPanelAndDepthLimits() throws {
        var wide = abcd(), deep = abcd(), page = zero, folders = 0
        for _ in 1..<64 { _ = try wide.addPage() }
        XCTAssertEqual(Set(wide.pages).count, 64)
        assertRejected(wide) { _ = try $0.addPage() }
        assertRejected(wide) { try $0.set(Entry(tile: self.tile("F"), kind: .folder), at: 5, on: self.zero) }
        while folders < 20, let next = try? addFolder(&deep, on: page, at: 5) { page = next; folders += 1 }
        XCTAssertTrue((7...8).contains(folders), "Depth 8 may or may not count the root")
        XCTAssertEqual(try deep.validated(), deep)
    }

    func testSeparateStartsRoundTripAndCorruptJSONIsRejected() throws {
        var board = abcd()
        let second = try board.addPage(), third = try board.addPage()
        try board.setStart(second, locked: false)
        try board.set(Entry(tile: tile("Home"), visible: true), at: 0, on: third)
        try board.setPageLocked(third, enabled: true)
        try board.setStart(third, locked: true)
        let child = try addFolder(&board, on: zero, at: 5)
        let data = try JSONEncoder().encode(board)
        let decoded = try JSONDecoder().decode(Board.self, from: data).validated()
        XCTAssertEqual(decoded, board)
        XCTAssertEqual([decoded.normalStart, decoded.lockedStart], [second, third])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var badStart = object, badPages = object
        badStart["normalStart"] = UUID().uuidString
        badPages["pages"] = [zero, zero, second, third].map(\.uuidString)
        let cyclic = String(decoding: data, as: UTF8.self).replacingOccurrences(of: child.uuidString, with: zero.uuidString)
        let corrupt = try [badStart, badPages].map { try JSONSerialization.data(withJSONObject: $0) } + [Data(cyclic.utf8)]
        for bad in corrupt { XCTAssertThrowsError(try JSONDecoder().decode(Board.self, from: bad).validated()) }
    }
}

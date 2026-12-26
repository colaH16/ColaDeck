import XCTest
import Foundation
import DeckCore
@testable import ColaDeck

final class FolderLinksTests: XCTestCase {
    private let server = UUID()

    // MARK: - Helpers

    private func key(_ title: String, visible: Bool = true, _ action: KeyAction?, long: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 3), visible: visible)
        entry.action = action
        entry.longAction = long
        return entry
    }

    private func climate(_ id: String = "climate.room", controlLocked: Bool = false) -> HABinding {
        HABinding(serverID: server, entityID: id, controlLocked: controlLocked)
    }

    private func preset(_ title: String) -> Entry {
        let item = HAPreset(entityID: "scene.preset", title: title, visible: true, controlLocked: true)
        return key(title, .preset(ClimatePreset(serverID: server, climateID: "climate.room", item: item)))
    }

    /// Two pages, each with a climate key at index 2 whose long press opens its own preset folder.
    /// Both can be reached while locked: the first is the locked start, and its key at 14 leads to the second.
    private struct Fixture {
        var board: Board
        let pages: [UUID]
        let folders: [UUID]

        func link(onPage page: Int, to target: UUID) throws -> FolderLinks.Link {
            try XCTUnwrap(FolderLinks.candidates(in: board, for: target).first { $0.reference.page == pages[page] })
        }
    }

    private func fixture(controlLocked: [Bool] = [true, true]) throws -> Fixture {
        var board = Board(first: [])
        let pages = [board.normalStart, try board.addPage()]
        var folders: [UUID] = []
        for (index, page) in pages.enumerated() {
            let folder = try board.createFolder(name: "에어컨", climate: climate())
            try board.set(preset("프리셋 \(index)"), at: 1, on: folder)
            let binding = climate(controlLocked: controlLocked[index])
            try board.set(key("AC \(index)", .ha(binding), long: .folder(folder)), at: 2, on: page)
            folders.append(folder)
        }
        try board.set(Entry(tile: Tile(title: "다음", symbol: "star", colorIndex: 3), kind: .next), at: 14, on: pages[0])
        for page in pages { try board.setPageLocked(page, enabled: true) }
        XCTAssertEqual(board.activeLockedStart, pages[0])
        XCTAssertEqual(board.reachableLockedPages, Set(pages))
        return Fixture(board: board, pages: pages, folders: folders)
    }

    private func assertRejected(
        _ links: [FolderLinks.Link], to target: UUID, in board: Board,
        _ expected: FolderLinks.Failure, line: UInt = #line
    ) {
        var copy = board
        XCTAssertThrowsError(try FolderLinks.repoint(links, to: target, in: &copy), line: line) {
            XCTAssertEqual($0 as? FolderLinks.Failure, expected, line: line)
        }
        XCTAssertEqual(copy, board, line: line)
    }

    // MARK: - Tests

    func testClimateKeysOnTwoPagesShareOneFolder() throws {
        let start = try fixture()
        let (first, second) = (start.folders[0], start.folders[1])
        var board = start.board
        try FolderLinks.repoint([start.link(onPage: 1, to: first)], to: first, in: &board)

        XCTAssertEqual(board.references(to: first).map(\.page), start.pages)
        XCTAssertTrue(board.references(to: first).allSatisfy { $0.isLong && $0.index == 2 })
        for page in start.pages {
            XCTAssertEqual(board.destination(from: page, index: 2, locked: true, longPress: true), first)
        }
        var expected = try XCTUnwrap(start.board.slots(start.pages[1])[2])
        expected.longAction = .folder(first)
        XCTAssertEqual(board.slots(start.pages[1])[2], expected, "Only the long action changes")

        XCTAssertEqual(board.references(to: second), [])
        XCTAssertTrue(board.folderIDs.contains(second), "The old folder is kept")
        for id in [start.pages[0], first, second] { XCTAssertEqual(board.slots(id), start.board.slots(id)) }
        XCTAssertEqual(board.usesCommonTiming, start.board.usesCommonTiming)
        XCTAssertEqual(FolderLinks.candidates(in: board, for: first), [], "Nothing is left to change")
    }

    func testOneStaleLinkRejectsTheWholeChange() throws {
        let start = try fixture()
        var board = start.board
        let target = try board.createFolder(name: "공용", climate: climate())
        let links = FolderLinks.candidates(in: board, for: target)
        XCTAssertEqual(links.map(\.reference.page), start.pages)

        try board.set(key("AC 1", .ha(climate()), long: .nextPage), at: 2, on: start.pages[1])
        assertRejected(links, to: target, in: board, .stale)
        assertRejected([links[0]], to: UUID(), in: board, .stale)
    }

    func testDetachingACopyLeavesTheOriginalAlone() throws {
        var start = try fixture()
        let shared = start.folders[0]
        try FolderLinks.repoint([start.link(onPage: 1, to: shared)], to: shared, in: &start.board)
        let copy = try start.board.duplicateFolder(shared, name: "복사본")
        let link = try start.link(onPage: 1, to: copy)

        // The copy offers the same presets, so opening it while locked grants nothing new.
        var board = start.board
        try FolderLinks.repoint([link], to: copy, in: &board)
        XCTAssertEqual(board.references(to: shared).map(\.page), [start.pages[0]])
        XCTAssertEqual(board.references(to: copy).map(\.page), [start.pages[1]])
        XCTAssertTrue(board.canEnter(from: start.pages[1], index: 2, longPress: true, locked: true))
        try board.set(nil, at: 1, on: copy)
        XCTAssertEqual(board.slots(shared), start.board.slots(shared))

        // An edited copy would offer something new.
        try start.board.set(preset("새 프리셋"), at: 3, on: copy)
        assertRejected([link], to: copy, in: start.board, .opensMoreWhileLocked)
    }

    func testRepointingNeverOpensMoreWhileLocked() throws {
        let start = try fixture(controlLocked: [false, true])
        let (closed, open) = (start.folders[0], start.folders[1])
        assertRejected([try start.link(onPage: 1, to: closed)], to: closed, in: start.board, .opensMoreWhileLocked)

        var board = start.board
        try FolderLinks.repoint([start.link(onPage: 0, to: open)], to: open, in: &board)
        XCTAssertEqual(board.slots(start.pages[0])[2]?.ha, climate(), "The key gains no locked control")
        XCTAssertTrue(board.canEnter(from: start.pages[0], index: 2, longPress: true, locked: false))
        XCTAssertFalse(board.canEnter(from: start.pages[0], index: 2, longPress: true, locked: true))
        XCTAssertTrue(board.canEnter(from: start.pages[1], index: 2, longPress: true, locked: true))

        // On a page that is off for the lock screen, the same link opens nothing while locked.
        var off = start.board
        try off.setPageLocked(start.pages[1], enabled: false)
        try FolderLinks.repoint([start.link(onPage: 1, to: closed)], to: closed, in: &off)
        XCTAssertTrue(off.canEnter(from: start.pages[1], index: 2, longPress: true, locked: false))
        XCTAssertFalse(off.canEnter(from: start.pages[1], index: 2, longPress: true, locked: true))
        XCTAssertTrue(off.slots(closed, locked: true).allSatisfy { $0 == nil })
    }

    func testOnlyFoldersWithTheSameSourceAreCompatible() throws {
        let start = try fixture()
        var board = start.board
        let plain = try board.createFolder(name: "일반")
        let other = try board.createFolder(name: "거실", climate: climate("climate.other"))
        let links = FolderLinks.candidates(in: board, for: start.folders[0])
        XCTAssertEqual(links.map(\.folder), [start.folders[1]])
        for target in [plain, other] {
            XCTAssertEqual(FolderLinks.candidates(in: board, for: target), [])
            assertRejected(links, to: target, in: board, .incompatible)
        }
        XCTAssertEqual(FolderLinks.candidates(in: board, for: start.pages[0]), [], "Pages are not folders")
    }

    func testCyclesAreRejectedAndOtherGesturesKept() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let ids = try ["바깥", "안쪽", "끝"].map { try board.createFolder(name: $0) }
        let (outer, inner, end) = (ids[0], ids[1], ids[2])
        try board.set(key("안쪽", visible: false, .folder(inner)), at: 1, on: outer)
        try board.set(key("끝", visible: false, .folder(end)), at: 1, on: inner)
        try board.set(key("둘 다", .folder(end), long: .folder(inner)), at: 0, on: page)
        var folderKey = Entry(tile: Tile(title: "폴더", symbol: "folder.fill", colorIndex: 0), kind: .folder)
        folderKey.child = end
        try board.set(folderKey, at: 1, on: page)

        let links = FolderLinks.candidates(in: board, for: outer)
        XCTAssertEqual(links.map(\.reference.page), [page, page, page], "Keys inside the folder are left out")
        XCTAssertEqual(links.map(\.reference.isLong), [false, true, false])
        let reference = try XCTUnwrap(board.references(to: end).first { $0.page == inner })
        assertRejected([links[0], .init(reference: reference, folder: end)], to: outer, in: board, .incompatible)

        try FolderLinks.repoint([links[0], links[2]], to: outer, in: &board)
        XCTAssertEqual(board.slots(page)[0], key("둘 다", .folder(outer), long: .folder(inner)))
        XCTAssertEqual(board.slots(page)[1]?.child, outer)
        XCTAssertEqual(board.references(to: end), [reference])
    }

    func testEqualFolderNamesAreDistinguished() throws {
        let start = try fixture()
        var board = start.board
        let plain = try board.createFolder(name: "일반")
        let unused = [try board.createFolder(name: "에어컨"), try board.createFolder(name: "에어컨")]
        let names = FolderLinks.names(in: board)
        XCTAssertEqual((start.folders + unused).compactMap { names[$0] }, [
            "에어컨 (페이지 1 3번에서 열림)", "에어컨 (페이지 2 3번에서 열림)",
            "에어컨 (연결 없음)", "에어컨 (연결 없음, 2)",
        ])
        XCTAssertEqual(start.pages.compactMap { names[$0] }, ["페이지 1", "페이지 2"])
        XCTAssertEqual(names[plain], "일반")
    }
}

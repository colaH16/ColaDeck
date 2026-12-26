import Foundation
import XCTest
@testable import DeckCore

// AC-049

/// The permission of a folder key to show a live value while locked ends when an edit hides the key.
final class FolderValuePermissionTests: XCTestCase {
    private let server = UUID()

    private func key(visible: Bool = true) -> Entry {
        Entry(tile: Tile(title: "Key", symbol: "star", colorIndex: 0), visible: visible)
    }

    private func display(_ showLocked: Bool = true) -> KeyDisplay {
        KeyDisplay(kind: .sensor, serverID: server, entityID: "sensor.power", showLocked: showLocked)
    }

    private func link(to folder: UUID, showLocked: Bool = true) -> Entry {
        var entry = Entry(tile: Tile(title: "Folder", symbol: "folder", colorIndex: 0), kind: .folder)
        entry.child = folder
        entry.display = display(showLocked)
        return entry
    }

    private func assertLink(_ entry: Entry?, visible: Bool, showLocked: Bool, line: UInt = #line) {
        XCTAssertEqual(entry?.visible, visible, line: line)
        XCTAssertEqual(entry?.display, display(showLocked), "The source always stays", line: line)
    }

    func testEveryKeyAboveTheHiddenOneLosesItsPermission() throws {
        var board = Board(first: [])
        let page = board.normalStart, second = try board.addPage()
        let inner = try board.createFolder(name: "Inner"), outer = try board.createFolder(name: "Outer")
        try board.set(key(), at: 1, on: inner)
        try board.set(link(to: inner), at: 1, on: outer)
        try board.set(link(to: outer), at: 0, on: page)
        try board.set(key(), at: 5, on: page)
        try board.set(link(to: inner), at: 0, on: second)
        let places = [(outer, 1), (page, 0), (second, 0)]
        for (panel, index) in places { assertLink(board.slots(panel)[index], visible: true, showLocked: true) }

        for visible in [false, true] {
            try board.set(key(visible: visible), at: 1, on: inner)
            for (panel, index) in places { assertLink(board.slots(panel)[index], visible: visible, showLocked: false) }
            XCTAssertEqual(try board.validated(), board)
        }
    }

    func testRemovingTheLastVisibleKeyCountsAsHiding() throws {
        var board = Board(first: [])
        let page = board.normalStart, folder = try board.createFolder(name: "Folder")
        try board.set(key(), at: 1, on: folder)
        try board.set(key(), at: 2, on: folder)
        try board.set(link(to: folder), at: 0, on: page)

        try board.set(nil, at: 1, on: folder)
        assertLink(board.slots(page)[0], visible: true, showLocked: true)
        try board.set(nil, at: 2, on: folder)
        assertLink(board.slots(page)[0], visible: false, showLocked: false)
    }

    func testPermissionGivenToAHiddenKeyIsKept() throws {
        var board = Board(first: [])
        let page = board.normalStart, folder = try board.createFolder(name: "Folder")
        // Whatever visibility the caller passes in.
        for visible in [false, true] {
            var entry = link(to: folder)
            entry.visible = visible
            try board.set(entry, at: 0, on: page)
            assertLink(board.slots(page)[0], visible: false, showLocked: true)
            try board.set(nil, at: 0, on: page)
        }
        try board.set(link(to: folder), at: 0, on: page)
        try board.set(key(visible: false), at: 1, on: folder)
        assertLink(board.slots(page)[0], visible: false, showLocked: true)
        try board.set(key(), at: 1, on: folder)
        assertLink(board.slots(page)[0], visible: true, showLocked: true)
    }

    func testPermissionDoesNotFollowToAFolderThatHidesTheKey() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let shown = try board.createFolder(name: "Shown"), other = try board.createFolder(name: "Other")
        let empty = try board.createFolder(name: "Empty")
        try board.set(key(), at: 1, on: shown)
        try board.set(key(), at: 1, on: other)
        try board.set(link(to: shown), at: 0, on: page)

        var moved = try XCTUnwrap(board.slots(page)[0])
        moved.child = other
        try board.set(moved, at: 0, on: page)
        assertLink(board.slots(page)[0], visible: true, showLocked: true)

        moved.child = empty
        try board.set(moved, at: 0, on: page)
        assertLink(board.slots(page)[0], visible: false, showLocked: false)
        try board.set(key(), at: 1, on: empty)
        assertLink(board.slots(page)[0], visible: true, showLocked: false)
    }
}

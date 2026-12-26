import Foundation
import XCTest
@testable import DeckCore

/// Local actions in v6 boards. The targets do not exist: only their syntax is checked on load.
final class LocalBoardTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "LocalBoardTests-\(UUID().uuidString)")
    private var url: URL { folder.appending(path: "board.json") }
    private var store: BoardStore { BoardStore(url: url) }
    private let app = "/Missing-ColaDeck/Secret.app"

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    private var actions: [LocalAction] {
        [.app(app), .file("/Missing-ColaDeck/문서 1.txt"), .folder("/Missing-ColaDeck/자료"),
         .url("https://example.com/a?b=c")] + MediaAction.allCases.map { .media($0) }
    }

    private func entry(_ action: KeyAction?, long: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: Tile(title: "키", symbol: "star", colorIndex: 0))
        entry.action = action
        entry.longAction = long
        return entry
    }

    private func board(_ entry: Entry) throws -> Board {
        var board = Board(first: [])
        try board.set(entry, at: 0, on: board.normalStart)
        return board
    }

    private func storedVersion() throws -> Int? {
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return root?["version"] as? Int
    }

    /// Replaces a word wherever it is a key or a whole value, whatever shape the encoder uses.
    private func replacing(_ old: String, with new: String, in value: Any) -> Any {
        if let fields = value as? [String: Any] {
            return Dictionary(uniqueKeysWithValues: fields.map {
                ($0 == old ? new : $0, replacing(old, with: new, in: $1))
            })
        }
        if let items = value as? [Any] { return items.map { replacing(old, with: new, in: $0) } }
        return value as? String == old ? new : value
    }

    /// The file must be refused, kept as it is, and described without its contents.
    private func assertRefused(_ data: Data, _ name: String, line: UInt = #line) throws {
        try data.write(to: url)
        XCTAssertThrowsError(try store.load(), name, line: line) { error in
            let failure = error as? BoardMigrationFailure
            XCTAssertEqual(failure?.sourceVersion, 6, name, line: line)
            XCTAssertEqual(failure?.location, "panels[0].slots[0]", name, line: line)
            let text = String(reflecting: error)
            XCTAssertFalse(text.contains("Secret") || text.contains("Missing-ColaDeck"), text, line: line)
        }
        XCTAssertThrowsError(try store.save(Board(first: [])), name, line: line)
        XCTAssertEqual(try Data(contentsOf: url), data, name, line: line)
    }

    func testEveryLocalActionSurvivesSaveAndReloadInBothSlots() throws {
        for action in actions {
            for entry in [entry(.local(action)), entry(nil, long: .local(action)),
                          entry(.obs(.launch), long: .local(action)), entry(.local(action), long: .nextPage)] {
                let saved = try board(entry)
                try store.save(saved)
                let data = try Data(contentsOf: url)
                XCTAssertEqual(try store.load(), saved)
                XCTAssertEqual(try store.load().slots(saved.normalStart)[0], entry)
                XCTAssertEqual(try Data(contentsOf: url), data, "Loading must not rewrite the file")
                XCTAssertEqual(try storedVersion(), 6)
            }
        }
    }

    func testInvalidLocalActionsLeaveTheBoardUnchanged() throws {
        var board = try board(entry(.local(.app(app))))
        let before = board
        for action in [LocalAction.app(""), .app("Secret.app"), .file("notes.txt"), .folder("folder"), .url("")] {
            for entry in [entry(.local(action)), entry(nil, long: .local(action))] {
                XCTAssertThrowsError(try board.set(entry, at: 0, on: board.normalStart)) {
                    XCTAssertEqual($0 as? BoardError, .invalidStructure)
                }
                XCTAssertEqual(board, before)
            }
        }
    }

    func testOnlyRegularKeysHoldLocalActions() throws {
        var board = Board(first: [])
        for kind in [KeyKind.folder, .next, .previous] {
            var entry = entry(.local(.media(.mute)))
            entry.kind = kind
            XCTAssertThrowsError(try board.set(entry, at: 0, on: board.normalStart), "\(kind)")
        }
        XCTAssertNil(board.slots(board.normalStart)[0])
    }

    func testUnknownOrInvalidStoredActionsFailClosed() throws {
        try store.save(board(entry(.local(.app(app)), long: .local(.media(.playPause)))))
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        let changes = [
            ("relative path", app, "Secret.app"), ("unknown target", "app", "script"),
            ("unknown media key", "playPause", "eject"), ("unknown action", "local", "remote"),
        ]
        for (name, old, new) in changes {
            let changed = replacing(old, with: new, in: root)
            let data = try JSONSerialization.data(withJSONObject: changed)
            XCTAssertNotEqual(changed as? NSDictionary, root as? NSDictionary, name)
            try assertRefused(data, name)
        }
    }

    func testUnknownFieldBesideALocalActionIsRefused() throws {
        try store.save(self.board(self.entry(.local(.app(app)))))
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var board = try XCTUnwrap(root["board"] as? [String: Any])
        var panels = try XCTUnwrap(board["panels"] as? [[String: Any]])
        var slots = try XCTUnwrap(panels[0]["slots"] as? [Any])
        var entry = try XCTUnwrap(slots[0] as? [String: Any])
        var action = try XCTUnwrap(entry["action"] as? [String: Any])
        action["extra"] = 1
        entry["action"] = action
        slots[0] = entry
        panels[0]["slots"] = slots
        board["panels"] = panels
        root["board"] = board
        try assertRefused(JSONSerialization.data(withJSONObject: root), "extra field")
    }

    func testMigratedBoardKeepsAddedLocalActionsWithoutDowngrade() throws {
        for fixture in [BoardFixtures.v2, BoardFixtures.v3, BoardFixtures.v4, BoardFixtures.v5] {
            try Data(fixture.utf8).write(to: url)
            let migrated = try store.load()
            XCTAssertEqual(try storedVersion(), 6)
            var edited = migrated
            let page = edited.pages[0]
            try edited.set(entry(.local(.media(.next)), long: .local(.app(app))), at: 5, on: page)
            try store.save(edited, replacing: migrated)
            XCTAssertEqual(try store.load(), edited)
            XCTAssertEqual(try storedVersion(), 6)
            for index in 0..<15 where index != 5 {
                XCTAssertEqual(try store.load().slots(page)[index], migrated.slots(page)[index])
            }
            try FileManager.default.removeItem(at: url)
        }
    }

    func testFilesBeforeV5CannotHoldLocalActions() throws {
        let action = try JSONSerialization.jsonObject(with: JSONEncoder().encode(KeyAction.local(.app(app))))
        let text = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: action), encoding: .utf8))
        for (version, fixture) in [(3, BoardFixtures.v3), (4, BoardFixtures.v4)] {
            let data = Data(fixture.replacingOccurrences(of: #"{"obs":{"_0":"buffer"}}"#, with: text).utf8)
            XCTAssertNotEqual(data, Data(fixture.utf8))
            try data.write(to: url)
            XCTAssertThrowsError(try store.load()) { error in
                let failure = error as? BoardMigrationFailure
                XCTAssertEqual(failure?.code, "unknownField")
                XCTAssertEqual(failure?.sourceVersion, version)
            }
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }
}

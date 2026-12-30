import Foundation
import XCTest
@testable import DeckCore

/// The library of multi-actions in a board, its links to folders, and its storage in v6 files.
final class MultiBoardTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "MultiBoardTests-\(UUID().uuidString)")
    private var url: URL { folder.appending(path: "board.json") }
    private var store: BoardStore { BoardStore(url: url) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: - Helpers

    private func key(tap: KeyAction? = nil, long: KeyAction? = nil, visible: Bool = true) -> Entry {
        var entry = Entry(tile: Tile(title: "키", symbol: "star", colorIndex: 0), visible: visible)
        entry.action = tap
        entry.longAction = long
        return entry
    }

    private func list(_ last: MultiCommand = .delay(2), id: UUID = UUID(), name: String = "목록") -> MultiAction {
        MultiAction(id: id, name: name, steps: [MultiStep(command: .delay(1)), MultiStep(command: last)])
    }

    /// A rejected edit must throw and leave the board untouched.
    private func assertRejected(
        _ board: Board, _ expected: BoardError, line: UInt = #line, _ edit: (inout Board) throws -> Void
    ) {
        var copy = board
        XCTAssertThrowsError(try edit(&copy), line: line) {
            XCTAssertEqual($0 as? BoardError, expected, line: line)
        }
        XCTAssertEqual(copy, board, line: line)
    }

    private func root() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    /// Changes the `board` object of a file.
    private func editing(_ root: [String: Any], _ change: (inout [String: Any]) throws -> Void) throws -> Data {
        var root = root
        var board = try XCTUnwrap(root["board"] as? [String: Any])
        try change(&board)
        root["board"] = board
        return try JSONSerialization.data(withJSONObject: root)
    }

    private func assertRefused(
        _ data: Data, _ code: String, version: Int = 6, location: String? = nil, _ name: String, line: UInt = #line
    ) throws {
        try data.write(to: url)
        XCTAssertThrowsError(try store.load(), name, line: line) {
            let failure = $0 as? BoardMigrationFailure
            XCTAssertEqual(failure?.code, code, name, line: line)
            XCTAssertEqual(failure?.sourceVersion, version, name, line: line)
            XCTAssertEqual(failure?.location, location, name, line: line)
        }
        XCTAssertEqual(try Data(contentsOf: url), data, name, line: line)
    }

    // MARK: - Library

    func testSaveAddsThenReplacesInPlace() throws {
        var board = Board(first: [])
        XCTAssertEqual(board.multis, [])
        let first = list(name: " 첫째 "), second = list(name: "둘째")
        try board.saveMulti(first)
        try board.saveMulti(second)
        XCTAssertEqual(board.multis.map(\.name), ["첫째", "둘째"], "Names are trimmed")
        XCTAssertEqual(board.multi(first.id)?.steps, first.steps)
        XCTAssertNil(board.multi(UUID()))

        try board.saveMulti(list(.discord(.mute), id: first.id, name: "바뀜"))
        XCTAssertEqual(board.multis.map(\.id), [first.id, second.id])
        XCTAssertEqual(board.multi(first.id)?.name, "바뀜")
        XCTAssertEqual(board.multi(first.id)?.steps.last?.command, .discord(.mute))
    }

    func testInvalidListsAreRejected() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let target = try board.createFolder(name: "Folder")
        try board.saveMulti(list())
        let id = board.multis[0].id
        for invalid in [list(.delay(0)), list(.delay(0), id: id), list(.folder(UUID())), list(.page(UUID())),
                        list(.folder(page)), list(.page(target)),
                        MultiAction(name: "짧음", steps: [MultiStep(command: .delay(1))])] {
            assertRejected(board, .invalidStructure) { try $0.saveMulti(invalid) }
        }
        XCTAssertThrowsError(try board.saveMulti(list(name: " "))) {
            XCTAssertEqual($0 as? DeckError, .invalidTitle)
        }
    }

    func testKeysShareAListAndProtectIt() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let shared = list()
        assertRejected(board, .invalidStructure) { try $0.set(self.key(tap: .multi(shared.id)), at: 0, on: page) }
        try board.saveMulti(shared)
        try board.set(key(tap: .multi(shared.id), long: .multi(shared.id)), at: 0, on: page)
        try board.set(key(tap: .obs(.record), long: .multi(shared.id)), at: 3, on: page)
        let expected = [
            FolderReference(page: page, index: 0, isLong: false), FolderReference(page: page, index: 0, isLong: true),
            FolderReference(page: page, index: 3, isLong: true),
        ]
        XCTAssertEqual(board.multiReferences(to: shared.id), expected)
        XCTAssertEqual(board.references(to: shared.id), [])
        XCTAssertNil(board.slots(page)[0]?.effectiveService)

        assertRejected(board, .multiInUse) { try $0.deleteMulti(shared.id) }
        assertRejected(board, .unknownMulti) { try $0.deleteMulti(UUID()) }
        for index in [0, 3] { try board.set(nil, at: index, on: page) }
        try board.deleteMulti(shared.id)
        XCTAssertEqual(board, Board(first: []), "An emptied library equals one that never existed")
    }

    func testOnlyRegularKeysWithoutAHoldRunLists() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let shared = list()
        try board.saveMulti(shared)
        for kind in [KeyKind.folder, .next, .previous] {
            var entry = key(tap: .multi(shared.id))
            entry.kind = kind
            assertRejected(board, .invalidStructure) { try $0.set(entry, at: 0, on: page) }
        }
        let hold = KeyAction.discord(DiscordBinding(.talk))
        assertRejected(board, .invalidStructure) {
            try $0.set(self.key(tap: hold, long: .multi(shared.id)), at: 0, on: page)
        }
        assertRejected(board, .invalidStructure) {
            try $0.set(self.key(tap: .multi(shared.id), long: hold), at: 0, on: page)
        }
    }

    // MARK: - Navigation

    func testDestinationIsKeptApartFromOrdinaryLinks() throws {
        var board = Board(first: [])
        let page = board.normalStart, other = try board.addPage()
        let target = try board.createFolder(name: "Folder")
        try board.set(key(), at: 1, on: target)
        let toFolder = list(.folder(target)), toPage = list(.page(other)), plain = list()
        for item in [toFolder, toPage, plain] { try board.saveMulti(item) }
        try board.set(key(tap: .multi(toFolder.id), long: .multi(toPage.id)), at: 0, on: page)
        try board.set(key(tap: .multi(plain.id)), at: 1, on: page)
        // The page itself is shown while locked, so only the lists can be what leads nowhere.
        try board.setPageLocked(page, enabled: true)
        XCTAssertNotNil(board.slots(page, locked: true)[0])

        for locked in [false, true] {
            for longPress in [false, true] {
                XCTAssertNil(board.destination(from: page, index: 0, locked: locked, longPress: longPress))
                XCTAssertFalse(board.canEnter(from: page, index: 0, longPress: longPress, locked: locked))
            }
        }
        XCTAssertEqual(board.references(to: target), [])
        XCTAssertEqual(board.slots(target, locked: true), Array(repeating: nil, count: 15), "No locked route")

        XCTAssertEqual(board.multiDestination(from: page, action: toFolder.id), target)
        XCTAssertEqual(board.multiDestination(from: page, action: toPage.id), other)
        XCTAssertNil(board.multiDestination(from: page, action: plain.id))
        XCTAssertNil(board.multiDestination(from: other, action: toFolder.id), "No key there runs it")
        XCTAssertNil(board.multiDestination(from: UUID(), action: toFolder.id))

        // Back still works in a folder that only a multi-action opens, but not while locked.
        XCTAssertEqual(board.parent(of: target), page)
        XCTAssertEqual(board.destination(from: target, index: 0, locked: false), page)
        XCTAssertEqual(board.destination(from: target, index: 0, locked: false, path: [page]), page)
        XCTAssertNil(board.destination(from: target, index: 0, locked: true))
    }

    func testFoldersBehindListsCountForUsageOnlyWhileUnlocked() throws {
        var board = Board(first: [])
        let target = try board.createFolder(name: "Folder")
        var usage = key()
        usage.serviceDisplay = .codex
        usage.serviceLocked = true
        try board.set(usage, at: 1, on: target)
        let opening = list(.folder(target))
        try board.saveMulti(opening)
        XCTAssertEqual(board.quotaAccounts(locked: false), [])
        try board.set(key(long: .multi(opening.id)), at: 0, on: board.normalStart)
        try board.setPageLocked(board.normalStart, enabled: true)
        XCTAssertNotNil(board.slots(board.normalStart, locked: true)[0])
        XCTAssertEqual(board.quotaAccounts(locked: false), [.codex])
        XCTAssertEqual(board.quotaAccounts(locked: true), [])
    }

    func testCyclesThroughListsAreRejected() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let outer = try board.createFolder(name: "Outer"), inner = try board.createFolder(name: "Inner")
        let toOuter = list(.folder(outer)), toInner = list(.folder(inner)), plain = list()
        for item in [toOuter, toInner, plain] { try board.saveMulti(item) }
        for entry in [key(tap: .multi(toOuter.id)), key(long: .multi(toOuter.id))] {
            assertRejected(board, .invalidStructure) { try $0.set(entry, at: 1, on: outer) }
        }

        try board.set(key(tap: .multi(toInner.id)), at: 1, on: outer)
        assertRejected(board, .invalidStructure) { try $0.set(self.key(tap: .folder(outer)), at: 1, on: inner) }
        assertRejected(board, .invalidStructure) { try $0.set(self.key(long: .multi(toOuter.id)), at: 1, on: inner) }

        // Changing a shared list is checked for every key that runs it.
        try board.set(key(tap: .multi(plain.id)), at: 1, on: inner)
        try board.set(key(tap: .multi(plain.id)), at: 0, on: page)
        assertRejected(board, .invalidStructure) { try $0.saveMulti(self.list(.folder(outer), id: plain.id)) }
        XCTAssertNoThrow(try board.saveMulti(list(.page(page), id: plain.id)), "Pages end the route")
    }

    func testDepthIncludesLists() throws {
        var board = Board(first: [])
        var target = try board.createFolder(name: "Leaf")
        for level in 1..<8 {
            let next = try board.createFolder(name: "Level \(level)")
            let opening = list(.folder(target))
            try board.saveMulti(opening)
            try board.set(key(tap: .multi(opening.id)), at: 1, on: next)
            target = next
        }
        let top = list(.folder(target))
        try board.saveMulti(top)
        try board.set(key(tap: .multi(top.id)), at: 0, on: board.normalStart)
        let extra = try board.createFolder(name: "Extra")
        assertRejected(board, .depthLimitExceeded) { try $0.set(self.key(tap: .multi(top.id)), at: 1, on: extra) }
    }

    func testListsProtectTheirFolderEvenWithoutAKey() throws {
        var board = Board(first: [])
        let target = try board.createFolder(name: "Folder")
        let first = list(.folder(target)), second = list(.folder(target))
        try board.saveMulti(first)
        try board.saveMulti(second)
        XCTAssertEqual(board.multis(opening: target).map(\.id), [first.id, second.id])
        assertRejected(board, .folderInUse) { try $0.deleteFolder(target) }
        try board.deleteMulti(first.id)
        assertRejected(board, .folderInUse) { try $0.deleteFolder(target) }
        try board.saveMulti(list(id: second.id))
        XCTAssertNoThrow(try board.deleteFolder(target))
        XCTAssertEqual(board.multis.map(\.id), [second.id])
    }

    func testCopiedFoldersRunTheSameLists() throws {
        var board = Board(first: [])
        let source = try board.createFolder(name: "Source"), target = try board.createFolder(name: "Target")
        let opening = list(.folder(target))
        try board.saveMulti(opening)
        try board.set(key(tap: .multi(opening.id)), at: 1, on: source)
        let before = board.multis
        let copy = try board.duplicateFolder(source, name: "Copy")
        XCTAssertEqual(board.slots(copy)[1]?.action, .multi(opening.id))
        XCTAssertEqual(board.multis, before)
        XCTAssertEqual(board.folderIDs.count, 3, "The target is shared, not copied")
        XCTAssertEqual(board.multiReferences(to: opening.id).count, 2)
    }

    // MARK: - Storage

    /// Page with a key that runs a list ending in a folder.
    private func sample() throws -> Board {
        var board = Board(first: [])
        let target = try board.createFolder(name: "Folder")
        let app = MultiStep(command: .local(.app("/Missing-ColaDeck/Secret.app"), wait: true), continueOnFailure: true)
        let chord = ShortcutChord(keyCode: 0, modifiers: .command)
        let list = MultiAction(name: "회의", steps: [
            app, MultiStep(command: .shortcut(chord, openedBy: app.id)), MultiStep(command: .folder(target)),
        ])
        try board.saveMulti(list)
        try board.set(key(tap: .multi(list.id)), at: 0, on: board.normalStart)
        return board
    }

    func testListsSurviveSaveAndReload() throws {
        let board = try sample()
        try store.save(board)
        let data = try Data(contentsOf: url)
        XCTAssertEqual(try store.load(), board)
        XCTAssertEqual(try store.load().multis, board.multis)
        XCTAssertEqual(try Data(contentsOf: url), data, "Loading must not rewrite the file")
        XCTAssertEqual(try root()["version"] as? Int, 6)

        var changed = board
        try changed.saveMulti(list())
        XCTAssertNotEqual(changed, board)
        try store.save(changed, replacing: board)
        XCTAssertThrowsError(try store.save(Board(first: []), replacing: board)) {
            XCTAssertEqual($0 as? BoardStoreError, .conflict)
        }
    }

    // AC-064, AC-058. Keep path-only launches alongside pinned apps, even when none are on disk.
    func testAppStepsPreserveTargetsAndExistingLayout() throws {
        var original = try sample()
        let page = original.normalStart
        try original.setPageLocked(page, enabled: true)
        try store.save(original)
        var edited = try store.load()
        let app = AppTarget(path: "/Demo.app", bundleID: "test.example", identity: "fixture")
        let site = AppTarget(path: "/Site.app", bundleID: "com.apple.Safari.WebApp.\(UUID().uuidString)",
                             identity: "web2:fixture", resolvedPath: "/Apps/Site.app", isWebApp: true)
        let open = MultiStep(command: .local(.openApp(site), wait: false), continueOnFailure: true)
        let chord = ShortcutChord(keyCode: 0, modifiers: .command)
        let actions = MultiAction(name: "Apps", steps: [
            open, MultiStep(command: .local(.openApp(app), wait: true)),
            MultiStep(command: .shortcut(chord, openedBy: open.id)),
            MultiStep(command: .local(.quit(site), wait: false)), MultiStep(command: .local(.quit(app), wait: false))
        ])
        try edited.saveMulti(actions)
        try edited.set(key(tap: .multi(actions.id), visible: false), at: 1, on: page)
        try store.save(edited, replacing: original)
        let loaded = try store.load()
        XCTAssertEqual(loaded, edited)
        XCTAssertEqual(loaded.multis, original.multis + [actions])
        XCTAssertEqual(loaded.slots(page, locked: true), original.slots(page, locked: true))
        XCTAssertEqual(try root()["version"] as? Int, 6)
        let untrusted = try BoardRestore.plan(current: original, backup: loaded, pages: nil, trusted: false)
        XCTAssertEqual(untrusted.board.multis, original.multis, "Only the list of the retained key stays")
        XCTAssertEqual(untrusted.board.slots(page)[0], original.slots(page)[0])
        XCTAssertNil(untrusted.board.slots(page)[1]?.action)
    }

    // AC-064. Edits and externally modified files must pass the same checks.
    func testForgedAppStepsCannotReplaceAList() throws {
        let board = try sample()
        try store.save(board)
        let original = try root()
        let webID = "com.apple.Safari.WebApp." + UUID().uuidString
        let disguised = AppTarget(path: "/Site.app", bundleID: webID, identity: "fixture")
        let fake = AppTarget(path: "/Safari.app", bundleID: "com.apple.Safari", identity: "fixture", isWebApp: true)
        let app = AppTarget(path: "/Demo.app", bundleID: "test.example", identity: "fixture")
        let invalid: [MultiCommand] = [
            .local(.openApp(disguised), wait: true), .local(.quit(fake), wait: false), .local(.quit(app), wait: true)
        ]
        for command in invalid {
            let replacement = list(command, id: board.multis[0].id)
            assertRejected(board, .invalidStructure) { try $0.saveMulti(replacement) }
            let changed = try editing(original) {
                $0["multis"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([replacement]))
            }
            try assertRefused(changed, "invalidContent", location: "multis[0]", "invalid app step")
        }
    }

    func testFilesWithoutListsStayAsTheyWere() throws {
        let board = Board(first: [])
        try store.save(board)
        let stored = try XCTUnwrap(root()["board"] as? [String: Any])
        XCTAssertNil(stored["multis"])
        XCTAssertEqual(try store.load().multis, [])

        try editing(root()) { $0["multis"] = [Any]() }.write(to: url)
        XCTAssertEqual(try store.load(), board, "An explicitly empty library is the same")
    }

    func testDamagedListsAreRefusedByPositionOnly() throws {
        try store.save(sample())
        let original = try root()
        func editingLists(_ change: (inout [[String: Any]]) throws -> Void) throws -> Data {
            try editing(original) { board in
                var lists = try XCTUnwrap(board["multis"] as? [[String: Any]])
                try change(&lists)
                board["multis"] = lists
            }
        }
        func editingStep(_ index: Int, _ change: (inout [String: Any]) -> Void) throws -> Data {
            try editingLists { lists in
                var steps = try XCTUnwrap(lists[0]["steps"] as? [[String: Any]])
                change(&steps[index])
                lists[0]["steps"] = steps
            }
        }
        try assertRefused(editing(original) { $0["multis"] = NSNull() }, "unknownField", "null")
        try assertRefused(editing(original) { $0["multis"] = nil }, "invalidContent",
                          location: "panels[0].slots[0]", "missing list")
        try assertRefused(editingLists { $0.append($0[0]) }, "invalidContent", location: "multis[1]", "repeated ID")
        try assertRefused(editingLists { $0[0]["extra"] = 1 }, "unknownField", location: "multis[0]", "extra field")
        try assertRefused(editingLists { $0[0]["name"] = " " }, "invalidContent", location: "multis[0]", "name")
        try assertRefused(editingStep(2) { $0["command"] = ["folder": ["_0": UUID().uuidString]] },
                          "invalidContent", location: "multis[0]", "missing folder")
        try assertRefused(editingStep(2) { $0["command"] = ["multi": ["_0": UUID().uuidString]] },
                          "damaged", location: "multis[0].steps[2]", "nested list")
        try assertRefused(editingStep(1) { $0["extra"] = 1 },
                          "unknownField", location: "multis[0].steps[1]", "extra step field")
    }

    func testOlderVersionsCannotHoldLists() throws {
        let action = try JSONSerialization.jsonObject(with: JSONEncoder().encode(KeyAction.multi(UUID())))
        let text = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: action), encoding: .utf8))
        for (version, fixture) in [(2, BoardFixtures.v2), (3, BoardFixtures.v3), (4, BoardFixtures.v4)] {
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(fixture.utf8)) as? [String: Any])
            try assertRefused(editing(root) { $0["multis"] = [Any]() }, "unknownField", version: version, "v\(version)")
            guard version > 2 else { continue }
            let changed = fixture.replacingOccurrences(of: #"{"obs":{"_0":"buffer"}}"#, with: text)
            XCTAssertNotEqual(changed, fixture)
            try assertRefused(Data(changed.utf8), "unknownField", version: version,
                              location: "panels[0].slots[7]", "v\(version) action")
        }
    }

    func testMigratedBoardsStartEmptyAndKeepAddedLists() throws {
        for fixture in [BoardFixtures.v2, BoardFixtures.v3, BoardFixtures.v4] {
            try Data(fixture.utf8).write(to: url)
            let migrated = try store.load()
            XCTAssertEqual(migrated.multis, [])
            var edited = migrated
            let child = try XCTUnwrap(UUID(uuidString: BoardFixtures.child))
            let opening = list(.folder(child))
            try edited.saveMulti(opening)
            try edited.set(key(tap: .multi(opening.id)), at: 5, on: edited.pages[0])
            try store.save(edited, replacing: migrated)
            XCTAssertEqual(try store.load(), edited)
            XCTAssertEqual(try store.load().folderIDs, migrated.folderIDs)
            try FileManager.default.removeItem(at: url)
        }
    }
}

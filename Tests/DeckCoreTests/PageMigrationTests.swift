import Foundation
import XCTest
@testable import DeckCore

/// AC-033, AC-048: v5 boards gain page settings once and lose nothing, and v6 files are read strictly.
final class PageMigrationTests: XCTestCase {
    private struct Interruption: Error {}

    private let folder = FileManager.default.temporaryDirectory
        .appending(path: "PageMigrationTests-\(UUID().uuidString)")
    private var url: URL { folder.appending(path: "board.json") }
    private var store: BoardStore { BoardStore(url: url) }
    private let original = Data(BoardFixtures.v5.utf8)
    private let slot = "panels[0].slots[0]"
    private let blank = [Entry?](repeating: nil, count: 15)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: - Helpers

    private func id(_ text: String) throws -> UUID {
        try XCTUnwrap(UUID(uuidString: text))
    }

    private func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted()
    }

    private func root(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func boardFields(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(root(data)["board"] as? [String: Any])
    }

    private func editBoard(_ data: Data, _ change: (inout [String: Any]) throws -> Void) throws -> Data {
        var root = try root(data)
        var board = try XCTUnwrap(root["board"] as? [String: Any])
        try change(&board)
        root["board"] = board
        return try JSONSerialization.data(withJSONObject: root)
    }

    private func editKey(
        _ data: Data, panel: Int = 0, slot: Int = 0, _ change: (inout [String: Any]) throws -> Void
    ) throws -> Data {
        try editBoard(data) { board in
            var panels = try XCTUnwrap(board["panels"] as? [[String: Any]])
            var slots = try XCTUnwrap(panels[panel]["slots"] as? [Any])
            var entry = try XCTUnwrap(slots[slot] as? [String: Any])
            try change(&entry)
            slots[slot] = entry
            panels[panel]["slots"] = slots
            board["panels"] = panels
        }
    }

    /// The file must be rejected and stay as it is, even when saving, without a backup.
    private func assertRejected(
        _ data: Data, _ code: String, _ stage: String, version: Int, location: String? = nil,
        _ name: String, line: UInt = #line
    ) throws {
        try data.write(to: url)
        XCTAssertThrowsError(try store.load(), name, line: line) {
            let failure = $0 as? BoardMigrationFailure
            XCTAssertEqual(failure?.code, code, name, line: line)
            XCTAssertEqual(failure?.stage, stage, name, line: line)
            XCTAssertEqual(failure?.sourceVersion, version, name, line: line)
            XCTAssertEqual(failure?.location, location, name, line: line)
            XCTAssertEqual(failure?.backupVerified, false, name, line: line)
        }
        XCTAssertThrowsError(try store.save(Board(first: [])), name, line: line)
        XCTAssertEqual(try Data(contentsOf: url), data, name, line: line)
        XCTAssertEqual(try names(), ["board.json"], name, line: line)
    }

    // MARK: - Converting v5

    func testV5LocalAppCannotIntroduceNewCommands() throws {
        let target = AppTarget(path: "/Demo.app", bundleID: "test.Demo", identity: "sample")
        func encoded(_ command: LocalAction) throws -> Any {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(KeyAction.local(command)))
        }
        for field in ["action", "longAction"] {
            for command in [LocalAction.openApp(target), .quit(target)] {
                let data = try editKey(original, slot: 5) { $0[field] = try encoded(command) }
                try assertRejected(data, "unknownField", "decode", version: 5,
                                   location: "panels[0].slots[5]", field)
            }
        }
        let legacy = try editKey(original, slot: 5) { $0["action"] = try encoded(.app(target.path)) }
        try legacy.write(to: url)
        let board = try store.load()
        let first = try id(BoardFixtures.first)
        XCTAssertEqual(board.slots(first)[5]?.action, .local(.app(target.path)))
        let current = try editKey(Data(contentsOf: url), slot: 5) {
            $0["action"] = try encoded(.openApp(target))
            $0["longAction"] = try encoded(.quit(target))
            $0["suppressDefaultLong"] = false
        }
        try current.write(to: url)
        let updated = try store.load()
        XCTAssertEqual(updated.slots(first)[5]?.action, .local(.openApp(target)))
        XCTAssertEqual(updated.slots(first)[5]?.longAction, .local(.quit(target)))
        try store.save(updated)
        XCTAssertEqual(try store.load(), updated)
    }

    func testV5ConvertsOnceWithAnExactPrivateBackup() throws {
        try original.write(to: url)
        let loaded = try store.load()
        let converted = try Data(contentsOf: url)
        XCTAssertEqual(try root(converted)["version"] as? Int, 6)

        let backup = try XCTUnwrap(names().first { $0.hasPrefix("board.json.v5-") && $0.hasSuffix(".backup") })
        XCTAssertEqual(try names(), ["board.json", backup])
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: backup)), original)
        for name in ["board.json", backup] {
            let path = folder.appending(path: name).path(percentEncoded: false)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o600)
        }

        for _ in 0..<3 { XCTAssertEqual(try store.load(), loaded) }
        XCTAssertEqual(try Data(contentsOf: url), converted)
        XCTAssertEqual(try names(), ["board.json", backup])
    }

    func testV5LosesNoFieldGrantOrFolder() throws {
        try original.write(to: url)
        let loaded = try store.load()
        var fields = try boardFields(Data(contentsOf: url))
        XCTAssertNotNil(fields.removeValue(forKey: "pageSettings"))
        // Every key gains these two. `HomeStatusTests` covers their values.
        var panels = try XCTUnwrap(fields["panels"] as? [[String: Any]])
        for panel in panels.indices {
            var slots = try XCTUnwrap(panels[panel]["slots"] as? [Any])
            for index in slots.indices {
                guard var entry = slots[index] as? [String: Any] else { continue }
                for name in ["homeStatusLocked", "longHomeStatusLocked"] {
                    XCTAssertNotNil(entry.removeValue(forKey: name) as? Bool)
                }
                slots[index] = entry
            }
            panels[panel]["slots"] = slots
        }
        fields["panels"] = panels
        XCTAssertEqual(fields as NSDictionary, try boardFields(original) as NSDictionary)

        let first = try id(BoardFixtures.first), second = try id(BoardFixtures.second)
        let presets = try id(BoardFixtures.child), shared = try id(BoardFixtures.shared)
        XCTAssertEqual(loaded.pages, [first, second])
        XCTAssertEqual(loaded.normalStart, second)
        XCTAssertEqual(loaded.pages.map { loaded.pageName($0) }, [nil, nil])
        XCTAssertEqual(loaded.folderIDs, [presets, shared, try id(BoardFixtures.unused)])
        XCTAssertEqual(loaded.folderIDs.map { loaded.folderName($0) }, ["에어컨", "공용 폴더", "보관"])
        XCTAssertEqual(loaded.climateSource(presets)?.entityID, "climate.example")
        XCTAssertEqual(loaded.multis.map(\.id), [try id(BoardFixtures.multi)])
        XCTAssertTrue(loaded.usesCommonTiming, "The rules for v2 through v4 would turn this off")
        XCTAssertEqual(loaded.timing, LongPressSettings(recognition: 40, cancellation: 120, cancellationEnabled: false))

        let keys = loaded.slots(first)
        XCTAssertEqual(keys[0]?.ha?.controlLocked, true)
        XCTAssertEqual(keys[0]?.longAction, .folder(presets))
        XCTAssertEqual(keys[1]?.discord, DiscordBinding(.mute, muteWhileLocked: true))
        XCTAssertEqual(keys[1]?.serviceLocked, true)
        XCTAssertEqual(keys[2]?.action, .quota(QuotaBinding(.codex, allowLocked: true)))
        XCTAssertTrue((loaded.pages + loaded.folderIDs).flatMap { loaded.slots($0) }
            .allSatisfy { $0?.importIssue == nil })
    }

    func testV5KeepsWhatItsLockedStartShowed() throws {
        try original.write(to: url)
        let board = try store.load()
        let first = try id(BoardFixtures.first), second = try id(BoardFixtures.second)
        XCTAssertEqual(board.activeLockedStart, first)
        XCTAssertTrue(board.lockedPages.contains(first))
        XCTAssertFalse(board.lockedPages.contains(second), "It has no visible key")
        XCTAssertTrue(board.reachableLockedPages.contains(first))

        XCTAssertEqual(board.slots(first, locked: true), board.slots(first).map { $0?.visible == true ? $0 : nil })
        XCTAssertEqual(board.slots(second, locked: true), blank)
        XCTAssertEqual(board.destination(from: first, index: 0, locked: true, longPress: true), try id(BoardFixtures.child))
        XCTAssertEqual(board.destination(from: first, index: 3, locked: true), try id(BoardFixtures.shared))
    }

    func testV5WithAHiddenLockedStartStaysBlankWithoutAFallback() throws {
        try editBoard(original) { $0["lockedStart"] = BoardFixtures.second }.write(to: url)
        let board = try store.load()
        XCTAssertNil(board.activeLockedStart)
        XCTAssertEqual(board.lockedStart, try id(BoardFixtures.second))
        XCTAssertEqual(board.reachableLockedPages, [])
        for page in board.pages { XCTAssertEqual(board.slots(page, locked: true), blank) }
        XCTAssertEqual(try store.load(), board)
    }

    func testV5CannotHoldLaterFields() throws {
        let settings = try XCTUnwrap(boardFields(StoredBoard.encode(Board(first: [])))["pageSettings"])
        for value in [settings, [String: Any](), NSNull()] as [Any] {
            try assertRejected(editBoard(original) { $0["pageSettings"] = value }, "unknownField", "decode",
                               version: 5, "settings \(value)")
        }
        for value in ["unsupported", "unapproved", "SYNTHETIC", NSNull()] as [Any] {
            try assertRejected(editKey(original) { $0["importIssue"] = value }, "unknownField", "decode",
                               version: 5, location: slot, "issue \(value)")
        }
    }

    func testInvalidV5ContentIsRejectedByPosition() throws {
        let preset: [String: Any] = ["entityID": "scene.example", "title": "냉방", "visible": true, "controlLocked": true]
        let cases: [(name: String, data: Data, location: String?)] = [
            ("hidden key with locked control", try editKey(original) { $0["visible"] = false }, slot),
            // v4 stored presets this way. In v5 they are damage, not something to convert.
            ("embedded preset", try editKey(original) { entry in
                var action = try XCTUnwrap(entry["action"] as? [String: [String: Any]])
                var binding = try XCTUnwrap(action["ha"]?["_0"] as? [String: Any])
                binding["presets"] = [preset as Any] + [Any](repeating: NSNull(), count: 5)
                action["ha"] = ["_0": binding]
                entry["action"] = action
            }, slot),
            ("missing folder", try editKey(original, slot: 3) { $0["child"] = BoardFixtures.server },
             "panels[0].slots[3]"),
            ("missing list", try editBoard(original) { $0["multis"] = nil }, "panels[0].slots[4]"),
            ("missing start", try editBoard(original) { $0["normalStart"] = BoardFixtures.server }, nil),
        ]
        for item in cases {
            try assertRejected(item.data, "invalidContent", "validate", version: 5, location: item.location, item.name)
        }
    }

    func testInterruptedV5ConversionKeepsTheOriginalAndItsBackup() throws {
        try original.write(to: url)
        let failing = BoardStore(url: url) { throw Interruption() }
        for _ in 0..<2 {
            XCTAssertThrowsError(try failing.load()) {
                let failure = $0 as? BoardMigrationFailure
                XCTAssertEqual(failure?.stage, "commit")
                XCTAssertEqual(failure?.sourceVersion, 5)
                XCTAssertEqual(failure?.backupVerified, true)
            }
            XCTAssertEqual(try Data(contentsOf: url), original)
            XCTAssertEqual(try names().count, 2)
        }
        let files = try names()
        XCTAssertNoThrow(try store.load())
        XCTAssertEqual(try names(), files, "The retry reuses the backup")
    }

    // MARK: - v6 files

    func testV6RequiresPageSettings() throws {
        try store.save(Board(first: []))
        let v6 = try Data(contentsOf: url)
        for value in [nil, NSNull(), "yes"] as [Any?] {
            try assertRejected(editBoard(v6) { $0["pageSettings"] = value }, "damaged", "decode", version: 6,
                               String(describing: value))
        }
        try assertRejected(editBoard(v6) { $0["extra"] = 1 }, "unknownField", "decode", version: 6, "extra")
        // A v5 file that only claims to be v6 is not converted.
        var claimed = try root(original)
        claimed["version"] = 6
        try assertRejected(JSONSerialization.data(withJSONObject: claimed), "damaged", "decode", version: 6, "claimed")
    }

    func testPageSettingsRoundTrip() throws {
        var board = Board(first: [])
        let first = board.normalStart, second = try board.addPage()
        var key = Entry(tile: Tile(title: "키", symbol: "star", colorIndex: 0), visible: true)
        for page in [first, second] { try board.set(key, at: 0, on: page) }
        try board.renamePage(second, to: "거실")
        try board.setPageLocked(second, enabled: true)
        try board.setLockedStart(second)
        try store.save(board)
        var loaded = try store.load()
        XCTAssertEqual(loaded, board)
        XCTAssertEqual(loaded.pageName(second), "거실")
        XCTAssertNil(loaded.pageName(first))
        XCTAssertEqual(loaded.activeLockedStart, second)

        // No start is a stored choice of its own, and keeps the switches.
        try board.setLockedStart(nil)
        try store.save(board, replacing: loaded)
        loaded = try store.load()
        XCTAssertEqual(loaded, board)
        XCTAssertNil(loaded.activeLockedStart)
        XCTAssertTrue(loaded.lockedPages.contains(second))

        key.visible = false
        key.importIssue = .unsupported
        try board.set(key, at: 1, on: first)
        try store.save(board, replacing: loaded)
        XCTAssertEqual(try store.load(), board)
        XCTAssertEqual(try store.load().slots(first)[1]?.importIssue, .unsupported)
        XCTAssertEqual(try names(), ["board.json"])
    }

    func testUnknownImportIssueIsRejected() throws {
        var board = Board(first: [])
        var key = Entry(tile: Tile(title: "키", symbol: "star", colorIndex: 0))
        key.importIssue = .unapproved
        try board.set(key, at: 0, on: board.normalStart)
        try store.save(board)
        let v6 = try Data(contentsOf: url)
        try assertRejected(editKey(v6) { $0["importIssue"] = "SYNTHETIC" }, "damaged", "decode", version: 6,
                           location: slot, "unknown issue")
    }
}

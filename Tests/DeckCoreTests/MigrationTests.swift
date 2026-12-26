import XCTest
import Foundation
@testable import DeckCore

/// AC-022: older boards become v6 once, on load, with an exact backup and no downgrade.
/// What is specific to v5 is in `PageMigrationTests`.
final class MigrationTests: XCTestCase {
    private struct Interruption: Error {}

    private let folder = FileManager.default.temporaryDirectory.appending(path: "MigrationTests-\(UUID().uuidString)")
    private var url: URL { folder.appending(path: "board.json") }
    private var layoutURL: URL { folder.appending(path: "layout.json") }
    private var store: BoardStore { BoardStore(url: url) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: - Helpers

    private func board(_ title: String = "A", action: OBSAction? = nil) throws -> Board {
        let tile = Tile(title: title, symbol: "star", colorIndex: 0)
        var board = Board(first: [tile])
        var entry = Entry(tile: tile)
        entry.obs = action
        let page = board.normalStart
        try board.set(entry, at: 0, on: page)
        return board
    }

    private func action(_ board: Board) -> OBSAction? {
        board.slots(board.normalStart)[0]?.obs
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func storedVersion() throws -> Int? {
        try object(Data(contentsOf: url))["version"] as? Int
    }

    private func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted()
    }

    private func backups() throws -> [URL] {
        try names().filter { $0.hasSuffix(".backup") }.map { folder.appending(path: $0) }
    }

    private func editRoot(_ fixture: String, _ change: (inout [String: Any]) -> Void) throws -> Data {
        var root = try object(Data(fixture.utf8))
        change(&root)
        return try JSONSerialization.data(withJSONObject: root)
    }

    private func editBoard(_ fixture: String, _ change: (inout [String: Any]) throws -> Void) throws -> Data {
        var root = try object(Data(fixture.utf8))
        var board = try XCTUnwrap(root["board"] as? [String: Any])
        try change(&board)
        root["board"] = board
        return try JSONSerialization.data(withJSONObject: root)
    }

    /// Changes the first panel of a fixture.
    private func editPanel(_ fixture: String, _ change: (inout [String: Any]) throws -> Void) throws -> Data {
        try editBoard(fixture) { board in
            var panels = try XCTUnwrap(board["panels"] as? [[String: Any]])
            try change(&panels[0])
            board["panels"] = panels
        }
    }

    /// Changes one key on the first panel of a fixture.
    private func edit(
        _ fixture: String, slot: Int = 0, _ change: (inout [String: Any]) -> Void
    ) throws -> Data {
        try editPanel(fixture) { panel in
            var slots = try XCTUnwrap(panel["slots"] as? [Any])
            var entry = try XCTUnwrap(slots[slot] as? [String: Any])
            change(&entry)
            slots[slot] = entry
            panel["slots"] = slots
        }
    }

    /// Checks a converted climate key and returns the folder that now holds its presets.
    private func presetFolder(
        in board: Board, page: UUID, index: Int, climate: String, controlLocked: Bool, line: UInt = #line
    ) throws -> UUID {
        let server = try XCTUnwrap(UUID(uuidString: BoardFixtures.server))
        let entry = try XCTUnwrap(board.slots(page)[index], line: line)
        // A fresh binding has neither presets nor preset positions.
        XCTAssertEqual(entry.action, .ha(HABinding(serverID: server, entityID: climate, controlLocked: controlLocked)),
                       line: line)
        var folder: UUID?
        if case .folder(let id)? = entry.longAction { folder = id }
        let id = try XCTUnwrap(folder, "Holding the key must open the presets", line: line)
        XCTAssertTrue(board.folderIDs.contains(id), line: line)
        XCTAssertNotNil(board.folderName(id), line: line)
        XCTAssertEqual(board.climateSource(id), HABinding(serverID: server, entityID: climate), line: line)
        return id
    }

    /// Checks that a folder holds Back and exactly the given presets, by key index.
    private func assertPresets(
        _ presets: [Int: HAPreset], in folder: UUID, of board: Board, climate: String, line: UInt = #line
    ) throws {
        let server = try XCTUnwrap(UUID(uuidString: BoardFixtures.server))
        for (index, entry) in board.slots(folder).enumerated() {
            if index == 0 {
                XCTAssertEqual(entry?.kind, .back, line: line)
            } else if let preset = presets[index] {
                XCTAssertEqual(entry?.kind, .regular, line: line)
                XCTAssertEqual(entry?.tile.title, preset.title, line: line)
                XCTAssertEqual(entry?.visible, preset.visible, line: line)
                XCTAssertEqual(entry?.action,
                               .preset(ClimatePreset(serverID: server, climateID: climate, item: preset)), line: line)
                XCTAssertNil(entry?.longAction, line: line)
            } else {
                XCTAssertNil(entry, "slot \(index)", line: line)
            }
        }
    }

    @discardableResult
    private func assertFailure(
        _ code: String, _ stage: String, version: Int? = nil, backup: Bool = false, location: String? = nil,
        _ name: String = "", store other: BoardStore? = nil, line: UInt = #line
    ) -> BoardMigrationFailure? {
        do {
            _ = try (other ?? store).load()
            XCTFail("\(name): expected a failure", line: line)
        } catch let failure as BoardMigrationFailure {
            XCTAssertEqual(failure.code, code, name, line: line)
            XCTAssertEqual(failure.stage, stage, name, line: line)
            XCTAssertEqual(failure.sourceVersion, version, name, line: line)
            XCTAssertEqual(failure.backupVerified, backup, name, line: line)
            XCTAssertEqual(failure.location, location, name, line: line)
            return failure
        } catch {
            XCTFail("\(name): unexpected error \(error)", line: line)
        }
        return nil
    }

    private func assertConflict(line: UInt = #line, _ operation: () throws -> Void) {
        XCTAssertThrowsError(try operation(), line: line) {
            XCTAssertEqual($0 as? BoardStoreError, .conflict, line: line)
        }
    }

    /// Checks everything the v2 and v3 fixtures have in common.
    private func assertFixtureContents(_ board: Board, line: UInt = #line) throws {
        let first = try XCTUnwrap(UUID(uuidString: BoardFixtures.first))
        let second = try XCTUnwrap(UUID(uuidString: BoardFixtures.second))
        let child = try XCTUnwrap(UUID(uuidString: BoardFixtures.child))
        XCTAssertEqual(board.pages, [first, second], line: line)
        XCTAssertEqual(board.normalStart, second, line: line)
        XCTAssertEqual(board.lockedStart, first, line: line)
        XCTAssertEqual(board.activeLockedStart, first, line: line)
        XCTAssertTrue(board.lockedPages.contains(first), line: line)
        XCTAssertEqual(board.pages.map { board.pageName($0) }, [nil, nil], line: line)
        XCTAssertFalse(board.usesCommonTiming, line: line)

        let slots = board.slots(first)
        XCTAssertEqual(slots[0]?.tile, Tile(title: "에어컨", symbol: "fan.fill", colorIndex: 3), line: line)
        XCTAssertEqual(slots[0]?.visible, true, line: line)
        let presets = try presetFolder(in: board, page: first, index: 0, climate: "climate.example",
                                       controlLocked: true, line: line)
        let preset = HAPreset(entityID: "scene.example", title: "냉방", visible: true, controlLocked: true)
        try assertPresets([14: preset], in: presets, of: board, climate: "climate.example", line: line)
        XCTAssertEqual(Set(board.folderIDs), [child, presets], line: line)

        XCTAssertEqual(slots[1]?.tile.title, "음소거", line: line)
        XCTAssertEqual(slots[1]?.discord, DiscordBinding(.mute, muteWhileLocked: true), line: line)
        XCTAssertEqual(slots[2]?.obs, .launch, line: line)
        XCTAssertEqual(slots[2]?.visible, false, line: line)
        XCTAssertEqual(slots[3]?.child, child, line: line)
        XCTAssertEqual(slots[3]?.visible, false, line: line)
        XCTAssertEqual(board.slots(child).map { $0?.kind }, [.back] + Array(repeating: nil, count: 14), line: line)
        XCTAssertEqual(board.destination(from: first, index: 13, locked: false), second, line: line)
        XCTAssertEqual(board.destination(from: child, index: 0, locked: false, path: [first]), first, line: line)
        XCTAssertEqual(board.slots(second), Array(repeating: nil, count: 15), line: line)
    }

    // MARK: - Migration

    func testV2UpgradesOnceWithExactPrivateBackupAndNoDowngrade() throws {
        let original = Data(BoardFixtures.v2.utf8)
        try original.write(to: url)
        let loaded = try store.load()
        try assertFixtureContents(loaded)
        XCTAssertEqual(try storedVersion(), 6)

        let backup = try XCTUnwrap(backups().first)
        XCTAssertTrue(backup.lastPathComponent.hasPrefix("board.json.v2-"))
        XCTAssertEqual(try Data(contentsOf: backup), original)
        for file in [backup, url] {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        }

        // Starting again changes nothing.
        let upgraded = try Data(contentsOf: url)
        for _ in 0..<3 { XCTAssertEqual(try store.load(), loaded) }
        XCTAssertEqual(try Data(contentsOf: url), upgraded)

        // A board that v2 could express still stays v6.
        try store.save(board(), replacing: loaded)
        XCTAssertEqual(try storedVersion(), 6)
        XCTAssertEqual(try store.load(), try board())
        XCTAssertEqual(try names(), ["board.json", backup.lastPathComponent], "Staging files must be removed")
    }

    func testV3KeepsBothReplayKeysAsIndependentBuffers() throws {
        let original = Data(BoardFixtures.v3.utf8)
        try original.write(to: url)
        var loaded = try store.load()
        try assertFixtureContents(loaded)
        let page = loaded.pages[0]
        let slots = loaded.slots(page)
        XCTAssertEqual(slots[7...9].map { $0?.obs }, [.buffer, .buffer, .record])
        XCTAssertEqual(slots[7...9].map { $0?.tile.title }, ["버퍼", "리플레이 저장", "녹화"])
        XCTAssertEqual(slots[7...9].map { $0?.visible }, [true, false, false])
        XCTAssertEqual(slots[8]?.tile.symbol, "square.and.arrow.down.fill")
        XCTAssertEqual(slots[8]?.tile.colorIndex, 4)

        XCTAssertEqual(try storedVersion(), 6)
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("saveReplay"))
        XCTAssertEqual(try backups().map { try Data(contentsOf: $0) }, [original])

        let before = loaded
        try loaded.set(nil, at: 8, on: page)
        try store.save(loaded, replacing: before)
        XCTAssertEqual(try store.load().slots(page)[7], slots[7])
        XCTAssertNil(try store.load().slots(page)[8])
    }

    func testV4TurnsPresetsAndFoldersIntoSharedFolders() throws {
        let original = Data(BoardFixtures.v4.utf8)
        try original.write(to: url)
        let loaded = try store.load()
        let page = try XCTUnwrap(UUID(uuidString: BoardFixtures.first))
        let child = try XCTUnwrap(UUID(uuidString: BoardFixtures.child))
        XCTAssertEqual(loaded.pages, [page])
        XCTAssertFalse(loaded.usesCommonTiming)

        // The ordinary folder keeps its ID, its link and its contents.
        let slots = loaded.slots(page)
        XCTAssertEqual(slots[3]?.kind, .folder)
        XCTAssertEqual(slots[3]?.tile.title, "침실")
        XCTAssertEqual(slots[3]?.child, child)
        XCTAssertEqual(slots[3]?.visible, true)
        XCTAssertNil(loaded.climateSource(child))
        XCTAssertEqual(loaded.slots(child)[4]?.ha?.entityID, "light.bedroom")
        XCTAssertNil(loaded.slots(child)[4]?.longAction)
        XCTAssertEqual(slots[7]?.obs, .buffer)
        XCTAssertNil(slots[7]?.longAction)
        XCTAssertEqual(slots[7]?.suppressDefaultLong, false)

        // Moved presets keep their positions and permissions, and empty slots stay empty.
        let main = try presetFolder(in: loaded, page: page, index: 0, climate: "climate.example", controlLocked: true)
        try assertPresets([
            14: HAPreset(entityID: "scene.example", title: "냉방", visible: true, controlLocked: true),
            9: HAPreset(entityID: "script.example", title: "제습", visible: true, controlLocked: false),
        ], in: main, of: loaded, climate: "climate.example")
        let nested = try presetFolder(in: loaded, page: child, index: 5, climate: "climate.bedroom", controlLocked: false)
        try assertPresets([8: HAPreset(entityID: "scene.sleep", title: "취침")],
                          in: nested, of: loaded, climate: "climate.bedroom")
        XCTAssertEqual(Set(loaded.folderIDs), [child, main, nested])

        for locked in [false, true] {
            XCTAssertEqual(loaded.destination(from: page, index: 0, locked: locked, longPress: true), main)
            XCTAssertNil(loaded.destination(from: page, index: 0, locked: locked))
        }
        XCTAssertEqual(loaded.destination(from: child, index: 5, locked: false, longPress: true, path: [page]), nested)
        XCTAssertNil(loaded.destination(from: child, index: 5, locked: true, longPress: true, path: [page]))

        // New folder IDs are stored once and never change again.
        XCTAssertEqual(try storedVersion(), 6)
        let upgraded = try Data(contentsOf: url)
        XCTAssertEqual(try store.load(), loaded)
        XCTAssertEqual(try Data(contentsOf: url), upgraded)
        try store.save(loaded, replacing: loaded)
        XCTAssertEqual(try store.load().folderIDs, loaded.folderIDs)
        let backup = try XCTUnwrap(backups().first)
        XCTAssertTrue(backup.lastPathComponent.hasPrefix("board.json.v4-"))
        XCTAssertEqual(try Data(contentsOf: backup), original)
        XCTAssertEqual(try names(), ["board.json", backup.lastPathComponent])
    }

    /// Pages full of climate keys with six presets each, in the shape v4 wrote.
    private func climateHeavyV4(pages: Int) throws -> Data {
        let presets = (0..<6).map {
            ["entityID": "scene.preset_\($0)", "title": "Preset \($0)", "visible": true, "controlLocked": true]
                as [String: Any]
        }
        let binding: [String: Any] = [
            "serverID": BoardFixtures.server, "entityID": "climate.example", "controlLocked": true, "presets": presets,
        ]
        let key: [String: Any] = [
            "tile": ["title": "AC", "symbol": "fan.fill", "colorIndex": 3] as [String: Any],
            "kind": "regular", "visible": true, "action": ["ha": ["_0": binding]],
        ]
        let ids = (0..<pages).map { _ in UUID().uuidString }
        let slots = [[String: Any]](repeating: key, count: 15)
        let board: [String: Any] = [
            "pages": ids, "normalStart": ids[0], "lockedStart": ids[0],
            "panels": ids.map { ["id": $0, "slots": slots] as [String: Any] },
        ]
        return try JSONSerialization.data(withJSONObject: ["version": 4, "board": board] as [String: Any])
    }

    private func padded(_ data: Data, to size: Int) -> Data {
        data + Data(repeating: 0x20, count: size - data.count)
    }

    func testV4BoardMayOutgrowTheOldSizeLimit() throws {
        let limit = 512 * 1024
        let original = try climateHeavyV4(pages: 24)
        XCTAssertLessThan(original.count, limit)
        try original.write(to: url)
        var loaded = try store.load()
        XCTAssertGreaterThan(try Data(contentsOf: url).count, limit)
        XCTAssertEqual(try storedVersion(), 6)
        XCTAssertEqual(loaded.folderIDs.count, 24 * 15)
        XCTAssertEqual(try backups().map { try Data(contentsOf: $0) }, [original])

        let page = loaded.normalStart
        let presets = try presetFolder(in: loaded, page: page, index: 14, climate: "climate.example", controlLocked: true)
        let expected = [1, 2, 3, 6, 7, 8].enumerated().map { slot, cell in
            (cell, HAPreset(entityID: "scene.preset_\(slot)", title: "Preset \(slot)", visible: true, controlLocked: true))
        }
        try assertPresets(Dictionary(uniqueKeysWithValues: expected), in: presets, of: loaded, climate: "climate.example")

        // The large file can be reloaded, edited and replaced like any other.
        XCTAssertEqual(try store.load(), loaded)
        let before = loaded
        try loaded.set(nil, at: 0, on: page)
        try store.save(loaded, replacing: before)
        XCTAssertGreaterThan(try Data(contentsOf: url).count, limit)
        XCTAssertEqual(try store.load(), loaded)
        XCTAssertEqual(try names().count, 2)
    }

    func testSizeLimitsDependOnTheVersion() throws {
        let oldLimit = 512 * 1024, v5Limit = 8 * 1024 * 1024, limit = 16 * 1024 * 1024
        try store.save(board())
        let v6 = try Data(contentsOf: url)
        for size in [oldLimit + 1, v5Limit + 1, limit] {
            try padded(v6, to: size).write(to: url)
            XCTAssertEqual(try store.load(), try board(), "\(size)")
        }

        let v5 = Data(BoardFixtures.v5.utf8), v4 = Data(BoardFixtures.v4.utf8)
        let oversized = [
            ("v6", padded(v6, to: limit + 1)),
            ("v5", padded(v5, to: v5Limit + 1)),
            ("v4", padded(v4, to: oldLimit + 1)),
            ("damaged", padded(Data("{".utf8), to: oldLimit + 1)),
        ]
        for (name, data) in oversized {
            try data.write(to: url)
            assertFailure("tooLarge", "read", name)
            XCTAssertThrowsError(try store.save(board()), name)
            XCTAssertEqual(try Data(contentsOf: url), data, name)
            XCTAssertEqual(try names(), ["board.json"], name)
        }

        for largest in [padded(v5, to: v5Limit), padded(v4, to: oldLimit)] {
            try largest.write(to: url)
            XCTAssertNoThrow(try store.load())
            XCTAssertEqual(try storedVersion(), 6)
            XCTAssertTrue(try backups().contains { try Data(contentsOf: $0) == largest })
        }
        try FileManager.default.removeItem(at: url)
        try padded(Data(BoardFixtures.v1.utf8), to: oldLimit + 1).write(to: layoutURL)
        assertFailure("tooLarge", "read", "v1")
    }

    func testCurrentFileIsNotRewritten() throws {
        try store.save(board())
        let formatted = try JSONSerialization.data(
            withJSONObject: object(Data(contentsOf: url)), options: [.prettyPrinted, .sortedKeys]
        )
        try formatted.write(to: url)
        XCTAssertEqual(try store.load(), try board())
        XCTAssertEqual(try Data(contentsOf: url), formatted)
        XCTAssertEqual(try names(), ["board.json"])
    }

    func testCommonTimingStartsOnAndRoundTrips() throws {
        var board = try board()
        XCTAssertTrue(board.usesCommonTiming)
        XCTAssertTrue(try store.load().usesCommonTiming)
        for value in [false, true] {
            board.usesCommonTiming = value
            XCTAssertEqual(try board.validated().usesCommonTiming, value)
            try store.save(board)
            XCTAssertEqual(try store.load(), board)
            XCTAssertEqual(try store.load().usesCommonTiming, value)
        }
    }

    func testEntryRoundTripsEveryNewActionAndDefaultsMissingFields() throws {
        let preset = ClimatePreset(serverID: UUID(), climateID: "climate.example",
                                   item: HAPreset(entityID: "scene.example", title: "냉방", visible: true))
        var entry = Entry(tile: Tile(title: "키", symbol: "star", colorIndex: 0))
        for action in [KeyAction.folder(UUID()), .preset(preset), .previousPage, .nextPage] {
            entry.action = action
            entry.longAction = .obs(.launch)
            entry.suppressDefaultLong = true
            XCTAssertEqual(try JSONDecoder().decode(Entry.self, from: JSONEncoder().encode(entry)), entry)
        }
        let old = #"{"tile":{"title":"키","symbol":"star","colorIndex":0},"kind":"regular","visible":false}"#
        XCTAssertEqual(try JSONDecoder().decode(Entry.self, from: Data(old.utf8)), Entry(tile: entry.tile))
    }

    func testV1ImportsOnlyNormalKeysWithoutPermissions() throws {
        let original = Data(BoardFixtures.v1.utf8)
        try original.write(to: layoutURL)
        let loaded = try store.load()
        let slots = loaded.slots(loaded.normalStart)
        XCTAssertEqual(slots[0], Entry(tile: Tile(title: "음소거", symbol: "mic.slash.fill", colorIndex: 0)))
        XCTAssertEqual(slots[14], Entry(tile: Tile(title: "조명", symbol: "lightbulb.fill", colorIndex: 5)))
        XCTAssertEqual(slots.compactMap { $0 }.count, 2)
        XCTAssertTrue(loaded.usesCommonTiming, "v1 keys have no actions whose timing could change")
        XCTAssertEqual(loaded.slots(loaded.lockedStart, locked: true), Array(repeating: nil, count: 15))
        XCTAssertNil(loaded.activeLockedStart)
        XCTAssertEqual(loaded.lockedPages, [])

        XCTAssertEqual(try storedVersion(), 6)
        XCTAssertEqual(try Data(contentsOf: layoutURL), original)
        XCTAssertEqual(try backups().map { try Data(contentsOf: $0) }, [original])

        // From now on the old file is ignored, even if it changes or the board breaks.
        try LayoutStore(url: layoutURL).save(.sample)
        XCTAssertEqual(try store.load(), loaded)
        let damaged = Data("{".utf8)
        try damaged.write(to: url)
        assertFailure("damaged", "decode")
        XCTAssertEqual(try Data(contentsOf: url), damaged)
    }

    func testEveryActionRoundTripsWithoutTheRetiredName() throws {
        for value in OBSAction.allCases {
            let saved = try board(action: value)
            try store.save(saved)
            XCTAssertEqual(try store.load(), saved)
            XCTAssertEqual(action(try store.load()), value)
            XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("saveReplay"))
        }
        XCTAssertEqual(try names(), ["board.json"])
    }

    func testLegacyFalseAndNullFieldsAreAccepted() throws {
        try edit(BoardFixtures.v2, slot: 2) {
            $0.merge(["launchOBS": false, "ha": NSNull(), "discord": NSNull(), "child": NSNull()]) { $1 }
        }.write(to: url)
        let loaded = try store.load()
        let entry = try XCTUnwrap(loaded.slots(loaded.pages[0])[2])
        XCTAssertEqual(entry.tile.title, "OBS")
        XCTAssertNil(entry.action)
    }

    func testMissingFilesUseTheSampleAndFirstSaveWritesOnlyV6() throws {
        let start = try store.load()
        XCTAssertEqual(start, Board(first: Layout.sample.tiles(.normal)))
        assertConflict { try store.save(board("Edited"), replacing: board("Other")) }
        XCTAssertEqual(try names(), [])

        try store.save(board("Edited"), replacing: start)
        XCTAssertEqual(try storedVersion(), 6)
        XCTAssertEqual(try store.load(), try board("Edited"))
        XCTAssertEqual(try names(), ["board.json"])
    }

    func testConcurrentLoadsMigrateOnce() throws {
        try Data(BoardFixtures.v3.utf8).write(to: url)
        let store = self.store
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            do { _ = try store.load() } catch { XCTFail("load() threw: \(error)") }
        }
        XCTAssertEqual(try storedVersion(), 6)
        XCTAssertEqual(try backups().count, 1)
        XCTAssertEqual(try names().count, 2)
    }

    // MARK: - Rejection

    func testInvalidBoardsAreReportedAndNeverOverwritten() throws {
        struct Case {
            let name: String, data: Data, code: String, stage: String
            var version: Int?, location: String?
        }
        let v2 = BoardFixtures.v2, v3 = BoardFixtures.v3, slot = "panels[0].slots[0]"
        let cases = [
            Case(name: "corrupt", data: Data("{".utf8), code: "damaged", stage: "decode"),
            Case(name: "no version", data: try editRoot(v3) { $0["version"] = nil }, code: "damaged", stage: "decode"),
            Case(name: "future version", data: try editRoot(v3) { $0["version"] = 7 },
                 code: "unsupportedVersion", stage: "decode", version: 7),
            Case(name: "v1 as board", data: Data(BoardFixtures.v1.utf8),
                 code: "unsupportedVersion", stage: "decode", version: 1),
            Case(name: "unknown root field", data: try editRoot(v2) { $0["extra"] = 1 },
                 code: "unknownField", stage: "decode", version: 2),
            Case(name: "unknown v2 field", data: try edit(v2) { $0["extra"] = "x" },
                 code: "unknownField", stage: "decode", version: 2, location: slot),
            Case(name: "unknown v2 false field", data: try edit(v2) { $0["extra"] = false },
                 code: "unknownField", stage: "decode", version: 2, location: slot),
            Case(name: "unknown v2 null field", data: try edit(v2) { $0["extra"] = NSNull() },
                 code: "unknownField", stage: "decode", version: 2, location: slot),
            Case(name: "unknown v3 field", data: try edit(v3) { $0["extra"] = "x" },
                 code: "unknownField", stage: "decode", version: 3, location: slot),
            Case(name: "unknown v4 field", data: try editRoot(BoardFixtures.v4) { $0["extra"] = 1 },
                 code: "unknownField", stage: "decode", version: 4),
            Case(name: "v2 field in v3", data: try edit(v3) { $0["launchOBS"] = true },
                 code: "unknownField", stage: "decode", version: 3, location: slot),
            Case(name: "v3 field in v2", data: try edit(v2, slot: 2) { $0["action"] = ["obs": ["_0": "record"]] },
                 code: "unknownField", stage: "decode", version: 2, location: "panels[0].slots[2]"),
            Case(name: "number as v2 flag", data: try edit(v2, slot: 2) { $0["launchOBS"] = 1 },
                 code: "damaged", stage: "decode", version: 2, location: "panels[0].slots[2]"),
            Case(name: "two v2 actions", data: try edit(v2) { $0["launchOBS"] = true },
                 code: "invalidContent", stage: "validate", version: 2, location: slot),
            Case(name: "wrong type", data: try edit(v3) { $0["visible"] = "yes" },
                 code: "damaged", stage: "decode", version: 3, location: slot),
            Case(name: "hidden key with locked control", data: try edit(v3) { $0["visible"] = false },
                 code: "invalidContent", stage: "validate", version: 3, location: slot),
            Case(name: "missing folder", data: try edit(v3, slot: 3) { $0["child"] = BoardFixtures.server },
                 code: "invalidContent", stage: "validate", version: 3, location: "panels[0].slots[3]"),
            Case(name: "retired action in v4", data: try editRoot(v3) { $0["version"] = 4 },
                 code: "damaged", stage: "decode", version: 4, location: "panels[0].slots[8]"),
            Case(name: "unknown field beside the retired action",
                 data: try edit(v3, slot: 8) { $0["action"] = ["obs": ["_0": "saveReplay", "extra": "x"]] },
                 code: "unknownField", stage: "decode", version: 3, location: "panels[0].slots[8]"),
            Case(name: "oversized", data: Data(v3.utf8) + Data(repeating: 0x20, count: 512 * 1024),
                 code: "tooLarge", stage: "read"),
        ]
        // A usable v1 file must not serve as a fallback for any of these.
        let layout = Data(BoardFixtures.v1.utf8)
        try layout.write(to: layoutURL)
        for item in cases {
            try item.data.write(to: url)
            assertFailure(item.code, item.stage, version: item.version, location: item.location, item.name)
            XCTAssertThrowsError(try store.save(board()), item.name)
            XCTAssertThrowsError(try store.save(board(), replacing: board()), item.name)
            XCTAssertEqual(try Data(contentsOf: url), item.data, item.name)
            XCTAssertEqual(try Data(contentsOf: layoutURL), layout, item.name)
            XCTAssertEqual(try names(), ["board.json", "layout.json"], item.name)
        }
    }

    func testOldFilesCannotUseLaterFieldsOrActions() throws {
        let slot = "panels[0].slots[0]"
        for (version, fixture) in [(2, BoardFixtures.v2), (3, BoardFixtures.v3), (4, BoardFixtures.v4)] {
            var cases: [(name: String, data: Data, location: String?)] = [
                ("board", try editBoard(fixture) { $0["folders"] = [Any]() }, nil),
                ("timing on", try editBoard(fixture) { $0["usesCommonTiming"] = true }, nil),
                ("timing off", try editBoard(fixture) { $0["usesCommonTiming"] = false }, nil),
                ("panel name", try editPanel(fixture) { $0["name"] = "폴더" }, "panels[0]"),
                ("panel climate", try editPanel(fixture) { $0["climate"] = NSNull() }, "panels[0]"),
                ("longAction", try edit(fixture) { $0["longAction"] = ["obs": ["_0": "launch"]] }, slot),
                ("suppressDefaultLong", try edit(fixture) { $0["suppressDefaultLong"] = false }, slot),
                ("page settings", try editBoard(fixture) { $0["pageSettings"] = [String: Any]() }, nil),
                ("null page settings", try editBoard(fixture) { $0["pageSettings"] = NSNull() }, nil),
                ("importIssue", try edit(fixture) { $0["importIssue"] = "unsupported" }, slot),
                ("null importIssue", try edit(fixture) { $0["importIssue"] = NSNull() }, slot),
            ]
            let actions: [[String: Any]] = [
                ["folder": ["_0": BoardFixtures.child]], ["nextPage": [String: Any]()], ["previousPage": [String: Any]()],
            ]
            for action in actions {
                cases.append(("action", try edit(fixture) { $0["action"] = action }, slot))
            }
            for item in cases {
                try item.data.write(to: url)
                assertFailure("unknownField", "decode", version: version, location: item.location,
                              "v\(version) \(item.name)")
                XCTAssertEqual(try Data(contentsOf: url), item.data)
                XCTAssertEqual(try names(), ["board.json"])
            }
        }
    }

    func testCurrentAndV5FilesAreCheckedStrictly() throws {
        try store.save(board(action: .launch))
        let v6 = try String(contentsOf: url, encoding: .utf8)
        for (version, file) in [(6, v6), (5, BoardFixtures.v5)] {
            let cases: [(name: String, data: Data, code: String)] = [
                ("entry", try edit(file) { $0["extra"] = 1 }, "unknownField"),
                ("action", try edit(file) { $0["action"] = ["nextPage": ["extra": 1]] }, "unknownField"),
                ("longAction",
                 try edit(file) { $0["longAction"] = ["obs": ["_0": "launch", "extra": 1] as [String: Any]] },
                 "unknownField"),
                ("retired action", try edit(file) { $0["action"] = ["obs": ["_0": "saveReplay"]] }, "damaged"),
                ("wrong type", try edit(file) { $0["suppressDefaultLong"] = "yes" }, "damaged"),
            ]
            for item in cases {
                let name = "v\(version) \(item.name)"
                try item.data.write(to: url)
                assertFailure(item.code, "decode", version: version, location: "panels[0].slots[0]", name)
                XCTAssertEqual(try Data(contentsOf: url), item.data, name)
                XCTAssertEqual(try names(), ["board.json"], name)
            }
        }
    }

    func testCurrentAndV5FilesRequireCommonTiming() throws {
        try store.save(board())
        let v6 = try String(contentsOf: url, encoding: .utf8)
        let values: [Any?] = [nil, NSNull(), "yes"]
        for (version, file) in [(6, v6), (5, BoardFixtures.v5)] {
            for value in values {
                let data = try editBoard(file) { $0["usesCommonTiming"] = value }
                try data.write(to: url)
                assertFailure("damaged", "decode", version: version, "v\(version) \(String(describing: value))")
                XCTAssertEqual(try Data(contentsOf: url), data)
                XCTAssertEqual(try names(), ["board.json"])
            }
        }
    }

    func testInvalidLayoutsAreReportedAndNeverReplacedByTheSample() throws {
        let v1 = BoardFixtures.v1
        let unknown = v1.replacingOccurrences(of: #""title" : "조명""#, with: #""title" : "조명", "extra" : 1"#)
        let untitled = v1.replacingOccurrences(of: "조명", with: "  ")
        let cases: [(data: Data, code: String, stage: String, version: Int?, location: String?)] = [
            (Data(), "damaged", "decode", nil, nil),
            (try editRoot(v1) { $0["version"] = 2 }, "unsupportedVersion", "decode", 2, nil),
            (Data(unknown.utf8), "unknownField", "decode", 1, "normal[14]"),
            (Data(untitled.utf8), "invalidContent", "validate", 1, nil),
        ]
        for item in cases {
            try item.data.write(to: layoutURL)
            assertFailure(item.code, item.stage, version: item.version, location: item.location)
            XCTAssertThrowsError(try store.save(board()))
            XCTAssertEqual(try Data(contentsOf: layoutURL), item.data)
            XCTAssertEqual(try names(), ["layout.json"])
        }
    }

    func testFutureVersionIsReportedBeforeDecodingItsContents() throws {
        try Data(#"{"version":7,"board":"new format"}"#.utf8).write(to: url)
        assertFailure("unsupportedVersion", "decode", version: 7)
    }

    func testUnusableLocationIsReported() throws {
        assertFailure("invalidLocation", "read", store: BoardStore(url: layoutURL))
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/board.json"))
        assertFailure("invalidLocation", "read", store: BoardStore(url: remote))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        assertFailure("notRegularFile", "read")
    }

    func testFailuresNeverRevealContentsOrPaths() throws {
        let secret = "비밀이름"
        let invalid = [
            try edit(BoardFixtures.v3) { $0[secret] = secret },
            try edit(BoardFixtures.v3) { $0["kind"] = secret },
            try edit(BoardFixtures.v3) {
                $0["tile"] = ["title": secret, "symbol": secret, "colorIndex": 0] as [String: Any]
            },
            try edit(BoardFixtures.v2) { $0["ha"] = [secret: secret] },
        ]
        for data in invalid {
            try data.write(to: url)
            XCTAssertThrowsError(try store.load()) { error in
                XCTAssertTrue(error is BoardMigrationFailure)
                let text = String(reflecting: error)
                XCTAssertFalse(text.contains(secret), text)
                XCTAssertFalse(text.contains(folder.lastPathComponent), text)
                XCTAssertFalse(text.contains("climate.example"), text)
            }
        }
    }

    func testSymbolicLinksAreRejected() throws {
        let target = folder.appending(path: "target.json")
        for (link, fixture) in [(url, BoardFixtures.v3), (layoutURL, BoardFixtures.v1)] {
            try Data(fixture.utf8).write(to: target)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            let before = try names()
            assertFailure("notRegularFile", "read")
            XCTAssertThrowsError(try store.save(board("B")))
            XCTAssertEqual(try Data(contentsOf: target), Data(fixture.utf8))

            // A dangling link is not a missing file either.
            try FileManager.default.removeItem(at: target)
            assertFailure("notRegularFile", "read")
            try Data(fixture.utf8).write(to: target)
            XCTAssertEqual(try names(), before)
            try FileManager.default.removeItem(at: link)
        }
    }

    // MARK: - Conflicts and interruptions

    func testStaleSaveIsRejected() throws {
        let first = try board("A"), second = try board("B")
        try store.save(first)
        try store.save(second, replacing: first)
        let data = try Data(contentsOf: url)
        assertConflict { try store.save(board(action: .buffer), replacing: first) }
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertEqual(try names(), ["board.json"])
    }

    func testSaveNeverConvertsOldFiles() throws {
        for (file, fixture) in [(url, BoardFixtures.v2), (url, BoardFixtures.v3), (url, BoardFixtures.v4),
                                (url, BoardFixtures.v5), (layoutURL, BoardFixtures.v1)] {
            let data = Data(fixture.utf8)
            try data.write(to: file)
            assertConflict { try store.save(board()) }
            assertConflict { try store.save(board(), replacing: Board(first: Layout.sample.tiles(.normal))) }
            XCTAssertEqual(try Data(contentsOf: file), data)
            XCTAssertEqual(try names(), [file.lastPathComponent])
            try FileManager.default.removeItem(at: file)
        }
    }

    func testChangeDuringMigrationIsKept() throws {
        let newer = try edit(BoardFixtures.v3) {
            $0["tile"] = ["title": "새 이름", "symbol": "star", "colorIndex": 1] as [String: Any]
        }
        for (file, fixture, version) in [(url, BoardFixtures.v2, 2), (url, BoardFixtures.v5, 5),
                                         (layoutURL, BoardFixtures.v1, 1)] {
            try Data(fixture.utf8).write(to: file)
            let target = url
            let racing = BoardStore(url: url) { try newer.write(to: target) }
            assertFailure("conflict", "commit", version: version, backup: true, store: racing)
            XCTAssertEqual(try Data(contentsOf: url), newer)
            XCTAssertEqual(try names().filter { $0.hasSuffix(".tmp") }, [])

            let loaded = try store.load()
            XCTAssertEqual(loaded.slots(loaded.pages[0])[0]?.tile.title, "새 이름")
            try FileManager.default.removeItem(at: url)
        }
    }

    func testLinkPlantedDuringMigrationIsNotReplaced() throws {
        try Data(BoardFixtures.v3.utf8).write(to: url)
        let link = url, target = folder.appending(path: "target.json")
        let racing = BoardStore(url: url) {
            try FileManager.default.moveItem(at: link, to: target)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        }
        assertFailure("notRegularFile", "commit", version: 3, backup: true, store: racing)
        XCTAssertEqual(try Data(contentsOf: target), Data(BoardFixtures.v3.utf8))
        XCTAssertNoThrow(try FileManager.default.destinationOfSymbolicLink(atPath: url.path(percentEncoded: false)))
    }

    func testChangeDuringSaveIsKept() throws {
        let first = try board("A")
        try store.save(first)
        let target = url, newer = Data(BoardFixtures.v3.utf8)
        let racing = BoardStore(url: url) { try newer.write(to: target) }
        assertConflict { try racing.save(board("B"), replacing: first) }
        XCTAssertEqual(try Data(contentsOf: url), newer)
        XCTAssertEqual(try names(), ["board.json"])
    }

    func testInterruptedMigrationCanBeRetriedWithTheSameBackup() throws {
        let original = Data(BoardFixtures.v2.utf8)
        try original.write(to: url)
        let failing = BoardStore(url: url) { throw Interruption() }
        for _ in 0..<2 {
            assertFailure("ioFailed", "commit", version: 2, backup: true, store: failing)
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
        let backup = try XCTUnwrap(backups().first)
        XCTAssertEqual(try names(), ["board.json", backup.lastPathComponent])

        // A backup that no longer matches is neither trusted nor replaced.
        let other = Data("other".utf8)
        try other.write(to: backup)
        assertFailure("unverified", "backup", version: 2)
        XCTAssertEqual(try Data(contentsOf: backup), other)
        XCTAssertEqual(try Data(contentsOf: url), original)

        try original.write(to: backup)
        try assertFixtureContents(store.load())
        XCTAssertEqual(try backups(), [backup])
    }

    /// Leaves an unconverted v2 board with its backup, as an interrupted migration does.
    private func interruptedBackup() throws -> (original: Data, backup: URL) {
        let original = Data(BoardFixtures.v2.utf8)
        try original.write(to: url)
        let failing = BoardStore(url: url) { throw Interruption() }
        assertFailure("ioFailed", "commit", version: 2, backup: true, store: failing)
        return (original, try XCTUnwrap(backups().first))
    }

    private func permissions(_ file: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.posixPermissions] as? Int
    }

    private func setPermissions(_ mode: Int, _ file: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path(percentEncoded: false))
    }

    func testMismatchedBackupKeepsItsPermissionsAndMatchingOneBecomesPrivate() throws {
        let (original, backup) = try interruptedBackup()
        let other = Data("other".utf8)
        try other.write(to: backup)
        try setPermissions(0o644, backup)
        assertFailure("unverified", "backup", version: 2)
        XCTAssertEqual(try Data(contentsOf: backup), other)
        XCTAssertEqual(try permissions(backup), 0o644)
        XCTAssertEqual(try Data(contentsOf: url), original)

        try original.write(to: backup)
        try setPermissions(0o644, backup)
        try assertFixtureContents(store.load())
        XCTAssertEqual(try backups(), [backup])
        XCTAssertEqual(try Data(contentsOf: backup), original)
        XCTAssertEqual(try permissions(backup), 0o600)
    }

    func testHardLinkedBackupIsRejectedUnchanged() throws {
        let (original, backup) = try interruptedBackup()
        let linked = folder.appending(path: "linked.json")
        try FileManager.default.linkItem(at: backup, to: linked)
        for contents in [Data("other".utf8), original] {
            try contents.write(to: linked)
            try setPermissions(0o644, linked)
            assertFailure("unverified", "backup", version: 2)
            for file in [backup, linked] {
                XCTAssertEqual(try Data(contentsOf: file), contents)
                XCTAssertEqual(try permissions(file), 0o644)
            }
            XCTAssertEqual(try Data(contentsOf: url), original)
        }

        try FileManager.default.removeItem(at: linked)
        try assertFixtureContents(store.load())
        XCTAssertEqual(try permissions(backup), 0o600)
    }

    func testBackupThatIsNotARegularFileIsRejected() throws {
        let (original, backup) = try interruptedBackup()
        let target = folder.appending(path: "target.json")
        try FileManager.default.moveItem(at: backup, to: target)
        try setPermissions(0o644, target)
        try FileManager.default.createSymbolicLink(at: backup, withDestinationURL: target)
        assertFailure("notRegularFile", "backup", version: 2)
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(try permissions(target), 0o644)

        // Opening a pipe without a writer must not block.
        try FileManager.default.removeItem(at: backup)
        XCTAssertEqual(mkfifo(backup.path(percentEncoded: false), 0o644), 0)
        try setPermissions(0o644, backup)
        assertFailure("notRegularFile", "backup", version: 2)
        XCTAssertEqual(try permissions(backup), 0o644)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testBackupChangedBeforeCommitKeepsTheOriginal() throws {
        let (original, backup) = try interruptedBackup()
        let other = Data("other".utf8)
        let changing = BoardStore(url: url) { try other.write(to: backup) }
        assertFailure("unverified", "backup", version: 2, store: changing)
        XCTAssertEqual(try Data(contentsOf: backup), other)
        XCTAssertEqual(try Data(contentsOf: url), original)

        try original.write(to: backup)
        let removing = BoardStore(url: url) { try FileManager.default.removeItem(at: backup) }
        assertFailure("unverified", "backup", version: 2, store: removing)
        XCTAssertEqual(try names(), ["board.json"])
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testFolderLockedByAnotherProcessIsAConflict() throws {
        let original = Data(BoardFixtures.v3.utf8)
        try original.write(to: url)
        let descriptor = open(folder.path(percentEncoded: false), O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        assertFailure("conflict", "lock", version: 3)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try names(), ["board.json"])
        close(descriptor)
        XCTAssertNoThrow(try store.load())
    }
}

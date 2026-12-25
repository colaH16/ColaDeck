import XCTest
import Foundation
@testable import DeckCore

/// AC-022: older boards become v4 once, on load, with an exact backup and no downgrade.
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

    /// Changes one key on the first panel of a fixture.
    private func edit(
        _ fixture: String, slot: Int = 0, _ change: (inout [String: Any]) -> Void
    ) throws -> Data {
        var root = try object(Data(fixture.utf8))
        var board = try XCTUnwrap(root["board"] as? [String: Any])
        var panels = try XCTUnwrap(board["panels"] as? [[String: Any]])
        var slots = try XCTUnwrap(panels[0]["slots"] as? [Any])
        var entry = try XCTUnwrap(slots[slot] as? [String: Any])
        change(&entry)
        slots[slot] = entry
        panels[0]["slots"] = slots
        board["panels"] = panels
        root["board"] = board
        return try JSONSerialization.data(withJSONObject: root)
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
        let server = try XCTUnwrap(UUID(uuidString: BoardFixtures.server))
        XCTAssertEqual(board.pages, [first, second], line: line)
        XCTAssertEqual(board.normalStart, second, line: line)
        XCTAssertEqual(board.lockedStart, first, line: line)

        let slots = board.slots(first)
        XCTAssertEqual(slots[0]?.tile, Tile(title: "에어컨", symbol: "fan.fill", colorIndex: 3), line: line)
        XCTAssertEqual(slots[0]?.visible, true, line: line)
        let ha = try XCTUnwrap(slots[0]?.ha)
        XCTAssertEqual(ha.serverID, server, line: line)
        XCTAssertEqual(ha.entityID, "climate.example", line: line)
        XCTAssertTrue(ha.controlLocked, line: line)
        let preset = HAPreset(entityID: "scene.example", title: "냉방", visible: true, controlLocked: true)
        XCTAssertEqual(ha.presets, [preset, nil, nil, nil, nil, nil], line: line)
        XCTAssertEqual(ha.presetPositions, [14, 2, 3, 6, 7, 8], line: line)

        XCTAssertEqual(slots[1]?.tile.title, "음소거", line: line)
        XCTAssertEqual(slots[1]?.discord, DiscordBinding(.mute, muteWhileLocked: true), line: line)
        XCTAssertEqual(slots[2]?.obs, .launch, line: line)
        XCTAssertEqual(slots[2]?.visible, false, line: line)
        XCTAssertEqual(slots[3]?.child, child, line: line)
        XCTAssertEqual(slots[3]?.visible, false, line: line)
        XCTAssertEqual(board.slots(child).map { $0?.kind }, [.back] + Array(repeating: nil, count: 14), line: line)
        XCTAssertEqual(board.destination(from: first, index: 13, locked: false), second, line: line)
        XCTAssertEqual(board.destination(from: child, index: 0, locked: false), first, line: line)
        XCTAssertEqual(board.slots(second), Array(repeating: nil, count: 15), line: line)
    }

    // MARK: - Migration

    func testV2UpgradesOnceWithExactPrivateBackupAndNoDowngrade() throws {
        let original = Data(BoardFixtures.v2.utf8)
        try original.write(to: url)
        let loaded = try store.load()
        try assertFixtureContents(loaded)
        XCTAssertEqual(try storedVersion(), 4)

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

        // A board that v2 could express still stays v4.
        try store.save(board(), replacing: loaded)
        XCTAssertEqual(try storedVersion(), 4)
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

        XCTAssertEqual(try storedVersion(), 4)
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("saveReplay"))
        XCTAssertEqual(try backups().map { try Data(contentsOf: $0) }, [original])

        let before = loaded
        try loaded.set(nil, at: 8, on: page)
        try store.save(loaded, replacing: before)
        XCTAssertEqual(try store.load().slots(page)[7], slots[7])
        XCTAssertNil(try store.load().slots(page)[8])
    }

    func testV1ImportsOnlyNormalKeysWithoutPermissions() throws {
        let original = Data(BoardFixtures.v1.utf8)
        try original.write(to: layoutURL)
        let loaded = try store.load()
        let slots = loaded.slots(loaded.normalStart)
        XCTAssertEqual(slots[0], Entry(tile: Tile(title: "음소거", symbol: "mic.slash.fill", colorIndex: 0)))
        XCTAssertEqual(slots[14], Entry(tile: Tile(title: "조명", symbol: "lightbulb.fill", colorIndex: 5)))
        XCTAssertEqual(slots.compactMap { $0 }.count, 2)
        XCTAssertEqual(loaded.slots(loaded.lockedStart, locked: true), Array(repeating: nil, count: 15))

        XCTAssertEqual(try storedVersion(), 4)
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

    func testMissingFilesUseTheSampleAndFirstSaveWritesOnlyV4() throws {
        let start = try store.load()
        XCTAssertEqual(start, Board(first: Layout.sample.tiles(.normal)))
        assertConflict { try store.save(board("Edited"), replacing: board("Other")) }
        XCTAssertEqual(try names(), [])

        try store.save(board("Edited"), replacing: start)
        XCTAssertEqual(try storedVersion(), 4)
        XCTAssertEqual(try store.load(), try board("Edited"))
        XCTAssertEqual(try names(), ["board.json"])
    }

    func testConcurrentLoadsMigrateOnce() throws {
        try Data(BoardFixtures.v3.utf8).write(to: url)
        let store = self.store
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            do { _ = try store.load() } catch { XCTFail("load() threw: \(error)") }
        }
        XCTAssertEqual(try storedVersion(), 4)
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
            Case(name: "future version", data: try editRoot(v3) { $0["version"] = 5 },
                 code: "unsupportedVersion", stage: "decode", version: 5),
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
            Case(name: "unknown v4 field",
                 data: try editRoot(v3.replacingOccurrences(of: "saveReplay", with: "buffer")) {
                     $0["version"] = 4
                     $0["extra"] = 1
                 },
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
        try Data(#"{"version":5,"board":"new format"}"#.utf8).write(to: url)
        assertFailure("unsupportedVersion", "decode", version: 5)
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
        for (file, fixture) in [(url, BoardFixtures.v2), (url, BoardFixtures.v3), (layoutURL, BoardFixtures.v1)] {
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
        for (file, fixture, version) in [(url, BoardFixtures.v2, 2), (layoutURL, BoardFixtures.v1, 1)] {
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

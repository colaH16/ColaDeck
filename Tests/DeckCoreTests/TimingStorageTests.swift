import XCTest
import Foundation
@testable import DeckCore

/// `Board.timing` and `Entry.cancelOverride` were optional additions to v5. Converting a file to v6
/// stores the timing that a missing value stood for.
final class TimingStorageTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory
        .appending(path: "TimingStorageTests-\(UUID().uuidString)")
    private var url: URL { folder.appending(path: "board.json") }
    private var store: BoardStore { BoardStore(url: url) }
    private let slot = "panels[0].slots[0]"

    /// A v5 file as written before the timing settings existed: a climate key whose long press
    /// opens a folder with one preset. Keep it literal.
    private static let oldV5 = #"""
    {"version":5,"board":{
    "pages":["00000000-0000-0000-0000-000000000000"],
    "normalStart":"00000000-0000-0000-0000-000000000000",
    "lockedStart":"00000000-0000-0000-0000-000000000000",
    "usesCommonTiming":true,
    "panels":[
    {"id":"00000000-0000-0000-0000-000000000000","slots":[
    {"tile":{"title":"에어컨","symbol":"fan.fill","colorIndex":3},"kind":"regular","visible":true,"suppressDefaultLong":false,
    "action":{"ha":{"_0":{"serverID":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","entityID":"climate.example","controlLocked":true,
    "presets":[null,null,null,null,null,null]}}},
    "longAction":{"folder":{"_0":"22222222-2222-2222-2222-222222222222"}}},
    null,null,null,null,null,null,null,null,null,null,null,null,null,null]},
    {"id":"22222222-2222-2222-2222-222222222222","name":"에어컨",
    "source":{"serverID":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","entityID":"climate.example","controlLocked":false,
    "presets":[null,null,null,null,null,null]},
    "slots":[
    {"tile":{"title":"뒤로","symbol":"chevron.left","colorIndex":0},"kind":"back","visible":true,"suppressDefaultLong":false},
    {"tile":{"title":"냉방","symbol":"sparkles","colorIndex":2},"kind":"regular","visible":true,"suppressDefaultLong":false,
    "action":{"preset":{"_0":{"serverID":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","climateID":"climate.example",
    "item":{"entityID":"scene.example","title":"냉방","visible":true,"controlLocked":true}}}}},
    null,null,null,null,null,null,null,null,null,null,null,null,null]}]}}
    """#

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: - Helpers

    private func key(_ override: Bool? = nil, title: String = "키") -> Entry {
        var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 0))
        entry.action = .obs(.launch)
        entry.longAction = .nextPage
        entry.cancelOverride = override
        return entry
    }

    private func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted()
    }

    /// The contents of every backup.
    private func backups() throws -> [Data] {
        try names().filter { $0.hasSuffix(".backup") }.map { try Data(contentsOf: folder.appending(path: $0)) }
    }

    private func storedBoard() throws -> [String: Any] {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(root["version"] as? Int, 6)
        return try XCTUnwrap(root["board"] as? [String: Any])
    }

    private func editBoard(_ fixture: String, _ change: (inout [String: Any]) throws -> Void) throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(fixture.utf8)) as? [String: Any])
        var board = try XCTUnwrap(root["board"] as? [String: Any])
        try change(&board)
        root["board"] = board
        return try JSONSerialization.data(withJSONObject: root)
    }

    /// Sets `cancelOverride` on one stored key.
    private func settingOverride(
        _ value: Any, in fixture: String, panel: Int = 0, slot: Int = 0
    ) throws -> Data {
        try editBoard(fixture) { board in
            var panels = try XCTUnwrap(board["panels"] as? [[String: Any]])
            var slots = try XCTUnwrap(panels[panel]["slots"] as? [Any])
            var entry = try XCTUnwrap(slots[slot] as? [String: Any])
            entry["cancelOverride"] = value
            slots[slot] = entry
            panels[panel]["slots"] = slots
            board["panels"] = panels
        }
    }

    private func timing(_ recognition: Any, _ cancellation: Any, _ enabled: Any = true) -> [String: Any] {
        ["recognition": recognition, "cancellation": cancellation, "cancellationEnabled": enabled]
    }

    /// The file must be rejected and stay as it is, even when saving, without a new backup.
    private func assertRejected(
        _ data: Data, _ code: String, _ stage: String, version: Int = 5, location: String? = nil,
        _ name: String, line: UInt = #line
    ) throws {
        try data.write(to: url)
        let files = try names()
        XCTAssertThrowsError(try store.load(), name, line: line) {
            let failure = $0 as? BoardMigrationFailure
            XCTAssertEqual(failure?.code, code, name, line: line)
            XCTAssertEqual(failure?.stage, stage, name, line: line)
            XCTAssertEqual(failure?.sourceVersion, version, name, line: line)
            XCTAssertEqual(failure?.location, location, name, line: line)
        }
        XCTAssertThrowsError(try store.save(Board(first: [])), name, line: line)
        XCTAssertEqual(try Data(contentsOf: url), data, name, line: line)
        XCTAssertEqual(try names(), files, name, line: line)
    }

    // MARK: - Settings

    func testDefaultsAndOverridePrecedence() {
        let settings = LongPressSettings()
        XCTAssertEqual(settings, LongPressSettings(recognition: 30, cancellation: 100, cancellationEnabled: true))
        XCTAssertTrue(settings.isValid)
        XCTAssertEqual(Board(first: []).timing, settings)
        XCTAssertNil(Entry(tile: key().tile).cancelOverride)
        for enabled in [false, true] {
            let settings = LongPressSettings(cancellationEnabled: enabled)
            XCTAssertEqual(settings.allowsCancellation(nil), enabled)
            XCTAssertTrue(settings.allowsCancellation(true))
            XCTAssertFalse(settings.allowsCancellation(false))
        }
    }

    private let validTimes = [
        (10, 50), (10, 300), (20, 50), (30, 100), (49, 50), (70, 200), (149, 150), (150, 151), (150, 300),
    ]
    private let invalidTimes = [
        (9, 200), (151, 300), (10, 49), (20, 49), (70, 301), (50, 50), (70, 70), (71, 70), (150, 150),
        (0, 0), (-70, 200), (Int.max, 200), (70, Int.max), (Int.max, Int.min),
    ]

    func testBoundaries() {
        for enabled in [false, true] {
            for (recognition, cancellation) in validTimes {
                XCTAssertTrue(LongPressSettings(recognition: recognition, cancellation: cancellation,
                                                cancellationEnabled: enabled).isValid, "\(recognition), \(cancellation)")
            }
            for (recognition, cancellation) in invalidTimes {
                XCTAssertFalse(LongPressSettings(recognition: recognition, cancellation: cancellation,
                                                 cancellationEnabled: enabled).isValid, "\(recognition), \(cancellation)")
            }
        }
    }

    // MARK: - Round trips

    func testSettingsAndOverridesRoundTrip() throws {
        var board = Board(first: [])
        let page = board.normalStart
        for (index, value) in [nil, true, false].enumerated() {
            try board.set(key(value), at: index, on: page)
        }
        try store.save(board)
        for common in [true, false] {
            for (recognition, cancellation) in validTimes {
                for enabled in [false, true] {
                    let before = board
                    board.usesCommonTiming = common
                    board.timing = LongPressSettings(recognition: recognition, cancellation: cancellation,
                                                     cancellationEnabled: enabled)
                    try store.save(board, replacing: before)
                    let loaded = try store.load()
                    XCTAssertEqual(loaded, board)
                    XCTAssertEqual(loaded.timing, board.timing)
                    XCTAssertEqual(loaded.usesCommonTiming, common, "Settings never switch the timing by themselves")
                    XCTAssertEqual(loaded.slots(page)[0...2].map { $0?.cancelOverride }, [nil, true, false])
                }
            }
        }
        XCTAssertEqual(try names(), ["board.json"])
    }

    func testChangedSettingsAndOverridesCountAsConflicts() throws {
        var board = Board(first: [])
        try board.set(key(), at: 0, on: board.normalStart)
        var timed = board, overridden = board
        timed.timing.recognition = 71
        try overridden.set(key(false), at: 0, on: board.normalStart)
        for changed in [timed, overridden] {
            XCTAssertNotEqual(changed, board)
            try store.save(changed)
            let data = try Data(contentsOf: url)
            XCTAssertThrowsError(try store.save(Board(first: []), replacing: board)) {
                XCTAssertEqual($0 as? BoardStoreError, .conflict)
            }
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }

    /// What a missing `timing` means on a board that already uses common timing.
    private let oldDefaults = LongPressSettings(recognition: 70, cancellation: 200, cancellationEnabled: true)

    private func assertStored(_ settings: LongPressSettings, line: UInt = #line) throws {
        let stored = try XCTUnwrap(storedBoard()["timing"] as? [String: Any], line: line)
        XCTAssertEqual(stored["recognition"] as? Int, settings.recognition, line: line)
        XCTAssertEqual(stored["cancellation"] as? Int, settings.cancellation, line: line)
        XCTAssertEqual(stored["cancellationEnabled"] as? Bool, settings.cancellationEnabled, line: line)
    }

    func testConversionStoresMissingDefaultsLikeExplicitOnes() throws {
        for (common, defaults) in [(true, oldDefaults), (false, LongPressSettings())] {
            let original = try editBoard(Self.oldV5) { $0["usesCommonTiming"] = common }
            try original.write(to: url)
            let missing = try store.load()
            try assertStored(defaults)
            let explicit = try editBoard(Self.oldV5) {
                $0["usesCommonTiming"] = common
                $0["timing"] = timing(defaults.recognition, defaults.cancellation)
            }
            try explicit.write(to: url)
            XCTAssertEqual(try store.load(), missing)
            try assertStored(defaults)
            for source in [original, explicit] { XCTAssertTrue(try backups().contains(source)) }

            // Changing the settings back is the same as never changing them.
            var board = missing
            board.timing = LongPressSettings(recognition: 90, cancellation: 250, cancellationEnabled: false)
            XCTAssertNotEqual(board, missing)
            board.timing = defaults
            XCTAssertEqual(board, missing)
            XCTAssertNoThrow(try store.save(board, replacing: missing))
            try assertStored(defaults)
        }
    }

    func testOmittedCommonTimingSurvivesLaterSaves() throws {
        try Data(Self.oldV5.utf8).write(to: url)
        let loaded = try store.load()
        XCTAssertEqual(loaded.timing, oldDefaults)
        var changed = loaded
        try changed.set(key(), at: 5, on: loaded.normalStart)
        try store.save(changed, replacing: loaded)
        try assertStored(oldDefaults)
        XCTAssertEqual(try store.load(), changed)
        XCTAssertEqual(try store.load().timing, oldDefaults)

        // The new defaults are an ordinary change for this board.
        var adopted = changed
        adopted.timing = LongPressSettings()
        XCTAssertNotEqual(adopted, changed)
        try store.save(adopted, replacing: changed)
        try assertStored(LongPressSettings())
        XCTAssertEqual(try store.load().timing, LongPressSettings())
    }

    func testNewBoardsStoreTheirDefaults() throws {
        try store.save(Board(first: []))
        try assertStored(LongPressSettings())
        XCTAssertEqual(try store.load(), Board(first: []))

        try FileManager.default.removeItem(at: url)
        try Data(BoardFixtures.v1.utf8).write(to: folder.appending(path: "layout.json"))
        XCTAssertEqual(try store.load().timing, LongPressSettings())
        try assertStored(LongPressSettings())
    }

    func testFirstSwitchUsesTheNewDefaultsUnlessValuesWereStored() throws {
        let cases: [(stored: [String: Any]?, expected: LongPressSettings)] = [
            (nil, LongPressSettings()), (timing(70, 200), oldDefaults),
            (timing(90, 250, false), LongPressSettings(recognition: 90, cancellation: 250, cancellationEnabled: false)),
        ]
        for item in cases {
            try editBoard(Self.oldV5) {
                $0["usesCommonTiming"] = false
                $0["timing"] = item.stored
            }.write(to: url)
            let loaded = try store.load()
            XCTAssertEqual(loaded.timing, item.expected)

            // Other edits neither switch the board nor change what the switch will use.
            var edited = loaded
            try edited.set(key(), at: 5, on: loaded.normalStart)
            try store.save(edited, replacing: loaded)
            XCTAssertFalse(try store.load().usesCommonTiming)

            var switched = try store.load()
            switched.usesCommonTiming = true
            XCTAssertEqual(switched.timing, item.expected)
            try store.save(switched, replacing: edited)
            try assertStored(item.expected)
            XCTAssertEqual(try store.load(), switched)
        }
    }

    // MARK: - Existing files

    func testV5WithoutTheNewFieldsKeepsItsIDsAndGrants() throws {
        let page = try XCTUnwrap(UUID(uuidString: BoardFixtures.first))
        let presets = try XCTUnwrap(UUID(uuidString: BoardFixtures.child))
        for common in [true, false] {
            let original = try editBoard(Self.oldV5) { $0["usesCommonTiming"] = common }
            try original.write(to: url)
            let loaded = try store.load()
            XCTAssertTrue(try backups().contains(original))
            let converted = try Data(contentsOf: url), files = try names()
            XCTAssertEqual(try store.load(), loaded)
            XCTAssertEqual(try Data(contentsOf: url), converted, "Only the first load may rewrite the file")
            XCTAssertEqual(try names(), files)
            XCTAssertEqual(loaded.timing, common ? oldDefaults : LongPressSettings())
            XCTAssertEqual(loaded.usesCommonTiming, common)
            XCTAssertEqual((loaded.slots(page) + loaded.slots(presets)).compactMap { $0?.cancelOverride }, [])

            var changed = loaded
            changed.timing = LongPressSettings(recognition: 100, cancellation: 220, cancellationEnabled: false)
            var climate = try XCTUnwrap(loaded.slots(page)[0])
            climate.cancelOverride = true
            try changed.set(climate, at: 0, on: page)
            try store.save(changed, replacing: loaded)

            let saved = try store.load()
            XCTAssertEqual(saved, changed)
            XCTAssertEqual(saved.pages, [page])
            XCTAssertEqual(saved.folderIDs, [presets])
            XCTAssertEqual(saved.folderName(presets), "에어컨")
            XCTAssertEqual(saved.climateSource(presets), loaded.climateSource(presets))
            XCTAssertEqual(saved.slots(presets), loaded.slots(presets))
            XCTAssertEqual(saved.slots(page)[0]?.ha?.controlLocked, true)
            XCTAssertEqual(saved.destination(from: page, index: 0, locked: true, longPress: true), presets)
            XCTAssertEqual(saved.usesCommonTiming, common)
            climate.cancelOverride = nil
            XCTAssertEqual(climate, loaded.slots(page)[0], "Only the override may differ")
        }
    }

    func testMigratedBoardsStartWithDefaultsAndTheirOldTiming() throws {
        for fixture in [BoardFixtures.v2, BoardFixtures.v3, BoardFixtures.v4] {
            try Data(fixture.utf8).write(to: url)
            let loaded = try store.load()
            let panels = loaded.pages + loaded.folderIDs
            XCTAssertFalse(loaded.usesCommonTiming)
            XCTAssertEqual(loaded.timing, LongPressSettings())
            XCTAssertEqual(panels.flatMap { loaded.slots($0) }.compactMap { $0?.cancelOverride }, [])
            let upgraded = try Data(contentsOf: url)
            XCTAssertEqual(try store.load(), loaded)
            XCTAssertEqual(try Data(contentsOf: url), upgraded)

            // The confirmed switch changes nothing but the timing.
            var switched = loaded
            switched.usesCommonTiming = true
            switched.timing.cancellationEnabled = false
            try store.save(switched, replacing: loaded)
            let saved = try store.load()
            XCTAssertTrue(saved.usesCommonTiming)
            XCTAssertFalse(saved.timing.cancellationEnabled)
            XCTAssertEqual(saved.pages + saved.folderIDs, panels)
            for panel in panels {
                XCTAssertEqual(saved.slots(panel), loaded.slots(panel))
                XCTAssertEqual(saved.slots(panel, locked: true), loaded.slots(panel, locked: true))
            }
        }
    }

    func testOldVersionsCannotUseTheNewFields() throws {
        for (version, fixture) in [(2, BoardFixtures.v2), (3, BoardFixtures.v3), (4, BoardFixtures.v4)] {
            for value in [timing(70, 200), NSNull()] as [Any] {
                try assertRejected(editBoard(fixture) { $0["timing"] = value }, "unknownField", "decode",
                                   version: version, "v\(version) timing \(value)")
            }
            for value in [true, false, NSNull()] as [Any] {
                try assertRejected(settingOverride(value, in: fixture), "unknownField", "decode",
                                   version: version, location: slot, "v\(version) override \(value)")
            }
        }
    }

    // MARK: - Rejection

    func testInvalidTimesAreNeitherSavedNorLoaded() throws {
        try Data(Self.oldV5.utf8).write(to: url)
        let loaded = try store.load()
        let converted = try Data(contentsOf: url)
        let files = [(5, Self.oldV5), (6, String(decoding: converted, as: UTF8.self))]
        for enabled in [false, true] {
            for (recognition, cancellation) in invalidTimes {
                let name = "\(recognition), \(cancellation), \(enabled)"
                try converted.write(to: url)
                var board = loaded
                board.timing = LongPressSettings(recognition: recognition, cancellation: cancellation,
                                                 cancellationEnabled: enabled)
                XCTAssertThrowsError(try store.save(board, replacing: loaded), name) {
                    XCTAssertEqual($0 as? BoardError, .invalidStructure, name)
                }
                XCTAssertEqual(try Data(contentsOf: url), converted, name)

                // Also while the board still uses its old timing.
                for (version, file) in files {
                    for common in [false, true] {
                        let data = try editBoard(file) {
                            $0["usesCommonTiming"] = common
                            $0["timing"] = timing(recognition, cancellation, enabled)
                        }
                        try assertRejected(data, "invalidContent", "validate", version: version, "v\(version) \(name)")
                    }
                }
            }
        }
    }

    func testMalformedFieldsAreRejected() throws {
        var extra = timing(70, 200), partial = timing(70, 200)
        extra["extra"] = 1
        partial["cancellationEnabled"] = nil
        let timings: [(value: Any, code: String)] = [
            (extra, "unknownField"), (NSNull(), "unknownField"),
            (partial, "damaged"), ([String: Any](), "damaged"), ([70, 200], "damaged"), (70, "damaged"),
            (timing("70", 200), "damaged"), (timing(70.5, 200), "damaged"), (timing(NSNull(), 200), "damaged"),
            (timing(70, 200, 1), "damaged"), (timing(70, 200, "yes"), "damaged"),
        ]
        for item in timings {
            try assertRejected(editBoard(Self.oldV5) { $0["timing"] = item.value }, item.code, "decode",
                               "timing \(item.value)")
        }
        let overrides: [(value: Any, code: String)] = [
            (NSNull(), "unknownField"), (1, "damaged"), ("true", "damaged"), ([String: Any](), "damaged"),
        ]
        for item in overrides {
            try assertRejected(settingOverride(item.value, in: Self.oldV5), item.code, "decode", location: slot,
                               "override \(item.value)")
        }
        XCTAssertNoThrow(try settingOverride(false, in: Self.oldV5).write(to: url))
        XCTAssertEqual(try store.load().slots(Board(first: []).normalStart)[0]?.cancelOverride, false)
    }

    func testOnlyRegularKeysHaveAnOverride() throws {
        var board = Board(first: [])
        let page = board.normalStart
        for kind in [KeyKind.folder, .next, .previous] {
            var entry = Entry(tile: key().tile, kind: kind)
            entry.cancelOverride = false
            let before = board
            XCTAssertThrowsError(try board.set(entry, at: 0, on: page)) {
                XCTAssertEqual($0 as? BoardError, .invalidStructure)
            }
            XCTAssertEqual(board, before)
        }
        try assertRejected(settingOverride(true, in: Self.oldV5, panel: 1), "invalidContent", "validate",
                           location: "panels[1].slots[0]", "back key")
    }

    // MARK: - Edits

    func testCopiesAndMovesKeepOverridesAndSettings() throws {
        var board = Board(first: [])
        let page = board.normalStart
        board.timing = LongPressSettings(recognition: 90, cancellation: 250, cancellationEnabled: false)
        let outer = try board.createFolder(name: "Outer")
        let inner = try board.createFolder(name: "Inner")
        try board.set(key(true), at: 1, on: inner)
        var link = key(false)
        link.longAction = .folder(inner)
        try board.set(link, at: 1, on: outer)

        let copy = try board.duplicateFolder(outer, name: "Copy")
        let copied = try XCTUnwrap(board.slots(copy)[1])
        XCTAssertEqual(copied.cancelOverride, false)
        guard case .folder(let innerCopy)? = copied.longAction else { return XCTFail("Expected a folder link") }
        XCTAssertNotEqual(innerCopy, inner)
        XCTAssertEqual(board.slots(innerCopy)[1], key(true))

        // A copy is independent of its original.
        try board.set(key(), at: 1, on: innerCopy)
        XCTAssertEqual(board.slots(inner)[1]?.cancelOverride, true)

        try board.set(key(true, title: "A"), at: 0, on: page)
        try board.set(key(false, title: "B"), at: 1, on: page)
        try board.swapSlots(0, 1, on: page)
        try board.move(from: 0, to: 5, on: page)
        XCTAssertEqual(board.slots(page)[5], key(false, title: "B"))
        XCTAssertEqual(board.slots(page)[1], key(true, title: "A"))
        XCTAssertEqual(board.timing, LongPressSettings(recognition: 90, cancellation: 250, cancellationEnabled: false))

        try store.save(board)
        XCTAssertEqual(try store.load(), board)
    }
}

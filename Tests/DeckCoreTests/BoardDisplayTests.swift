import Foundation
import XCTest
@testable import DeckCore

/// Which keys may show a live value, and how that survives saving, loading and migration.
final class BoardDisplayTests: XCTestCase {
    private let server = UUID()
    private let folder = FileManager.default.temporaryDirectory.appending(path: "BoardDisplayTests-\(UUID().uuidString)")
    private var url: URL { folder.appending(path: "board.json") }
    private var store: BoardStore { BoardStore(url: url) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: - Helpers

    private var sensor: KeyDisplay {
        KeyDisplay(kind: .sensor, serverID: server, entityID: "sensor.power", showLocked: true)
    }

    /// One valid source for each way to fill a climate folder.
    private var climateDisplays: [KeyDisplay] {
        [
            KeyDisplay(kind: .temperature, serverID: server, entityID: "sensor.temperature"),
            KeyDisplay(kind: .temperature, serverID: server, entityID: "climate.room", attribute: "current_temperature"),
            KeyDisplay(kind: .humidity, serverID: server, entityID: "sensor.humidity", showLocked: true),
            KeyDisplay(kind: .humidity, serverID: server, entityID: "climate.room", attribute: "current_humidity"),
            KeyDisplay(kind: .filterHours, serverID: server, entityID: "sensor.filter"),
            KeyDisplay(kind: .filterAlert, serverID: server, entityID: "sensor.filter"),
            KeyDisplay(kind: .filterAlert, serverID: server, entityID: "sensor.filter", thresholdHours: 250),
            KeyDisplay(kind: .filterAlert, serverID: server, entityID: "binary_sensor.filter"),
        ]
    }

    private func key(
        _ display: KeyDisplay?, kind: KeyKind = .regular, tap: KeyAction? = nil, long: KeyAction? = nil
    ) -> Entry {
        var entry = Entry(tile: Tile(title: "Key", symbol: "star", colorIndex: 0), kind: kind, visible: true)
        entry.action = tap
        entry.longAction = long
        entry.display = display
        return entry
    }

    private func climate(_ server: UUID) -> HABinding {
        HABinding(serverID: server, entityID: "climate.room")
    }

    private func assertRejected(_ entry: Entry, on page: UUID, of board: Board, _ name: String, line: UInt = #line) {
        var copy = board
        XCTAssertThrowsError(try copy.set(entry, at: 9, on: page), name, line: line) {
            XCTAssertEqual($0 as? BoardError, .invalidStructure, name, line: line)
        }
        XCTAssertEqual(copy, board, name, line: line)
    }

    /// Saves a board with one display on the first key, then edits that display in the file.
    private func storedFile(_ change: (inout [String: Any]) -> Void) throws -> Data {
        var board = Board(first: [])
        try board.set(key(sensor), at: 0, on: board.normalStart)
        let data = try StoredBoard.encode(board)
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var stored = try XCTUnwrap(root["board"] as? [String: Any])
        var panels = try XCTUnwrap(stored["panels"] as? [[String: Any]])
        var slots = try XCTUnwrap(panels[0]["slots"] as? [Any])
        var entry = try XCTUnwrap(slots[0] as? [String: Any])
        var display = try XCTUnwrap(entry["display"] as? [String: Any])
        change(&display)
        entry["display"] = display
        slots[0] = entry
        panels[0]["slots"] = slots
        stored["panels"] = panels
        root["board"] = stored
        return try JSONSerialization.data(withJSONObject: root)
    }

    // MARK: - Placement

    func testEveryCompatibleKeySavesAndRestores() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let plain = try board.createFolder(name: "Plain")
        let presets = try board.createFolder(name: "Presets", climate: climate(server))

        // A generic value fits every kind of key, with or without actions.
        let light = HABinding(serverID: UUID(), entityID: "light.lamp", controlLocked: true)
        var link = key(sensor, kind: .folder)
        link.child = plain
        let entries = [
            key(sensor), key(sensor, tap: .ha(light), long: .obs(.launch)), key(sensor, tap: .discord(DiscordBinding(.talk))),
            key(sensor, tap: .folder(presets)), key(sensor, kind: .next), key(sensor, kind: .previous), link,
        ]
        for (index, entry) in entries.enumerated() { try board.set(entry, at: index, on: page) }
        let item = HAPreset(entityID: "scene.cool", title: "Key", visible: true)
        let preset = ClimatePreset(serverID: server, climateID: "climate.room", item: item)
        try board.set(key(sensor, tap: .preset(preset)), at: 14, on: presets)
        for id in [plain, presets] {
            var back = try XCTUnwrap(board.slots(id)[0])
            back.display = sensor
            try board.set(back, at: 0, on: id)
        }
        for (index, display) in climateDisplays.enumerated() {
            try board.set(key(display), at: index + 1, on: presets)
        }

        try store.save(board)
        let loaded = try store.load()
        XCTAssertEqual(loaded, board)
        XCTAssertEqual(loaded.slots(page).compactMap { $0?.display },
                       Array(repeating: sensor, count: entries.count))
        XCTAssertEqual([plain, presets].map { loaded.slots($0)[0]?.display }, [sensor, sensor])
        XCTAssertEqual(loaded.slots(presets)[14]?.display, sensor)
        XCTAssertEqual(loaded.slots(presets)[14]?.action, .preset(preset))
        XCTAssertEqual(loaded.slots(presets)[1...climateDisplays.count].compactMap { $0?.display }, climateDisplays)

        // Moving and copying keep the source and its permission.
        var edited = loaded
        try edited.swapSlots(1, 13, on: presets)
        XCTAssertEqual(edited.slots(presets)[13]?.display, climateDisplays[0])
        let copy = try edited.duplicateFolder(presets, name: "Copy")
        XCTAssertEqual(edited.slots(copy), edited.slots(presets))
    }

    func testClimateKindsFitEveryKeyWithoutChangingIt() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let plain = try board.createFolder(name: "Plain")
        let target = try board.createFolder(name: "Target")
        let presets = try board.createFolder(name: "Presets", climate: climate(server))
        let foreign = try board.createFolder(name: "Foreign", climate: climate(UUID()))
        for display in climateDisplays {
            var suppressed = key(display), cancelling = key(display, long: .nextPage), link = key(display, kind: .folder)
            suppressed.suppressDefaultLong = true
            cancelling.cancelOverride = false
            link.child = target
            let entries = [
                key(display), key(display, tap: .ha(climate(server))), key(display, tap: .discord(DiscordBinding(.talk))),
                key(display, tap: .obs(.record), long: .previousPage), key(display, kind: .next),
                key(display, kind: .previous), suppressed, cancelling, link,
            ]
            for id in [page, plain, presets, foreign] {
                for entry in entries {
                    try board.set(entry, at: 9, on: id)
                    let stored = try XCTUnwrap(board.slots(id)[9])
                    // The board derives the visibility of a folder key from its folder.
                    var expected = entry
                    if entry.kind == .folder { expected.visible = false }
                    XCTAssertEqual(stored, expected, "\(display.kind)")
                }
                try board.set(nil, at: 9, on: id)
            }
            var back = try XCTUnwrap(board.slots(presets)[0])
            back.display = display
            try board.set(back, at: 0, on: presets)
            XCTAssertEqual(board.slots(presets)[0], back)
        }
    }

    func testClimateKindsWithActionsSurviveSavingAndCopying() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let plain = try board.createFolder(name: "Plain")
        let light = HABinding(serverID: server, entityID: "light.lamp", controlLocked: true)
        for (index, display) in climateDisplays.enumerated() {
            let entry = key(display, tap: .ha(light), long: .nextPage)
            try board.set(entry, at: index, on: page)
            try board.set(entry, at: index + 1, on: plain)
        }
        try store.save(board)
        XCTAssertEqual(try store.load(), board)

        let copy = try board.duplicateFolder(plain, name: "Copy")
        XCTAssertEqual(board.slots(copy), board.slots(plain))
        let moved = board.slots(page)[0]
        try board.move(from: 0, to: 14, on: page)
        XCTAssertEqual(board.slots(page)[14], moved)
    }

    /// Showing a value must not loosen what a key may do.
    func testDisplayDoesNotRelaxActionRules() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let presets = try board.createFolder(name: "Presets", climate: climate(server))
        let item = HAPreset(entityID: "scene.cool", title: "Key", visible: true)
        let preset = KeyAction.preset(ClimatePreset(serverID: server, climateID: "climate.room", item: item))
        for display in climateDisplays {
            let name = "\(display.kind)"
            assertRejected(key(display, tap: preset), on: page, of: board, name)
            assertRejected(key(display, long: preset), on: presets, of: board, name)
            assertRejected(key(display, tap: .discord(DiscordBinding(.talk)), long: .nextPage), on: page, of: board, name)
            assertRejected(key(display, kind: .next, tap: .nextPage), on: page, of: board, name)
            let sensor = HABinding(serverID: server, entityID: "sensor.temperature", controlLocked: true)
            XCTAssertThrowsError(try board.set(key(display, tap: .ha(sensor)), at: 9, on: page), name)
            var hidden = key(display, tap: .ha(HABinding(serverID: server, entityID: "light.lamp", controlLocked: true)))
            hidden.visible = false
            XCTAssertThrowsError(try board.set(hidden, at: 9, on: page), name)
        }
    }

    func testInvalidSourcesAreRejected() throws {
        let board = Board(first: [])
        for id in ["", "sensor", "sensor.A", "light.lamp", "climate.room", "text.note"] {
            assertRejected(key(KeyDisplay(kind: .sensor, serverID: server, entityID: id)), on: board.normalStart, of: board, id)
        }
        let mismatched = [
            KeyDisplay(kind: .temperature, serverID: server, entityID: "climate.room"),
            KeyDisplay(kind: .temperature, serverID: server, entityID: "climate.room", attribute: "current_humidity"),
            KeyDisplay(kind: .humidity, serverID: server, entityID: "binary_sensor.damp"),
            KeyDisplay(kind: .filterHours, serverID: server, entityID: "sensor.filter", thresholdHours: 5),
            KeyDisplay(kind: .filterAlert, serverID: server, entityID: "sensor.filter", thresholdHours: 0),
            KeyDisplay(kind: .filterAlert, serverID: server, entityID: "binary_sensor.filter", thresholdHours: 5),
        ]
        for display in mismatched {
            assertRejected(key(display), on: board.normalStart, of: board, "\(display)")
        }
    }

    // MARK: - Files

    /// A v5 file is converted once. The current file that results is only read from then on.
    func testCurrentFilesWithoutADisplayStayValidAndUnchanged() throws {
        let entry = #"{"tile":{"title":"키","symbol":"star","colorIndex":0},"kind":"regular","visible":true,"suppressDefaultLong":false}"#
        let slots = ([entry] + Array(repeating: "null", count: 14)).joined(separator: ",")
        let data = Data("""
        {"version":5,"board":{"pages":["\(BoardFixtures.first)"],"normalStart":"\(BoardFixtures.first)",
        "lockedStart":"\(BoardFixtures.first)","usesCommonTiming":true,
        "panels":[{"id":"\(BoardFixtures.first)","slots":[\(slots)]}]}}
        """.utf8)
        try data.write(to: url)
        let board = try store.load()
        XCTAssertEqual(board.slots(board.normalStart)[0]?.tile.title, "키")
        XCTAssertNil(board.slots(board.normalStart)[0]?.display)
        let converted = try Data(contentsOf: url)
        XCTAssertNotEqual(converted, data)
        XCTAssertEqual(try StoredBoard(board: converted).version, 6)
        XCTAssertFalse(String(decoding: converted, as: UTF8.self).contains("display"))
        XCTAssertEqual(try store.load(), board)
        XCTAssertEqual(try Data(contentsOf: url), converted, "Loading must not rewrite a current file")
    }

    func testCorruptDisplaysFailClosedAndAreKept() throws {
        XCTAssertNoThrow(try StoredBoard(board: storedFile { _ in }))
        XCTAssertNoThrow(try StoredBoard(board: storedFile { $0["kind"] = "temperature" }))
        let cases: [(name: String, data: Data, code: String)] = [
            ("unknown kind", try storedFile { $0["kind"] = "pressure" }, "damaged"),
            ("missing server", try storedFile { $0["serverID"] = nil }, "damaged"),
            ("missing permission", try storedFile { $0["showLocked"] = nil }, "damaged"),
            ("permission type", try storedFile { $0["showLocked"] = "yes" }, "damaged"),
            ("fractional limit", try storedFile { $0["thresholdHours"] = 1.5 }, "damaged"),
            ("live value", try storedFile { $0["value"] = "SYNTHETIC" }, "unknownField"),
            ("limit on a sensor", try storedFile { $0["thresholdHours"] = 5 }, "invalidContent"),
            ("temperature of a signal", try storedFile {
                $0["kind"] = "temperature"
                $0["entityID"] = "binary_sensor.power"
            }, "invalidContent"),
            ("controllable entity", try storedFile { $0["entityID"] = "light.lamp" }, "invalidContent"),
        ]
        for item in cases {
            try item.data.write(to: url)
            XCTAssertThrowsError(try store.load(), item.name) {
                let failure = $0 as? BoardMigrationFailure
                XCTAssertEqual(failure?.code, item.code, item.name)
                XCTAssertEqual(failure?.location, "panels[0].slots[0]", item.name)
                XCTAssertFalse(String(reflecting: $0).contains("SYNTHETIC"), item.name)
            }
            XCTAssertThrowsError(try store.save(Board(first: [])), item.name)
            XCTAssertEqual(try Data(contentsOf: url), item.data, item.name)
        }
    }

    func testOlderVersionsCannotHoldADisplay() throws {
        for (version, fixture) in [(2, BoardFixtures.v2), (3, BoardFixtures.v3), (4, BoardFixtures.v4)] {
            let changed = fixture.replacingOccurrences(of: #""kind":"regular""#, with: #""kind":"regular","display":null"#)
            XCTAssertNotEqual(changed, fixture)
            XCTAssertThrowsError(try StoredBoard(board: Data(changed.utf8))) {
                XCTAssertEqual(($0 as? BoardMigrationFailure)?.code, "unknownField", "v\(version)")
            }
            let board = try StoredBoard(board: Data(fixture.utf8)).board
            let entries = (board.pages + board.folderIDs).flatMap { board.slots($0) }.compactMap { $0 }
            XCTAssertTrue(entries.allSatisfy { $0.display == nil }, "v\(version)")
        }
    }
}

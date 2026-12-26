import Foundation
import XCTest
@testable import DeckCore

/// Which service state a key shows, its second caption, and how both survive saving, loading and migration.
final class ServiceDisplayTests: XCTestCase {
    private let server = UUID()
    private let folder = FileManager.default.temporaryDirectory.appending(path: "ServiceDisplayTests-\(UUID().uuidString)")
    private var url: URL { folder.appending(path: "board.json") }
    private var store: BoardStore { BoardStore(url: url) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: - Helpers

    private let dynamicCases: [ServiceDisplay] = [.microphone, .deafen, .recording, .replay]

    private var sensor: KeyDisplay {
        KeyDisplay(kind: .sensor, serverID: server, entityID: "sensor.power", showLocked: true)
    }

    private func key(
        _ service: ServiceDisplay? = nil, locked: Bool? = nil, kind: KeyKind = .regular,
        tap: KeyAction? = nil, long: KeyAction? = nil, visible: Bool = true
    ) -> Entry {
        var entry = Entry(tile: Tile(title: "Key", symbol: "star", colorIndex: 0), kind: kind, visible: visible)
        entry.action = tap
        entry.longAction = long
        entry.serviceDisplay = service
        entry.serviceLocked = locked
        return entry
    }

    private func assertRejected(_ entry: Entry, on page: UUID, of board: Board, _ name: String, line: UInt = #line) {
        var copy = board
        XCTAssertThrowsError(try copy.set(entry, at: 9, on: page), name, line: line) {
            XCTAssertEqual($0 as? BoardError, .invalidStructure, name, line: line)
        }
        XCTAssertEqual(copy, board, name, line: line)
    }

    /// Saves a visible key with a chosen state and permission, then edits that key in the file.
    private func storedFile(_ change: (inout [String: Any]) -> Void) throws -> Data {
        var board = Board(first: [])
        try board.set(key(.microphone, locked: true), at: 0, on: board.normalStart)
        return try editFirstKey(StoredBoard.encode(board), change)
    }

    private func editFirstKey(_ data: Data, _ change: (inout [String: Any]) -> Void) throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var stored = try XCTUnwrap(root["board"] as? [String: Any])
        var panels = try XCTUnwrap(stored["panels"] as? [[String: Any]])
        var slots = try XCTUnwrap(panels[0]["slots"] as? [Any])
        var entry = try XCTUnwrap(slots[0] as? [String: Any])
        change(&entry)
        slots[0] = entry
        panels[0]["slots"] = slots
        stored["panels"] = panels
        root["board"] = stored
        return try JSONSerialization.data(withJSONObject: root)
    }

    private func setSubtitle(_ value: Any, in entry: inout [String: Any]) {
        var tile = entry["tile"] as? [String: Any] ?? [:]
        tile["subtitle"] = value
        entry["tile"] = tile
    }

    // MARK: - Choosing a state

    func testSuggestionsFollowTheAction() {
        for action in DiscordAction.allCases {
            XCTAssertEqual(ServiceDisplay.suggested(for: .discord(DiscordBinding(action))),
                           action == .deafen ? .deafen : .microphone, action.rawValue)
        }
        XCTAssertEqual(ServiceDisplay.suggested(for: .obs(.record)), .recording)
        XCTAssertEqual(ServiceDisplay.suggested(for: .obs(.buffer)), .replay)
        let light = HABinding(serverID: server, entityID: "light.lamp")
        for action in [nil, .obs(.launch), .ha(light), .folder(UUID()), .nextPage, .previousPage] as [KeyAction?] {
            XCTAssertNil(ServiceDisplay.suggested(for: action))
        }
    }

    func testEffectiveServicePrefersTheChoiceAndInfersOnlyWithoutOne() {
        let mute = KeyAction.discord(DiscordBinding(.mute))
        XCTAssertNil(key().effectiveService)
        XCTAssertEqual(key(tap: mute, long: .obs(.record)).effectiveService, .microphone)
        XCTAssertEqual(key(long: .obs(.record)).effectiveService, .recording)
        XCTAssertNil(key(tap: .nextPage, long: .obs(.record)).effectiveService, "The tap action decides alone")
        XCTAssertNil(key(.fixed, tap: mute).effectiveService)
        for service in dynamicCases {
            XCTAssertEqual(key(service).effectiveService, service)
            XCTAssertEqual(key(service, tap: mute).effectiveService, service)
            XCTAssertEqual(key(service, kind: .next).effectiveService, service)
        }
        var home = key(tap: mute)
        home.display = sensor
        XCTAssertNil(home.effectiveService, "A Home Assistant value replaces the inferred state")
    }

    // MARK: - Captions

    func testSecondCaptionIsOptionalTrimmedAndBounded() throws {
        let page = Board(first: []).normalStart
        func stored(_ subtitle: String?) throws -> Tile? {
            var board = Board(first: []), entry = key()
            entry.tile.subtitle = subtitle
            try board.set(entry, at: 0, on: page)
            return board.slots(page)[0]?.tile
        }
        XCTAssertNil(Tile(title: "A", symbol: "star", colorIndex: 0).subtitle)
        let longest = String(repeating: "가", count: 16)
        let cases: [(String?, String?)] = [
            (nil, nil), ("", nil), (" \n\t ", nil), ("  둘째 줄 \n", "둘째 줄"), (longest, longest),
        ]
        for (input, expected) in cases {
            let tile = try stored(input)
            XCTAssertEqual(tile?.subtitle, expected)
            XCTAssertEqual(tile?.title, "Key")
        }
        // Sixteen characters can still hold any number of combining marks.
        let heavy = String(repeating: "e" + String(repeating: "\u{301}", count: 100), count: 16)
        XCTAssertEqual(heavy.count, 16)
        for invalid in [longest + "가", heavy] {
            XCTAssertThrowsError(try stored(invalid)) { XCTAssertEqual($0 as? DeckError, .invalidTitle) }
        }
        // It may stand alone, and stays in its own line.
        var board = Board(first: []), untitled = key()
        untitled.tile.title = " "
        untitled.tile.subtitle = "둘째"
        try board.set(untitled, at: 0, on: page)
        XCTAssertEqual(board.slots(page)[0]?.tile.title, "")
        XCTAssertEqual(board.slots(page)[0]?.tile.subtitle, "둘째")
    }

    // MARK: - Saving

    func testEveryChoiceSurvivesSavingMovingAndCopying() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let plain = try board.createFolder(name: "Plain")
        var entries = ServiceDisplay.allCases.map { key($0, locked: $0 != .fixed, tap: .obs(.record)) }
        entries += [key(.microphone, locked: true, kind: .next), key(.replay, locked: false, visible: false), key()]
        for (index, status) in [true, false].enumerated() { entries[index].showStatus = status }
        entries[2].tile.subtitle = "둘째"
        entries[2].showStatus = true
        for (index, entry) in entries.enumerated() {
            try board.set(entry, at: index, on: page)
            try board.set(entry, at: index + 1, on: plain)
        }
        var back = try XCTUnwrap(board.slots(plain)[0])
        back.serviceDisplay = .recording
        back.serviceLocked = true
        back.tile.subtitle = "위로"
        try board.set(back, at: 0, on: plain)

        try store.save(board)
        XCTAssertEqual(try store.load(), board)
        XCTAssertEqual(board.slots(page).compactMap { $0 }, entries)
        XCTAssertEqual(board.slots(plain)[0], back)

        let copy = try board.duplicateFolder(plain, name: "Copy")
        XCTAssertEqual(board.slots(copy), board.slots(plain))
        try board.move(from: 2, to: 14, on: page)
        XCTAssertEqual(board.slots(page)[14], entries[2])
    }

    func testPresetsAndNavigationKeepTheirRules() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let second = try board.addPage()
        let presets = try board.createFolder(name: "Presets", climate: HABinding(serverID: server, entityID: "climate.room"))
        let item = HAPreset(entityID: "scene.cool", title: "Key", visible: true)
        let action = KeyAction.preset(ClimatePreset(serverID: server, climateID: "climate.room", item: item))
        var preset = key(.recording, locked: true, tap: action)
        preset.tile.subtitle = "거실"
        try board.set(preset, at: 1, on: presets)
        try board.set(key(.microphone, locked: true, tap: .folder(presets)), at: 0, on: page)
        try board.set(key(.deafen, locked: true, kind: .next), at: 13, on: page)
        try board.set(key(), at: 0, on: second)
        for id in [page, second] { try board.setPageLocked(id, enabled: true) }

        try store.save(board)
        let loaded = try store.load()
        XCTAssertEqual(loaded.slots(presets)[1], preset)
        for locked in [false, true] {
            XCTAssertEqual(loaded.destination(from: page, index: 13, locked: locked), second)
        }
        // Showing a state while locked does not open what the key opens.
        XCTAssertNotNil(loaded.slots(page, locked: true)[0])
        XCTAssertEqual(loaded.destination(from: page, index: 0, locked: false), presets)
        XCTAssertNil(loaded.destination(from: page, index: 0, locked: true))
        XCTAssertFalse(loaded.canEnter(from: page, index: 0, longPress: false, locked: true))
        XCTAssertEqual(loaded.slots(presets, locked: true), Array(repeating: nil, count: 15))
        // Nor does it relax where a preset may be.
        assertRejected(preset, on: page, of: loaded, "preset outside its folder")
    }

    // MARK: - Lock permission

    func testLockPermissionNeedsAChosenStateAndAVisibleKey() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let mute = KeyAction.discord(DiscordBinding(.mute, muteWhileLocked: true))
        assertRejected(key(locked: true), on: page, of: board, "nothing to show")
        assertRejected(key(locked: true, tap: mute), on: page, of: board, "inferred state")
        assertRejected(key(.fixed, locked: true, tap: mute), on: page, of: board, "fixed")
        for service in dynamicCases {
            assertRejected(key(service, locked: true, visible: false), on: page, of: board, "hidden \(service)")
            for locked in [nil, false] as [Bool?] {
                try board.set(key(service, locked: locked, visible: false), at: 0, on: page)
                XCTAssertEqual(board.slots(page)[0]?.serviceLocked, locked)
            }
            // Independent of control: neither needs nor grants it.
            let deafen = DiscordBinding(.deafen)
            for action in [nil, .discord(deafen), .obs(.launch), mute] as [KeyAction?] {
                let entry = key(service, locked: true, tap: action)
                try board.set(entry, at: 0, on: page)
                try board.setPageLocked(page, enabled: true)
                XCTAssertEqual(board.slots(page, locked: true)[0], entry)
            }
            XCTAssertFalse(deafen.permits(locked: true, visible: true))
        }
        // Hiding the key requires giving up the permission as well.
        var hidden = try XCTUnwrap(board.slots(page)[0])
        hidden.visible = false
        hidden.action = nil
        assertRejected(hidden, on: page, of: board, "hidden later")
    }

    func testHomeAssistantValueExcludesAServiceState() throws {
        let board = Board(first: [])
        for service in ServiceDisplay.allCases {
            var entry = key(service)
            entry.display = sensor
            assertRejected(entry, on: board.normalStart, of: board, service.rawValue)
        }
        var entry = key(locked: true)
        entry.display = sensor
        assertRejected(entry, on: board.normalStart, of: board, "permission without a service")
    }

    func testFolderKeyLosesItsPermissionWithItsVisibility() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let target = try board.createFolder(name: "Target")
        try board.set(key(), at: 1, on: target)
        var link = key(.microphone, locked: true, kind: .folder)
        link.child = target
        try board.set(link, at: 5, on: page)
        try board.setPageLocked(page, enabled: true)
        XCTAssertEqual(board.slots(page, locked: true)[5], link)

        // Editing inside the folder must stay possible, and must not restore the permission later.
        for visible in [false, true] {
            try board.set(key(visible: visible), at: 1, on: target)
            let entry = board.slots(page)[5]
            XCTAssertEqual(entry?.visible, visible)
            XCTAssertEqual(entry?.serviceDisplay, .microphone)
            XCTAssertEqual(entry?.serviceLocked, false)
            XCTAssertEqual(try board.validated(), board)
            try store.save(board)
            XCTAssertEqual(try store.load(), board)
        }
    }

    // MARK: - Files

    /// A v5 file is converted once. The current file that results is only read from then on.
    func testFilesWithoutTheNewFieldsStayUnchangedAndInferTheState() throws {
        func entry(_ fields: String) -> String {
            #"{"tile":{"title":"키","symbol":"star","colorIndex":0},"kind":"regular","visible":true,"suppressDefaultLong":false\#(fields)}"#
        }
        let entries = [
            entry(#","action":{"discord":{"_0":{"action":"talk","muteWhileLocked":false}}}"#),
            entry(#","longAction":{"obs":{"_0":"buffer"}}"#),
            entry(""),
        ]
        let slots = (entries + Array(repeating: "null", count: 12)).joined(separator: ",")
        let data = Data("""
        {"version":5,"board":{"pages":["\(BoardFixtures.first)"],"normalStart":"\(BoardFixtures.first)",
        "lockedStart":"\(BoardFixtures.first)","usesCommonTiming":true,
        "panels":[{"id":"\(BoardFixtures.first)","slots":[\(slots)]}]}}
        """.utf8)
        try data.write(to: url)
        let board = try store.load()
        let converted = try Data(contentsOf: url)
        XCTAssertNotEqual(converted, data)
        XCTAssertEqual(try StoredBoard(board: converted).version, 6)
        XCTAssertEqual(try store.load(), board)
        XCTAssertEqual(try Data(contentsOf: url), converted, "Loading must not rewrite a current file")

        let loaded = board.slots(board.normalStart).compactMap { $0 }
        XCTAssertEqual(loaded.map(\.effectiveService), [.microphone, .replay, nil])
        for entry in loaded {
            XCTAssertNil(entry.serviceDisplay)
            XCTAssertNil(entry.serviceLocked, "Old keys must not gain a permission")
            XCTAssertNil(entry.showStatus)
            XCTAssertNil(entry.tile.subtitle)
        }
        let encoded = String(decoding: converted, as: UTF8.self)
        for field in ["serviceDisplay", "serviceLocked", "showStatus", "subtitle"] {
            XCTAssertFalse(encoded.contains(field), field)
        }
    }

    func testMalformedFieldsFailClosedAndAreKept() throws {
        let display = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sensor))
        XCTAssertNoThrow(try StoredBoard(board: storedFile { _ in }))
        let cases: [(name: String, data: Data, code: String)] = [
            ("unknown state", try storedFile { $0["serviceDisplay"] = "SYNTHETIC" }, "damaged"),
            ("state type", try storedFile { $0["serviceDisplay"] = 1 }, "damaged"),
            ("permission type", try storedFile { $0["serviceLocked"] = "yes" }, "damaged"),
            ("status type", try storedFile { $0["showStatus"] = 1 }, "damaged"),
            ("caption type", try storedFile { self.setSubtitle(1, in: &$0) }, "damaged"),
            ("null status", try storedFile { $0["showStatus"] = NSNull() }, "unknownField"),
            ("unknown field", try storedFile { $0["serviceState"] = "SYNTHETIC" }, "unknownField"),
            ("long caption", try storedFile {
                self.setSubtitle(String(repeating: "SYNTHETIC", count: 2), in: &$0)
            }, "invalidContent"),
            ("permission without a state", try storedFile { $0["serviceDisplay"] = nil }, "invalidContent"),
            ("permission for a fixed key", try storedFile { $0["serviceDisplay"] = "fixed" }, "invalidContent"),
            ("permission for a hidden key", try storedFile { $0["visible"] = false }, "invalidContent"),
            ("two sources", try storedFile {
                $0["serviceLocked"] = nil
                $0["display"] = display
            }, "invalidContent"),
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

    func testOlderVersionsCannotHoldTheNewFields() throws {
        for (version, fixture) in [(2, BoardFixtures.v2), (3, BoardFixtures.v3), (4, BoardFixtures.v4)] {
            let original = Data(fixture.utf8)
            let changed = [
                try editFirstKey(original) { $0["serviceDisplay"] = "fixed" },
                try editFirstKey(original) { $0["serviceLocked"] = false },
                try editFirstKey(original) { $0["showStatus"] = true },
                try editFirstKey(original) { self.setSubtitle("둘째", in: &$0) },
            ]
            for data in changed {
                XCTAssertThrowsError(try StoredBoard(board: data)) {
                    let failure = $0 as? BoardMigrationFailure
                    XCTAssertEqual(failure?.code, "unknownField", "v\(version)")
                    XCTAssertEqual(failure?.sourceVersion, version)
                    XCTAssertEqual(failure?.location, "panels[0].slots[0]", "v\(version)")
                }
            }
            let board = try StoredBoard(board: original).board
            let entries = (board.pages + board.folderIDs).flatMap { board.slots($0) }.compactMap { $0 }
            XCTAssertTrue(entries.allSatisfy {
                $0.serviceDisplay == nil && $0.serviceLocked == nil && $0.showStatus == nil && $0.tile.subtitle == nil
            }, "v\(version)")
            for entry in entries {
                XCTAssertEqual(entry.effectiveService, ServiceDisplay.suggested(for: entry.action ?? entry.longAction))
            }
        }
    }

    func testV1HasNoSecondCaption() throws {
        let changed = BoardFixtures.v1.replacingOccurrences(
            of: #""title" : "조명""#, with: #""title" : "조명", "subtitle" : "둘째""#
        )
        XCTAssertNotEqual(changed, BoardFixtures.v1)
        XCTAssertThrowsError(try StoredBoard(layout: Data(changed.utf8))) {
            let failure = $0 as? BoardMigrationFailure
            XCTAssertEqual(failure?.code, "unknownField")
            XCTAssertEqual(failure?.location, "normal[14]")
        }
        var layout = Layout.sample
        var tile = Tile(title: "조명", symbol: "star", colorIndex: 0)
        tile.subtitle = "둘째"
        try layout.set(tile, at: 14, in: .normal)
        XCTAssertNil(layout.tiles(.normal)[14]?.subtitle)
    }
}

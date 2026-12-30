import Foundation
import XCTest
@testable import DeckCore

final class SharedLayoutTests: XCTestCase {
    private let symbols: Set<String> = ["star", "fan.fill", "mic.slash.fill", "folder.fill", "video",
                                        "lightbulb.fill", "chevron.left", "chevron.right", "globe",
                                        "chart.bar.fill", "record.circle", "sparkles",
                                        "square.and.arrow.down.fill", "memories"]

    private typealias Object = [String: Any]

    private func key(_ title: String = "키", tap: KeyAction? = nil, long: KeyAction? = nil, visible: Bool = false) -> Entry {
        var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 1), visible: visible)
        entry.action = tap
        entry.longAction = long
        return entry
    }

    func testDoesNotExportPrivatePathsInCaptionOrCustomSymbolNames() throws {
        var board = Board(first: [])
        var entry = key("/private/a")
        entry.tile.subtitle = "https://x.test"
        entry.tile.symbol = "privateinfo"
        try board.set(entry, at: 0, on: board.pages[0])
        let data = try SharedLayout.encode(board, address: nil, server: nil, symbols: symbols)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("private"))
        XCTAssertFalse(text.contains("x.test"))
        XCTAssertTrue(text.contains("questionmark.app"))
    }

    func testRedactedNamesStayDistinctAndDisclosureUsesDestinationGrid() throws {
        var board = Board(first: [], grid: .d200)
        let b = try board.addPage()
        let c = try board.addPage()
        try board.renamePage(board.pages[0], to: "/private/a")
        try board.renamePage(b, to: "/private/b")
        try board.renamePage(c, to: "비공개 1")
        try board.set(key("Stored"), at: 14, on: b)
        let data = try SharedLayout.encode(board, address: nil, server: nil, symbols: symbols)
        let layout = try SharedLayout.decode(data)
        XCTAssertEqual(Set(layout.board.pages.compactMap(layout.board.pageName)), ["비공개 2", "비공개 3", "비공개 1"])
        XCTAssertTrue(layout.disclosure.contains { $0.contains("15번 (보관)") })
        XCTAssertFalse(layout.details(for: .mk2).lines.contains { $0.contains("15번 (보관)") })
    }

    // MARK: - Round trip

    func testKeepsStructureAndLinksWithoutPrivateData() throws {
        let original = try StoredBoard(board: Data(BoardFixtures.v5.utf8)).board
        let server = try XCTUnwrap(UUID(uuidString: BoardFixtures.server))
        let data = try SharedLayout.encode(original, address: "https://ha.test", server: server, symbols: symbols)
        let layout = try SharedLayout.decode(data)
        let board = layout.board

        let text = String(decoding: data, as: UTF8.self)
        for secret in [BoardFixtures.server, BoardFixtures.first, BoardFixtures.second, BoardFixtures.child,
                       BoardFixtures.shared, BoardFixtures.multi, "example.com", "codex", "ocked", "timing"] {
            XCTAssertFalse(text.contains(secret), secret)
        }

        XCTAssertEqual(layout.address, "https://ha.test")
        XCTAssertEqual(board.pages.count, 2)
        XCTAssertEqual(board.folderIDs.compactMap(board.folderName).sorted(), ["공용 폴더", "보관", "에어컨"])
        XCTAssertTrue(Set(board.folderIDs).isDisjoint(with: original.folderIDs))
        XCTAssertTrue(board.lockedPages.isEmpty)
        XCTAssertNil(board.activeLockedStart)

        let slots = board.slots(board.pages[0])
        let climate = try XCTUnwrap(slots[0]?.ha)
        XCTAssertNotEqual(climate.serverID, server)
        XCTAssertEqual(climate.serverID, layout.addressServer)
        XCTAssertEqual(climate.entityID, "climate.example")
        XCTAssertFalse(climate.controlLocked)
        guard case .folder(let presets)? = slots[0]?.longAction,
              case .preset(let preset)? = board.slots(presets)[1]?.action else { return XCTFail("Lost preset") }
        XCTAssertEqual(board.climateSource(presets)?.serverID, climate.serverID)
        XCTAssertEqual(preset.serverID, climate.serverID)
        XCTAssertEqual(preset.item, HAPreset(entityID: "scene.example", title: "냉방"))

        XCTAssertEqual(slots[1]?.tile, original.slots(original.pages[0])[1]?.tile)
        XCTAssertEqual(slots[1]?.discord, DiscordBinding(.mute))
        XCTAssertEqual(slots[1]?.serviceDisplay, .microphone)
        XCTAssertNil(slots[1]?.serviceLocked)
        XCTAssertEqual(slots[1]?.showStatus, false)
        XCTAssertNil(slots[2]?.action)
        XCTAssertEqual(slots[2]?.importIssue, .unsupported)
        XCTAssertEqual(slots[4]?.display?.serverID, climate.serverID)
        XCTAssertNil(slots[5]?.action)
        XCTAssertEqual(slots[5]?.longAction, .obs(.record))
        XCTAssertEqual(slots[13]?.kind, .next)
        for entry in slots.compactMap({ $0 }) where entry.kind == .regular { XCTAssertFalse(entry.visible) }

        let list = try XCTUnwrap(board.multis.first)
        XCTAssertEqual(slots[4]?.action, .multi(list.id))
        XCTAssertEqual(list.steps.map(\.continueOnFailure), [false, true])
        XCTAssertEqual(list.folder, slots[3]?.child)

        let disclosure = layout.disclosure.joined(separator: "\n")
        for part in ["climate.example", "scene.example", "light.bedroom", "음소거", "둘째", "공용 폴더", "회의", "보관"] {
            XCTAssertTrue(disclosure.contains(part), part)
        }

        let plan = try BoardRestore.plan(current: Board(first: []), backup: board, pages: Set(board.pages), trusted: true)
        XCTAssertEqual(plan.board.pages.count, 3)
    }

    func testDropsLocalActionsWholeListsAndServersOnlyTheyUse() throws {
        let hidden = UUID(), used = UUID(), other = UUID()
        var board = Board(first: [], grid: .d200)
        let page = board.pages[0]
        try board.renamePage(page, to: "작업")
        let local = MultiAction(name: "로컬 목록", steps: [
            MultiStep(command: .local(.app("/Applications/Secret.app"), wait: false)),
            MultiStep(command: .ha(hidden, "light.secret", .on))
        ])
        let shared = MultiAction(name: "공유 목록", steps: [
            MultiStep(command: .ha(used, "light.desk", .off)),
            MultiStep(command: .discord(.mute)),
            MultiStep(command: .obs(.startRecord)),
            MultiStep(command: .page(page))
        ])
        try board.saveMulti(local)
        try board.saveMulti(shared)
        try board.set(key(tap: .multi(local.id)), at: 0, on: page)
        try board.set(key(tap: .obs(.record), long: .local(.file("/Users/me/secret.txt"))), at: 1, on: page)
        var background = key(tap: .multi(shared.id))
        background.tile.subtitle = "둘"
        try board.set(background, at: 2, on: page)
        try board.set(key(tap: .ha(HABinding(serverID: other, entityID: "light.desk"))), at: 3, on: page)
        try board.set(key("보관 키", tap: .ha(HABinding(serverID: used, entityID: "light.desk", controlLocked: true)),
                          visible: true), at: 14, on: page)

        let data = try SharedLayout.encode(board, address: nil, server: used, symbols: symbols)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).lowercased().contains("secret"))
        let layout = try SharedLayout.decode(data)
        let result = layout.board
        let slots = result.slots(result.pages[0])

        XCTAssertNil(layout.address)
        XCTAssertNil(layout.addressServer)
        XCTAssertEqual(result.grid, .d200)
        XCTAssertEqual(result.pageName(result.pages[0]), "작업")
        XCTAssertEqual(result.multis.map(\.name), ["공유 목록"])
        XCTAssertEqual(slots[0]?.importIssue, .unsupported)
        XCTAssertEqual(slots[1]?.obs, .record)
        XCTAssertNil(slots[1]?.longAction)
        XCTAssertEqual(slots[1]?.suppressDefaultLong, true)
        XCTAssertEqual(slots[2]?.action, result.multis.first.map { KeyAction.multi($0.id) })

        guard case .ha(let server, "light.desk", .off)? = result.multis.first?.steps.first?.command else {
            return XCTFail("Lost step")
        }
        XCTAssertEqual(slots[14]?.ha?.serverID, server)
        XCTAssertEqual(slots[14]?.ha?.controlLocked, false)
        XCTAssertNotEqual(slots[3]?.ha?.serverID, server)
        XCTAssertTrue(layout.disclosure.contains { $0.contains("보관 키") && $0.contains("15번") })
    }

    // MARK: - Hostile files

    /// One page with a plain key, a folder key, and a folder with a plain key next to Back.
    private func sample() throws -> Object {
        var board = Board(first: [])
        try board.set(key(), at: 0, on: board.pages[0])
        let folder = try board.createFolder(name: "폴더")
        try board.set(key(), at: 1, on: folder)
        try board.set(key(tap: .folder(folder)), at: 1, on: board.pages[0])
        let data = try SharedLayout.encode(board, address: nil, server: nil, symbols: symbols)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
    }

    private func editing(_ file: Object, in part: String = "pages", slot: Int = 0, change: (inout Object) -> Void) throws -> Data {
        var file = file
        var panels = try XCTUnwrap(file[part] as? [Object])
        var slots = try XCTUnwrap(panels[0]["slots"] as? [Any])
        var key = try XCTUnwrap(slots[slot] as? Object)
        change(&key)
        slots[slot] = key
        panels[0]["slots"] = slots
        file[part] = panels
        return try JSONSerialization.data(withJSONObject: file)
    }

    private func assertRefused(_ data: Data, _ expected: SharedLayoutError, _ name: String, line: UInt = #line) {
        XCTAssertThrowsError(try SharedLayout.decode(data), name, line: line) {
            XCTAssertEqual($0 as? SharedLayoutError, expected, name, line: line)
        }
    }

    func testRefusesInvalidContent() throws {
        let file = try sample()
        let changes: [(String, (inout Object) -> Void)] = [
            ("local action", { $0["tap"] = ["local": ["_0": ["file": ["_0": "/etc/passwd"]]]] }),
            ("missing folder", { $0["tap"] = ["folder": ["_0": 99]] }),
            ("negative list", { $0["tap"] = ["list": ["_0": -1]] }),
            ("preset outside its folder", { $0["tap"] = ["preset": ["entity": "scene.a", "title": "키"]] }),
            ("bad entity", { $0["tap"] = ["home": ["_0": ["server": 0, "entity": "light.a/../b"] as Object]] }),
            ("usage display", { $0["service"] = "codex" }),
            ("bad symbol", { $0["symbol"] = "../../icon" }),
            ("bad color", { $0["color"] = 6 }),
            ("long title", { $0["title"] = String(repeating: "a", count: 17) }),
            ("back key on a page", { $0["kind"] = "back" }),
            ("folder key without folder", { $0["kind"] = "folder" })
        ]
        for (name, change) in changes { assertRefused(try editing(file, change: change), .invalid, name) }
        assertRefused(try editing(file, in: "folders", slot: 1) { $0["tap"] = ["folder": ["_0": 0]] }, .invalid, "cycle")

        let tops: [(String, String, Any)] = [
            ("oversized slots", "pages", [["slots": Array(repeating: NSNull(), count: 100_000)]]),
            ("oversized steps", "lists", [["name": "a", "steps": Array(repeating: ["command": ["delay": ["_0": 1]], "continueOnFailure": false] as Object, count: 11)] as Object]),
            ("no pages", "pages", [Any]()), ("short page", "pages", [["slots": [Any]()]]),
            ("grid", "grid", "other"), ("address", "address", "https://a\u{202E}b"),
            ("short list", "lists", [["name": "a", "steps": [Any]()] as Object])
        ]
        for (name, field, value) in tops {
            var copy = file
            copy[field] = value
            assertRefused(try JSONSerialization.data(withJSONObject: copy), .invalid, name)
        }
    }

    func testRefusesOtherFormatsVersionsAndSizes() throws {
        var file = try sample()
        assertRefused(Data(BoardFixtures.v5.utf8), .notSharedLayout, "backup")
        assertRefused(Data("{".utf8), .notSharedLayout, "truncated")
        assertRefused(Data(count: SharedLayout.sizeLimit + 1), .tooLarge, "size")
        file["formatVersion"] = 2
        assertRefused(try JSONSerialization.data(withJSONObject: file), .unsupportedVersion, "version")
    }

    func testDropsUnknownFieldsAndRevealsHiddenText() throws {
        let data = try editing(try sample()) {
            $0["title"] = "가\n나\u{202E}"
            $0["visible"] = true
            $0["battery"] = ["token": "secret"]
            $0["tap"] = ["home": ["_0": ["server": 7, "entity": "light.a", "controlLocked": true] as Object]]
        }
        let layout = try SharedLayout.decode(data)
        let entry = try XCTUnwrap(layout.board.slots(layout.board.pages[0])[0])
        XCTAssertFalse(entry.visible)
        XCTAssertEqual(entry.ha?.controlLocked, false)
        XCTAssertNil(entry.battery)
        let again = try SharedLayout.encode(layout.board, address: nil, server: nil, symbols: symbols)
        XCTAssertFalse(String(decoding: again, as: UTF8.self).contains("secret"))
        XCTAssertTrue(layout.disclosure.contains { $0.contains("가⟨U+A⟩나⟨U+202E⟩") })
        XCTAssertFalse(layout.disclosure.contains { $0.contains("\n") })
    }
}

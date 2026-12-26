import XCTest
import Foundation
@testable import DeckCore

final class FolderTests: XCTestCase {
    private let server = UUID()
    private let climateID = "climate.room"
    private let blank = [Entry?](repeating: nil, count: 15)

    // MARK: - Helpers

    private func key(
        _ title: String = "Key", visible: Bool = false, tap: KeyAction? = nil, long: KeyAction? = nil
    ) -> Entry {
        var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 0), visible: visible)
        entry.action = tap
        entry.longAction = long
        return entry
    }

    private func folderKey(_ child: UUID?) -> Entry {
        var entry = Entry(tile: Tile(title: "Folder", symbol: "folder.fill", colorIndex: 0), kind: .folder)
        entry.child = child
        return entry
    }

    private func climate(_ id: String? = nil, server other: UUID? = nil, controlLocked: Bool = false) -> HABinding {
        HABinding(serverID: other ?? server, entityID: id ?? climateID, controlLocked: controlLocked)
    }

    private func presetKey(
        _ title: String = "Cool", visible: Bool = true, controlLocked: Bool = false, climate id: String? = nil
    ) -> Entry {
        let item = HAPreset(entityID: "scene.cool", title: title, visible: visible, controlLocked: controlLocked)
        return key(title, visible: visible,
                   tap: .preset(ClimatePreset(serverID: server, climateID: id ?? climateID, item: item)))
    }

    /// A rejected edit must throw and leave the board untouched.
    private func assertRejected(
        _ board: Board, _ expected: BoardError? = nil, line: UInt = #line, _ edit: (inout Board) throws -> Void
    ) {
        var copy = board
        XCTAssertThrowsError(try edit(&copy), line: line) {
            if let expected { XCTAssertEqual($0 as? BoardError, expected, line: line) }
        }
        XCTAssertEqual(copy, board, line: line)
    }

    /// Counts pages and folders that are not tagged with a climate.
    private func ordinaryPanels(_ board: Board) -> Int {
        board.pages.count + board.folderIDs.filter { board.climateSource($0) == nil }.count
    }

    /// Edits the stored JSON, bypassing every check made by the editing methods.
    private func tampered(_ board: Board, _ change: (inout [[String: Any]]) throws -> Void) throws -> Board {
        let data = try JSONEncoder().encode(board)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var panels = try XCTUnwrap(object["panels"] as? [[String: Any]])
        try change(&panels)
        object["panels"] = panels
        return try JSONDecoder().decode(Board.self, from: JSONSerialization.data(withJSONObject: object))
    }

    // MARK: - Navigation

    func testSharedFolderReturnsAlongTheRouteTaken() throws {
        var board = Board(first: [])
        let first = board.normalStart, second = try board.addPage(), third = try board.addPage()
        let shared = try board.createFolder(name: "Shared")
        try board.set(folderKey(shared), at: 1, on: first)
        try board.set(key(visible: true, tap: .obs(.launch), long: .folder(shared)), at: 2, on: second)
        try board.set(key(visible: true, tap: .nextPage, long: .previousPage), at: 3, on: shared)
        try board.set(key(visible: true), at: 1, on: third)
        for id in board.pages { try board.setPageLocked(id, enabled: true) }

        for locked in [false, true] {
            XCTAssertEqual(board.destination(from: first, index: 1, locked: locked), shared)
            XCTAssertNil(board.destination(from: first, index: 1, locked: locked, longPress: true))
            XCTAssertNil(board.destination(from: second, index: 2, locked: locked))
            XCTAssertEqual(board.destination(from: second, index: 2, locked: locked, longPress: true), shared)
            for (page, next, previous) in [(first, second, third), (second, third, first)] {
                XCTAssertEqual(board.destination(from: shared, index: 0, locked: locked, path: [page]), page)
                XCTAssertEqual(board.destination(from: shared, index: 3, locked: locked, path: [page]), next)
                XCTAssertEqual(
                    board.destination(from: shared, index: 3, locked: locked, longPress: true, path: [page]), previous
                )
            }
            XCTAssertEqual(board.destination(from: shared, index: 0, locked: locked), first)
        }
        XCTAssertNil(board.destination(from: shared, index: 0, locked: true, path: [third]), "No key leads here")
        XCTAssertEqual(board.references(to: shared), [
            FolderReference(page: first, index: 1, isLong: false),
            FolderReference(page: second, index: 2, isLong: true),
        ])
    }

    func testLockedLinksNeedAVisibleKeyAndVisibleContents() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let folder = try board.createFolder(name: "Folder")
        try board.set(key(visible: true, tap: .folder(folder)), at: 1, on: page)
        try board.set(key(visible: true), at: 2, on: page) // Keeps the page on once the link is hidden.
        XCTAssertTrue(board.canEnter(from: page, index: 1, longPress: false, locked: false))
        try board.setPageLocked(page, enabled: true)
        XCTAssertFalse(board.canEnter(from: page, index: 1, longPress: false, locked: true), "Nothing is visible inside")

        try board.set(key(visible: true), at: 4, on: folder)
        XCTAssertTrue(board.canEnter(from: page, index: 1, longPress: false, locked: true))
        XCTAssertFalse(board.canEnter(from: page, index: 1, longPress: true, locked: true))
        XCTAssertFalse(board.canEnter(from: folder, index: 0, longPress: false, locked: false), "Back is not a link")

        try board.set(key(visible: false, tap: .folder(folder)), at: 1, on: page)
        XCTAssertTrue(board.canEnter(from: page, index: 1, longPress: false, locked: false))
        XCTAssertFalse(board.canEnter(from: page, index: 1, longPress: false, locked: true))
        XCTAssertEqual(board.activeLockedStart, page)
        XCTAssertEqual(board.slots(folder, locked: true), blank)
    }

    // MARK: - Climate folders

    func testLockedPresetFolderOpensOnlyFromItsOwnControllableClimate() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let folder = try board.createFolder(name: "Presets", climate: climate(controlLocked: true))
        XCTAssertEqual(board.climateSource(folder), climate(), "The source carries no permission")
        try board.set(presetKey(), at: 1, on: folder)
        try board.set(key(visible: true, tap: .ha(climate(controlLocked: true)), long: .folder(folder)), at: 0, on: page)
        try board.set(key(visible: true), at: 5, on: page) // Keeps the page on without the climate key.
        try board.setPageLocked(page, enabled: true)
        XCTAssertTrue(board.canEnter(from: page, index: 0, longPress: true, locked: true))
        XCTAssertNotNil(board.slots(folder, locked: true)[1])

        let others = [
            key(visible: true, tap: .folder(folder)),
            folderKey(folder),
            key(visible: true, tap: .ha(climate()), long: .folder(folder)),
            key(visible: false, tap: .ha(climate()), long: .folder(folder)),
            key(visible: true, tap: .ha(climate("climate.other", controlLocked: true)), long: .folder(folder)),
            key(visible: true, tap: .ha(climate(server: UUID(), controlLocked: true)), long: .folder(folder)),
        ]
        for (index, other) in others.enumerated() {
            let long = other.longAction != nil
            var shared = board
            try shared.set(other, at: 1, on: page)
            XCTAssertTrue(shared.canEnter(from: page, index: 1, longPress: long, locked: false), "\(index)")
            XCTAssertFalse(shared.canEnter(from: page, index: 1, longPress: long, locked: true), "\(index)")
            XCTAssertNil(shared.destination(from: page, index: 1, locked: true, longPress: long), "\(index)")
            try shared.set(nil, at: 0, on: page)
            XCTAssertEqual(shared.activeLockedStart, page, "\(index)")
            XCTAssertEqual(shared.slots(folder, locked: true), blank, "\(index)")
        }

        try board.set(presetKey(visible: false), at: 1, on: folder)
        XCTAssertFalse(board.canEnter(from: page, index: 0, longPress: true, locked: true), "Nothing is visible inside")
    }

    func testFoldersBehindAClosedPresetFolderStayHiddenWhileLocked() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let presets = try board.createFolder(name: "Presets", climate: climate())
        let inner = try board.createFolder(name: "Inner")
        try board.set(key(visible: true), at: 1, on: inner)
        try board.set(folderKey(inner), at: 1, on: presets)
        try board.set(folderKey(presets), at: 1, on: page)
        try board.set(key(visible: true), at: 5, on: page)
        try board.setPageLocked(page, enabled: true)
        XCTAssertNotNil(board.slots(page, locked: true)[5])
        XCTAssertEqual(board.slots(page)[1]?.visible, false)
        XCTAssertEqual(board.slots(inner, locked: true), blank)

        // A second, open route shows the folder without opening the first one.
        try board.set(folderKey(inner), at: 2, on: page)
        XCTAssertNotNil(board.slots(inner, locked: true)[1])
        XCTAssertEqual(board.slots(presets, locked: true), blank)
        XCTAssertEqual(board.destination(from: inner, index: 0, locked: true), page)
        XCTAssertEqual(board.destination(from: inner, index: 0, locked: true, path: [page]), page)
        XCTAssertNil(board.destination(from: inner, index: 0, locked: true, path: [page, presets]))
        XCTAssertEqual(board.destination(from: inner, index: 0, locked: false, path: [page, presets]), presets)
    }

    func testPresetKeysAreAcceptedOnlyInTheirClimateFolder() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let presets = try board.createFolder(name: "Presets", climate: climate())
        let plain = try board.createFolder(name: "Plain")
        try board.set(presetKey(controlLocked: true), at: 1, on: presets)
        try board.set(key("Lamp", tap: .ha(climate("light.lamp"))), at: 2, on: presets)

        assertRejected(board, .invalidStructure) { try $0.set(self.presetKey(), at: 1, on: page) }
        assertRejected(board, .invalidStructure) { try $0.set(self.presetKey(), at: 1, on: plain) }
        assertRejected(board, .invalidStructure) {
            try $0.set(self.presetKey(climate: "climate.other"), at: 3, on: presets)
        }
        assertRejected(board) { try $0.set(self.presetKey(visible: false, controlLocked: true), at: 3, on: presets) }
        for change in [{ $0.tile.title = "Other" }, { $0.visible = false }] as [(inout Entry) -> Void] {
            var entry = presetKey()
            change(&entry)
            assertRejected(board, .invalidStructure) { try $0.set(entry, at: 3, on: presets) }
        }
        assertRejected(board, .invalidStructure) {
            try $0.set(self.key(visible: true, long: self.presetKey().action), at: 3, on: presets)
        }
        assertRejected(board) { _ = try $0.createFolder(name: "Fan", climate: self.climate("fan.room")) }
    }

    func testEmbeddedPresetsAreConvertedOnlyByImport() throws {
        var binding = climate(controlLocked: true)
        binding.presets[0] = HAPreset(entityID: "scene.cool", title: " Cool ", visible: true, controlLocked: true)
        binding.presets[1] = HAPreset(entityID: "script.dry", title: "Dry")
        XCTAssertTrue(binding.movePreset(from: 1, to: 14))
        var positionsOnly = binding
        positionsOnly.presets = climate().presets
        for embedded in [binding, positionsOnly] {
            let blankBoard = Board(first: [])
            assertRejected(blankBoard, .invalidStructure) {
                try $0.set(self.key("AC", visible: true, tap: .ha(embedded)), at: 0, on: blankBoard.normalStart)
            }
        }

        var board = try legacyBoard([(UUID(), [0: legacyClimate(binding)])])
        let page = board.normalStart
        var location: String?
        try board.importLegacyFolders(location: &location)
        try board.migratePageSettings()
        XCTAssertNoThrow(try tampered(board) { _ in }.validated())
        let folder = try XCTUnwrap(board.folderIDs.first)
        XCTAssertEqual(board.slots(page)[0]?.ha, climate(controlLocked: true))
        XCTAssertEqual(board.slots(page)[0]?.longAction, .folder(folder))
        XCTAssertEqual(board.folderName(folder), "AC")
        let slots = board.slots(folder)
        XCTAssertEqual(slots[14]?.tile, Tile(title: "Cool", symbol: "sparkles", colorIndex: 2))
        XCTAssertEqual(slots[2]?.tile, Tile(title: "Dry", symbol: "play.fill", colorIndex: 2))
        XCTAssertEqual(slots.compactMap { $0 }.count, 3)
        assertRejected(board, .invalidStructure) {
            try $0.set(self.key("AC", visible: true, tap: .ha(binding), long: .folder(folder)), at: 0, on: page)
        }

        // Stored files may no longer embed presets.
        let embedded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(KeyAction.ha(binding)))
        let stored = try tampered(board) { panels in
            var slots = try XCTUnwrap(panels[0]["slots"] as? [Any])
            var entry = try XCTUnwrap(slots[0] as? [String: Any])
            entry["action"] = embedded
            slots[0] = entry
            panels[0]["slots"] = slots
        }
        XCTAssertThrowsError(try stored.validated())
    }

    // MARK: - Structure

    func testLongActionRules() throws {
        var board = Board(first: [])
        let page = board.normalStart
        for long in [KeyAction.nextPage, .obs(.launch), .discord(DiscordBinding(.mute))] {
            try board.set(key(tap: .obs(.record), long: long), at: 0, on: page)
            XCTAssertEqual(board.slots(page)[0]?.longAction, long)
        }
        let hold = KeyAction.discord(DiscordBinding(.talk))
        XCTAssertNoThrow(try board.set(key(tap: hold), at: 1, on: page))
        var next = Entry(tile: key().tile, kind: .next)
        next.longAction = .previousPage
        let invalid = [
            key(tap: hold, long: .nextPage),
            key(tap: .nextPage, long: hold),
            key(long: .ha(climate("light.lamp", controlLocked: true))),
            key(long: .discord(DiscordBinding(.mute, muteWhileLocked: true))),
            key(long: .folder(UUID())),
            key(tap: .folder(page)),
            next,
        ]
        for entry in invalid {
            assertRejected(board) { try $0.set(entry, at: 2, on: page) }
        }
    }

    func testCyclesAndExcessDepthAreRejectedEvenWithoutAPage() throws {
        var board = Board(first: [])
        let page = board.normalStart
        var chain: [UUID] = []
        for index in 0..<8 { chain.append(try board.createFolder(name: "F\(index)")) }
        for (source, target) in zip(chain, chain.dropFirst()) {
            try board.set(key(tap: .folder(target)), at: 1, on: source)
        }
        assertRejected(board) { try $0.set(self.key(long: .folder(chain[0])), at: 2, on: chain[7]) }
        assertRejected(board, .invalidStructure) { try $0.set(self.key(tap: .folder(chain[0])), at: 2, on: chain[0]) }

        // Eight folders fit below a page, whether or not a page leads to them.
        let extra = try board.createFolder(name: "Extra")
        assertRejected(board, .depthLimitExceeded) { try $0.set(self.key(tap: .folder(chain[0])), at: 1, on: extra) }
        assertRejected(board, .depthLimitExceeded) { try $0.set(self.folderKey(nil), at: 2, on: chain[7]) }
        try board.set(folderKey(chain[0]), at: 1, on: page)
        XCTAssertEqual(try board.validated(), board)
    }

    func testDenselySharedFoldersValidateQuickly() throws {
        // 14 links on each of 7 levels make over 100 million routes.
        var board = Board(first: [])
        var target = try board.createFolder(name: "Leaf")
        try board.set(key(visible: true), at: 1, on: target)
        for level in 0..<7 {
            let folder = try board.createFolder(name: "Level \(level)")
            for index in 1..<15 { try board.set(folderKey(target), at: index, on: folder) }
            target = folder
        }
        try board.set(folderKey(target), at: 0, on: board.normalStart)
        XCTAssertEqual(board.slots(board.normalStart)[0]?.visible, true)
        XCTAssertEqual(board.folderIDs.count, 8)
    }

    func testStoredFoldersNeedANameAndABackKey() throws {
        var board = Board(first: [])
        _ = try board.createFolder(name: "Folder")
        XCTAssertNoThrow(try tampered(board) { _ in }.validated())
        XCTAssertThrowsError(try tampered(board) { $0[1]["name"] = nil }.validated())
        XCTAssertThrowsError(try tampered(board) { $0[0]["name"] = "Page" }.validated())
        XCTAssertThrowsError(try tampered(board) { panels in
            var slots = try XCTUnwrap(panels[1]["slots"] as? [Any])
            slots[0] = NSNull()
            panels[1]["slots"] = slots
        }.validated())
    }

    // MARK: - Folder edits

    func testUnlinkedFoldersPersistUntilDeleted() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let folder = try board.createFolder(name: " Same ")
        let other = try board.createFolder(name: "Same")
        XCTAssertEqual([folder, other].map(board.folderName), ["Same", "Same"])
        try board.set(key("Inside"), at: 3, on: folder)
        try board.set(folderKey(other), at: 4, on: folder)
        let decoded = try JSONDecoder().decode(Board.self, from: JSONEncoder().encode(board)).validated()
        XCTAssertEqual(decoded, board)

        try board.set(key(long: .folder(folder)), at: 0, on: page)
        assertRejected(board, .folderInUse) { try $0.deleteFolder(folder) }
        try board.set(nil, at: 0, on: page)
        XCTAssertEqual(board.slots(folder)[3]?.tile.title, "Inside")
        try board.deleteFolder(folder)
        XCTAssertEqual(board.folderIDs, [other], "Folders inside a deleted one are kept")

        try board.renameFolder(other, name: "Renamed")
        XCTAssertEqual(board.folderName(other), "Renamed")
        assertRejected(board) { try $0.renameFolder(other, name: " ") }
        assertRejected(board) { _ = try $0.createFolder(name: "") }
        for id in [page, UUID()] {
            XCTAssertNil(board.folderName(id))
            assertRejected(board, .unknownPage) { try $0.renameFolder(id, name: "X") }
            assertRejected(board, .unknownPage) { try $0.deleteFolder(id) }
            assertRejected(board, .unknownPage) { _ = try $0.duplicateFolder(id, name: "X") }
        }
    }

    func testDuplicateIsDeepDetachedAndKeepsSharing() throws {
        var board = Board(first: [])
        let page = board.normalStart
        let outer = try board.createFolder(name: "Outer")
        let presets = try board.createFolder(name: "Presets", climate: climate())
        try board.set(presetKey(), at: 1, on: presets)
        try board.set(folderKey(presets), at: 1, on: outer)
        try board.set(key(visible: true, tap: .ha(climate(controlLocked: true)), long: .folder(presets)), at: 2, on: outer)
        try board.set(folderKey(outer), at: 0, on: page)

        let before = board
        let copy = try board.duplicateFolder(outer, name: "Copy")
        XCTAssertEqual(board.folderName(copy), "Copy")
        XCTAssertEqual(board.references(to: copy), [])
        let inner = try XCTUnwrap(board.slots(copy)[1]?.child)
        XCTAssertFalse(before.contains(inner))
        XCTAssertEqual(board.slots(copy)[2]?.longAction, .folder(inner))
        XCTAssertEqual(board.folderName(inner), "Presets")
        XCTAssertEqual(board.climateSource(inner), climate())
        XCTAssertEqual(board.slots(inner), board.slots(presets))

        try board.set(nil, at: 1, on: inner)
        for id in [page, outer, presets] { XCTAssertEqual(board.slots(id), before.slots(id)) }
        while ordinaryPanels(board) < 64 { _ = try board.createFolder(name: "Filler") }
        assertRejected(board, .panelLimitExceeded) { _ = try $0.duplicateFolder(outer, name: "X") }
    }

    func testSwapSlots() throws {
        var board = Board(first: ["A", "B"].map { Tile(title: $0, symbol: "star", colorIndex: 0) })
        let page = board.normalStart
        let folder = try board.createFolder(name: "Folder")
        try board.swapSlots(0, 1, on: page)
        try board.swapSlots(0, 5, on: page)
        XCTAssertEqual([0, 1, 5].map { board.slots(page)[$0]?.tile.title }, [nil, "A", "B"])
        try board.swapSlots(0, 14, on: folder)
        XCTAssertEqual(board.slots(folder)[14]?.kind, .back)
        assertRejected(board, .invalidIndex) { try $0.swapSlots(0, 15, on: page) }
        assertRejected(board, .unknownPage) { try $0.swapSlots(0, 1, on: UUID()) }
        assertRejected(board) { try $0.move(from: 1, to: 5, on: page) }
    }

    // MARK: - Importing old boards

    /// Pages and folders as stored before v5, with raw JSON for each key.
    private func legacyBoard(_ panels: [(id: UUID, keys: [Int: [String: Any]])], pages: Int = 1) throws -> Board {
        let stored = panels.map { panel in
            ["id": panel.id.uuidString, "slots": (0..<15).map { panel.keys[$0] ?? NSNull() as Any }] as [String: Any]
        }
        let start = panels[0].id.uuidString
        let object: [String: Any] = [
            "pages": panels.prefix(pages).map(\.id.uuidString), "normalStart": start, "lockedStart": start,
            "usesCommonTiming": false, "panels": stored,
        ]
        return try JSONDecoder().decode(Board.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func legacyKey(_ kind: String, _ fields: [String: Any] = [:], title: String = "Key") -> [String: Any] {
        let tile: [String: Any] = ["title": title, "symbol": "star", "colorIndex": 0]
        let key: [String: Any] = ["tile": tile, "kind": kind, "visible": true]
        return key.merging(fields) { $1 }
    }

    private func legacyClimate(_ binding: HABinding? = nil) throws -> [String: Any] {
        let value = KeyAction.ha(binding ?? climate(controlLocked: true))
        let action = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
        return legacyKey("regular", ["action": action], title: "AC")
    }

    func testImportConvertsTheLargestAndDeepestOldBoards() throws {
        // A climate key on the deepest old level needs one more level for its presets.
        let ac = try legacyClimate()
        let ids = (0..<8).map { _ in UUID() }
        var deep: [(id: UUID, keys: [Int: [String: Any]])] = []
        for (level, id) in ids.enumerated() {
            var keys: [Int: [String: Any]] = level == 0 ? [:] : [0: legacyKey("back")]
            keys[1] = level < 7
                ? legacyKey("folder", ["child": ids[level + 1].uuidString], title: "Level \(level + 1)")
                : ac
            deep.append((id, keys))
        }
        var board = try legacyBoard(deep)
        var location: String?
        try board.importLegacyFolders(location: &location)
        XCTAssertThrowsError(try board.validated(), "What may show while locked is still unknown") {
            XCTAssertEqual($0 as? BoardError, .invalidStructure)
        }
        XCTAssertNil(board.activeLockedStart)
        XCTAssertEqual(board.slots(ids[0], locked: true), blank)
        try board.migratePageSettings()
        XCTAssertEqual(board.activeLockedStart, ids[0])
        XCTAssertEqual(board.lockedPages, [ids[0]])
        XCTAssertEqual(board.folderIDs.count, 8)
        XCTAssertEqual(board.folderName(ids[7]), "Level 7")
        let presets = try XCTUnwrap(board.destination(from: ids[7], index: 1, locked: false, longPress: true))
        XCTAssertEqual(board.climateSource(presets), climate())
        XCTAssertEqual(board.slots(presets).compactMap { $0?.kind }, [.back])
        XCTAssertEqual(try board.validated(), board)

        // Preset folders do not count, but the 64 pages leave no room for an ordinary folder.
        var wide = try legacyBoard((0..<64).map { _ in (UUID(), [0: ac, 1: ac]) }, pages: 64)
        try wide.importLegacyFolders(location: &location)
        try wide.migratePageSettings()
        XCTAssertEqual(wide.lockedPages, [wide.normalStart], "No key leads to the other pages")
        XCTAssertEqual(wide.folderIDs.count, 128, "Equal climates are not merged")
        XCTAssertNoThrow(try wide.set(nil, at: 0, on: wide.normalStart))
        assertRejected(wide, .panelLimitExceeded) { _ = try $0.createFolder(name: "X") }
    }

    func testImportedPresetFoldersLeaveRoomForOrdinaryPanels() throws {
        let ac = try legacyClimate()
        let keys = Dictionary(uniqueKeysWithValues: (0..<15).map { ($0, ac) })
        var location: String?
        var board = try legacyBoard((0..<8).map { _ in (UUID(), keys) }, pages: 8)
        try board.importLegacyFolders(location: &location)
        try board.migratePageSettings()
        XCTAssertEqual(board.folderIDs.count, 120)

        let page = try board.addPage()
        XCTAssertEqual(board.lockedPages, [board.normalStart], "A new page starts hidden")
        _ = try board.createFolder(name: "Plain")
        try board.set(folderKey(nil), at: 0, on: page)
        XCTAssertEqual(ordinaryPanels(board), 11)
        while ordinaryPanels(board) < 64 { _ = try board.createFolder(name: "Filler") }
        assertRejected(board, .panelLimitExceeded) { _ = try $0.addPage() }
        assertRejected(board, .panelLimitExceeded) { _ = try $0.createFolder(name: "X") }
        assertRejected(board, .panelLimitExceeded) { try $0.set(self.folderKey(nil), at: 1, on: page) }
        XCTAssertNoThrow(try board.createFolder(name: "Presets", climate: climate()))

        // 64 pages with 960 preset folders reach the absolute limit.
        var full = try legacyBoard((0..<64).map { _ in (UUID(), keys) }, pages: 64)
        try full.importLegacyFolders(location: &location)
        try full.migratePageSettings()
        XCTAssertEqual(full.pages.count + full.folderIDs.count, 1024)
        assertRejected(full, .panelLimitExceeded) {
            _ = try $0.createFolder(name: "Presets", climate: self.climate())
        }

        // The old format itself still allows only 64 panels.
        var tooMany = try legacyBoard((0..<65).map { _ in (UUID(), [:]) }, pages: 65)
        XCTAssertThrowsError(try tooMany.importLegacyFolders(location: &location)) {
            XCTAssertEqual($0 as? BoardError, .panelLimitExceeded)
        }
    }

    func testImportRejectsStructuresTheOldFormatDidNotAllow() throws {
        let page = UUID(), folder = UUID()
        let link = legacyKey("folder", ["child": folder.uuidString])
        let back = legacyKey("back")
        let cases: [(name: String, panels: [(id: UUID, keys: [Int: [String: Any]])], location: String?)] = [
            ("dangling", [(page, [2: link])], "panels[0].slots[2]"),
            ("shared", [(page, [2: link, 3: link]), (folder, [0: back])], "panels[0].slots[3]"),
            ("cyclic", [(page, [2: link]), (folder, [0: back, 1: link])], "panels[1].slots[1]"),
            ("orphan", [(page, [:]), (folder, [0: back])], nil),
            ("long action", [(page, [2: legacyKey("regular", ["longAction": ["nextPage": [String: Any]()]])])],
             "panels[0].slots[2]"),
        ]
        for item in cases {
            let original = try legacyBoard(item.panels)
            var board = original
            var location: String?
            XCTAssertThrowsError(try board.importLegacyFolders(location: &location), item.name) {
                XCTAssertEqual($0 as? BoardError, .invalidStructure, item.name)
            }
            XCTAssertEqual(location, item.location, item.name)
            XCTAssertEqual(board, original, item.name)
        }
    }
}

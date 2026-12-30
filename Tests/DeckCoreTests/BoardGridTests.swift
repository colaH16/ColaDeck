import Foundation
import XCTest
@testable import DeckCore

/// AC-070, AC-071, AC-072. Synthetic boards, temporary directories and no live devices.
final class BoardGridTests: XCTestCase {
    private func key(_ action: KeyAction? = nil, hold: KeyAction? = nil, visible: Bool = false) -> Entry {
        var key = Entry(tile: Tile(title: "키", symbol: "star", colorIndex: 2), visible: visible)
        key.action = action
        key.longAction = hold
        return key
    }

    func testSeparateInitialValuesCASAndModelMarkers() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let mkURL = folder.appending(path: "board.json")
        let dURL = folder.appending(path: "D200.json")
        let legacy = folder.appending(path: "layout.json")
        let mk = BoardStore(url: mkURL)
        let d = BoardStore(url: dURL, grid: .d200)
        let sample = try mk.load()
        XCTAssertEqual(sample, Board(first: Layout.sample.tiles(.normal)))
        try mk.save(sample, replacing: sample)
        let mkBytes = try Data(contentsOf: mkURL)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: mkBytes) as? [String: Any])
        XCTAssertNil((document["board"] as? [String: Any])?["grid"])
        try Data("broken legacy".utf8).write(to: legacy)
        let fresh = try d.load()
        XCTAssertEqual(fresh, Board(first: [], grid: .d200))
        XCTAssertTrue(try d.isCurrent(fresh))
        var changed = fresh
        try changed.set(key(), at: 14, on: fresh.normalStart)
        XCTAssertThrowsError(try d.save(changed, replacing: sample))
        try d.save(changed, replacing: fresh)
        XCTAssertEqual(try d.load(), changed)
        XCTAssertFalse(try d.isCurrent(fresh))
        XCTAssertThrowsError(try d.save(fresh, replacing: fresh))
        XCTAssertThrowsError(try d.save(sample))
        XCTAssertThrowsError(try BoardStore(url: dURL).load())
        XCTAssertThrowsError(try BoardStore(url: mkURL, grid: .d200).load())
        XCTAssertThrowsError(try BoardStore(url: mkURL, grid: .d200).save(changed))
        let damaged = Data("broken".utf8)
        try damaged.write(to: dURL)
        XCTAssertThrowsError(try d.load())
        XCTAssertThrowsError(try d.save(changed))
        XCTAssertEqual(try Data(contentsOf: dURL), damaged)
        XCTAssertEqual(try Data(contentsOf: mkURL), mkBytes)
        XCTAssertEqual(try mk.load(), sample)
    }

    func testRetentionAffectsNeitherLockGraphNorQueriesButProtectsReferences() throws {
        var board = Board(first: [])
        let root = board.normalStart, page = try board.addPage()
        let folder = try board.createFolder(name: "폴더")
        var shown = key(.nextPage, visible: true)
        shown.serviceDisplay = .codex
        shown.serviceLocked = true
        try board.set(shown, at: 1, on: folder)
        let list = MultiAction(name: "이동", steps: [.init(command: .delay(1)), .init(command: .page(page))])
        try board.saveMulti(list)
        try board.set(key(.folder(folder), hold: .multi(list.id), visible: true), at: 14, on: root)
        try board.set(key(visible: true), at: 0, on: root)
        try board.set(key(visible: true), at: 0, on: page)
        try board.setPageLocked(root, enabled: true)
        try board.setPageLocked(page, enabled: true)
        XCTAssertEqual(board.reachableLockedPages, [root, page])
        var d = try board.forGrid(.d200)
        XCTAssertEqual(d.reachableLockedPages, [root])
        XCTAssertEqual(d.lockableKeyCount(root), 1)
        XCTAssertEqual(d.slots(root).count, 15)
        XCTAssertEqual(d.activeSlots(root).count, 14)
        XCTAssertNil(d.slots(root, locked: true)[14])
        XCTAssertNil(d.parent(of: folder))
        XCTAssertNil(d.multiDestination(from: root, action: list.id))
        for locked in [false, true] {
            XCTAssertNil(d.destination(from: root, index: 14, locked: locked))
            XCTAssertFalse(d.canEnter(from: root, index: 14, longPress: false, locked: locked))
            XCTAssertFalse(d.hasPageExit(root, locked: locked))
            XCTAssertTrue(d.quotaAccounts(locked: locked).isEmpty)
        }
        XCTAssertEqual(d.references(to: folder).map(\.index), [14])
        XCTAssertEqual(d.multiReferences(to: list.id).map(\.index), [14])
        XCTAssertThrowsError(try d.deleteFolder(folder))
        XCTAssertThrowsError(try d.deleteMulti(list.id))
        XCTAssertEqual(try d.forGrid(.mk2), board)
        try d.move(from: 14, to: 13, on: root)
        XCTAssertEqual(d.reachableLockedPages, [root, page])
        XCTAssertEqual(d.quotaAccounts(locked: true), [.codex])
        XCTAssertEqual(d.multiDestination(from: root, action: list.id), page)
        try d.move(from: 1, to: 14, on: folder)
        XCTAssertEqual(d.reachableLockedPages, [root])
        XCTAssertTrue(d.quotaAccounts(locked: false).isEmpty)
        XCTAssertNil(d.slots(folder, locked: true)[14])
        XCTAssertEqual(d.slots(folder)[14], shown)
        XCTAssertEqual(d.grid, .d200)
    }

    func testFolderVisibilityDoesNotDependOnRetainedSlotAndBackMustStayReachable() throws {
        var board = Board(first: [], grid: .d200)
        let folder = try board.createFolder(name: "폴더")
        var link = key()
        link.kind = .folder
        link.child = folder
        try board.set(link, at: 0, on: board.normalStart)
        try board.set(key(visible: true), at: 14, on: folder)
        XCTAssertEqual(board.lockableKeyCount(board.normalStart), 0)
        XCTAssertThrowsError(try board.setPageLocked(board.normalStart, enabled: true))
        let original = board
        XCTAssertThrowsError(try board.swapSlots(0, 14, on: folder))
        XCTAssertEqual(board, original)
        var mk = try board.forGrid(.mk2)
        XCTAssertEqual(mk.lockableKeyCount(mk.normalStart), 1)
        try mk.swapSlots(0, 14, on: folder)
        XCTAssertThrowsError(try mk.forGrid(.d200))
        XCTAssertThrowsError(try board.copyKey(from: mk, panel: mk.normalStart, index: 0, to: board.normalStart, at: 1))
        XCTAssertEqual(board, original)
    }

    func testIndependentSharedDependencyCopiesInBothDirections() throws {
        for grid in DeckGrid.allCases {
            var source = Board(first: [], grid: grid)
            var target = Board(first: [], grid: grid == .mk2 ? .d200 : .mk2)
            let shared = try source.createFolder(name: "공용")
            let nested = try source.createFolder(name: "안쪽")
            _ = try source.createFolder(name: "미사용")
            let launch = MultiStep(command: .local(.app("/Example.app"), wait: true))
            let chord = ShortcutChord(keyCode: 0, modifiers: .command)
            var list = MultiAction(name: "목록", steps: [
                launch, .init(command: .shortcut(chord, openedBy: launch.id)), .init(command: .folder(nested))
            ])
            list.requiresTargetPreflight = true
            try source.saveMulti(list)
            try source.set(key(.multi(list.id), hold: .folder(nested)), at: 14, on: shared)
            var visible = key(.quota(QuotaBinding(.codex, allowLocked: true)), visible: true)
            visible.serviceDisplay = .codex
            visible.serviceLocked = true
            try source.set(visible, at: 1, on: nested)
            var first = key(.folder(shared), hold: .multi(list.id), visible: true)
            first.appBackground = AppBackground(target: AppTarget(path: "/Example.app", bundleID: "test.app",
                                                                 identity: "fixture"))
            try source.set(first, at: 14, on: source.normalStart)
            let original = source
            try target.copyKey(from: source, panel: source.normalStart, index: 14, to: target.normalStart, at: 14)
            let clone = try XCTUnwrap(target.slots(target.normalStart)[14])
            XCTAssertEqual(clone.tile, first.tile)
            XCTAssertEqual(clone.appBackground, first.appBackground)
            XCTAssertFalse(clone.visible)
            let copy = try XCTUnwrap(target.multis.first)
            XCTAssertEqual(target.multis.count, 1)
            XCTAssertEqual(target.folderIDs.count, 2)
            XCTAssertTrue(Set(target.folderIDs).isDisjoint(with: source.folderIDs))
            XCTAssertNotEqual(copy.id, list.id)
            XCTAssertEqual(copy.name, list.name)
            XCTAssertEqual(copy.requiresTargetPreflight, true)
            XCTAssertNotEqual(copy.steps[0].id, launch.id)
            XCTAssertEqual(copy.steps[1].command, .shortcut(chord, openedBy: copy.steps[0].id))
            XCTAssertEqual(clone.longAction, .multi(copy.id))
            let newShared = try XCTUnwrap(target.folderIDs.first { target.folderName($0) == "공용" })
            let newNested = try XCTUnwrap(copy.folder)
            XCTAssertEqual(clone.action, .folder(newShared))
            XCTAssertEqual(target.slots(newShared)[14]?.action, .multi(copy.id))
            XCTAssertEqual(target.slots(newShared)[14]?.longAction, .folder(newNested))
            XCTAssertEqual(target.slots(newNested)[1]?.action, .quota(QuotaBinding(.codex)))
            XCTAssertNil(target.slots(newNested)[1]?.serviceLocked)
            try target.renameFolder(newNested, name: "독립")
            XCTAssertEqual(source, original)
        }
    }

    func testFixedPageDeepInsideAFolderFailsWithoutAPartialCopy() throws {
        var source = Board(first: [])
        let root = source.normalStart
        let outer = try source.createFolder(name: "바깥")
        let inner = try source.createFolder(name: "안쪽")
        let fixed = MultiAction(name: "이동", steps: [.init(command: .delay(1)), .init(command: .page(root))])
        try source.saveMulti(fixed)
        try source.set(key(.multi(fixed.id)), at: 14, on: inner)
        try source.set(key(.folder(inner)), at: 1, on: outer)
        try source.set(key(.folder(outer)), at: 0, on: root)
        var target = Board(first: [], grid: .d200)
        XCTAssertEqual(target.normalStart, root)
        let before = target
        XCTAssertThrowsError(try target.copyKey(from: source, panel: root, index: 0, to: root, at: 0)) {
            XCTAssertEqual($0 as? BoardError, .unknownPage)
        }
        XCTAssertEqual(target, before)
    }

    func testEachPasteOwnsItsDependencies() throws {
        var source = Board(first: [])
        let root = source.normalStart
        let folder = try source.createFolder(name: "공용")
        try source.set(key(.folder(folder), hold: .folder(folder)), at: 0, on: root)
        var target = Board(first: [], grid: .d200)
        for slot in [0, 14] {
            try target.copyKey(from: source, panel: root, index: 0, to: root, at: slot)
        }
        XCTAssertEqual(target.folderIDs.count, 2)
        for id in target.folderIDs {
            // Both gestures of one copy still share one folder.
            XCTAssertEqual(target.references(to: id).count, 2)
            XCTAssertEqual(Set(target.references(to: id).map(\.index)).count, 1)
        }
    }

    func testMissingPageInKeyGraphAndPanelLimitLeaveDestinationUnchanged() throws {
        var source = Board(first: [])
        let root = source.normalStart
        let fixed = MultiAction(name: "이동", steps: [.init(command: .delay(1)), .init(command: .page(root))])
        try source.saveMulti(fixed)
        try source.set(key(.multi(fixed.id)), at: 0, on: root)
        let folder = try source.createFolder(name: "폴더")
        try source.set(key(.folder(folder)), at: 1, on: root)
        var target = Board(first: [], grid: .d200)
        XCTAssertEqual(target.normalStart, root)
        for _ in 1..<64 { _ = try target.addPage() }
        let before = target
        for index in [-1, 0, 1, 2, 15] {
            XCTAssertThrowsError(try target.copyKey(from: source, panel: root, index: index, to: root, at: 0))
            XCTAssertEqual(target, before)
        }
    }
}

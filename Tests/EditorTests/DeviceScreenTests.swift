import DeckCore
import Foundation
import XCTest
@testable import ColaDeck

// AC-002/004: navigation is independent of the editor and of the last session.
final class DeviceScreenTests: XCTestCase {
    private let tile = Tile(title: "예시", symbol: "star", colorIndex: 1)

    func testSeparateDefaultsOnEveryTransition() throws {
        var board = Board(first: [tile])
        let first = board.normalStart
        let second = try board.addPage()
        let third = try board.addPage()
        try board.setStart(third, locked: false)
        for page in board.pages {
            try board.set(Entry(tile: tile, kind: .next), at: 14, on: page)
            try board.setPageLocked(page, enabled: true)
        }
        try board.setStart(second, locked: true)
        var live = DeviceScreen()
        live.transition(to: .unlocked, board: board)
        XCTAssertEqual(live.page, third)
        XCTAssertTrue(live.press([14], board: board))
        XCTAssertEqual(live.page, first)
        live.transition(to: .locked, board: board)
        XCTAssertEqual(live.page, second)
        XCTAssertTrue(live.press([14], board: board))
        XCTAssertTrue(live.press([14], board: board))
        XCTAssertEqual(live.page, first)
        XCTAssertNil(live.entries[0])
        XCTAssertFalse(live.press([0], board: board))
        live.transition(to: .unknown, board: board)
        XCTAssertTrue(live.entries.allSatisfy { $0 == nil })
        XCTAssertFalse(live.press([14], board: board))
        live.transition(to: .unlocked, board: board)
        XCTAssertEqual(live.page, third)
    }

    func testFolderRevocationAndBack() throws {
        var board = Board(first: [])
        let home = board.lockedStart
        try board.set(Entry(tile: tile, kind: .folder), at: 3, on: home)
        let child = try XCTUnwrap(board.slots(home)[3]?.child)
        try board.set(Entry(tile: tile, visible: true), at: 7, on: child)
        try board.setPageLocked(home, enabled: true)
        var live = DeviceScreen()
        live.transition(to: .locked, board: board)
        XCTAssertTrue(live.press([3], board: board))
        XCTAssertEqual(live.page, child)
        XCTAssertTrue(live.press([0], board: board))
        XCTAssertEqual(live.page, home)
        XCTAssertTrue(live.press([3], board: board))
        try board.set(Entry(tile: tile), at: 7, on: child)
        live.refresh(board)
        XCTAssertNil(live.page) // The last visible key is gone.
        XCTAssertNil(live.entries[3])
    }

    private func key(_ tap: KeyAction?, long: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: tile, visible: true)
        entry.action = tap
        entry.longAction = long
        return entry
    }

    func testLockedFrameRejectsLateValuesAfterDisclosureIsRevoked() throws {
        var board = Board(first: [])
        let page = board.normalStart
        var sensor = key(nil)
        sensor.display = KeyDisplay(kind: .sensor, serverID: UUID(), entityID: "sensor.room", showLocked: true)
        var service = key(nil)
        service.serviceDisplay = .recording
        service.serviceLocked = true
        try board.set(sensor, at: 0, on: page)
        try board.set(service, at: 1, on: page)
        try board.setPageLocked(page, enabled: true)
        var live = DeviceScreen()
        live.transition(to: .locked, board: board)
        XCTAssertNotNil(live.display(at: 0, board: board))
        XCTAssertEqual(live.service(at: 1, board: board), .recording)

        sensor.display?.showLocked = false
        service.serviceLocked = false
        try board.set(sensor, at: 0, on: page)
        try board.set(service, at: 1, on: page)
        XCTAssertNil(live.display(at: 0, board: board))
        XCTAssertNil(live.service(at: 1, board: board))
    }

    func testSharedFolderReturnsToTheKeyThatOpenedIt() throws {
        var board = Board(first: [])
        let first = board.normalStart
        let second = try board.addPage()
        let outer = try board.createFolder(name: "바깥")
        let inner = try board.createFolder(name: "안쪽")
        try board.set(key(.folder(outer)), at: 1, on: first)
        try board.set(key(.nextPage), at: 14, on: first)
        try board.set(key(.nextPage, long: .folder(outer)), at: 2, on: second)
        try board.set(key(.folder(inner)), at: 3, on: outer)
        try board.set(key(.nextPage), at: 4, on: inner)

        var live = DeviceScreen()
        live.transition(to: .unlocked, board: board)
        XCTAssertTrue(live.press([14], board: board))
        XCTAssertEqual(live.page, second)
        XCTAssertFalse(live.press([2], board: board), "A key with a long press waits for its release")
        XCTAssertTrue(live.open(2, longPress: true, board: board))
        XCTAssertTrue(live.press([3], board: board))
        XCTAssertEqual(live.page, inner)
        XCTAssertEqual(live.path, [.init(page: second, index: 2, longPress: true),
                                   .init(page: outer, index: 3, longPress: false)])
        XCTAssertTrue(live.press([0], board: board))
        XCTAssertEqual(live.page, outer)
        XCTAssertTrue(live.press([0], board: board))
        XCTAssertEqual(live.page, second)
        XCTAssertTrue(live.path.isEmpty)

        // Page keys inside a folder continue from the page the user came from.
        XCTAssertTrue(live.open(2, longPress: true, board: board))
        XCTAssertTrue(live.press([3], board: board))
        XCTAssertTrue(live.press([4], board: board))
        XCTAssertEqual(live.page, first)
        XCTAssertTrue(live.path.isEmpty)
    }

    // AC-043, AC-048. A previously open root cannot linger after its last incoming edge disappears.
    func testRefreshRevokesUnreachableRootAndBlacksOutWithoutStart() throws {
        var board = Board(first: [])
        let first = board.normalStart
        let hidden = try board.addPage()
        let last = try board.addPage()
        for id in [first, hidden, last] { try board.set(key(.nextPage), at: 0, on: id) }
        try board.setPageLocked(first, enabled: true)
        try board.setPageLocked(last, enabled: true)
        var live = DeviceScreen()
        live.transition(to: .locked, board: board)
        XCTAssertTrue(live.press([0], board: board))
        XCTAssertEqual(live.page, last)
        try board.set(key(nil), at: 0, on: first)
        XCTAssertFalse(live.press([0], board: board))
        live.refresh(board)
        XCTAssertEqual(live.page, first)
        try board.setLockedStart(nil)
        live.refresh(board)
        XCTAssertNil(live.page)
        XCTAssertTrue(live.entries.allSatisfy { $0 == nil })
        XCTAssertFalse(live.press([0], board: board))
        try board.set(key(.nextPage), at: 0, on: first)
        live.transition(to: .unlocked, board: board)
        XCTAssertTrue(live.press([0], board: board))
        XCTAssertEqual(live.page, hidden)
    }

    func testChordDoesNotNavigate() throws {
        var board = Board(first: [])
        let home = board.normalStart
        let second = try board.addPage()
        let folder = try board.createFolder(name: "폴더")
        try board.set(key(.folder(folder)), at: 1, on: home)
        try board.set(key(.nextPage), at: 14, on: home)
        var live = DeviceScreen()
        live.transition(to: .unlocked, board: board)
        for index in [1, 14] {
            XCTAssertFalse(live.press([index], physical: [index, 5], board: board))
            XCTAssertFalse(live.press([], physical: [index], board: board), "Releasing the other key is not a press")
            XCTAssertEqual(live.page, home)
        }

        // Key 5 was held and its release was never reported on its own.
        var gate = KeyGate()
        let visible: Set<Int> = [1, 5, 14]
        _ = gate.accept([5], visible: visible)
        let down = gate.accept([14], visible: visible)
        XCTAssertTrue(live.press(down, physical: gate.held, board: board))
        XCTAssertEqual(live.page, second)
    }

    func testEditToAnyStepReturnsToStart() throws {
        var board = Board(first: [])
        let home = board.normalStart
        let outer = try board.createFolder(name: "바깥")
        let inner = try board.createFolder(name: "안쪽")
        try board.set(key(.folder(outer)), at: 1, on: home)
        try board.set(key(.folder(inner)), at: 2, on: outer)
        var live = DeviceScreen()
        live.transition(to: .unlocked, board: board)
        XCTAssertTrue(live.press([1], board: board))
        XCTAssertTrue(live.press([2], board: board))
        try board.set(key(nil), at: 9, on: inner)
        live.refresh(board)
        XCTAssertEqual(live.page, inner)
        try board.swapSlots(1, 5, on: home)
        XCTAssertFalse(live.press([0], board: board))
        live.refresh(board)
        XCTAssertEqual(live.page, home)
        XCTAssertTrue(live.path.isEmpty)
    }

    // AC-002, AC-006: a locked preset needs the climate key that permits it.
    func testLockedPresetsRequireTheClimateKey() throws {
        var board = Board(first: [])
        let home = board.normalStart
        var climate = HABinding(serverID: UUID(), entityID: "climate.room", controlLocked: true)
        let folder = try board.createFolder(name: "방", climate: climate)
        for (index, allowed) in [(1, true), (2, false)] {
            let item = HAPreset(entityID: "scene.cool", title: tile.title, visible: true, controlLocked: allowed)
            let preset = ClimatePreset(serverID: climate.serverID, climateID: climate.entityID, item: item)
            try board.set(key(.preset(preset)), at: index, on: folder)
        }
        try board.set(key(.ha(climate), long: .folder(folder)), at: 3, on: home)
        try board.set(key(.folder(folder)), at: 4, on: home)
        try board.setPageLocked(home, enabled: true)

        var live = DeviceScreen()
        live.transition(to: .unlocked, board: board)
        XCTAssertFalse(live.isFolderBlocked(4, board: board))
        XCTAssertTrue(live.press([4], board: board))
        for index in [1, 2] {
            let route = try XCTUnwrap(live.presetBinding(at: index, board: board))
            XCTAssertEqual(route.binding.target(preset: 0, locked: false, visible: route.visible), "scene.cool")
        }

        live.transition(to: .locked, board: board)
        XCTAssertEqual(live.page, home)
        XCTAssertTrue(live.path.isEmpty)
        XCTAssertTrue(live.isFolderBlocked(4, board: board))
        XCTAssertFalse(live.press([4], board: board))
        XCTAssertTrue(live.open(3, longPress: true, board: board))
        XCTAssertEqual(live.page, folder)
        let route = try XCTUnwrap(live.presetBinding(at: 1, board: board))
        XCTAssertEqual(route.binding.target(preset: 0, locked: true, visible: route.visible), "scene.cool")
        XCTAssertNil(live.presetBinding(at: 2, board: board)?.binding)

        climate.controlLocked = false
        try board.set(key(.ha(climate), long: .folder(folder)), at: 3, on: home)
        XCTAssertNil(live.presetBinding(at: 1, board: board)?.binding)
        live.refresh(board)
        XCTAssertEqual(live.page, home)
        XCTAssertFalse(live.open(3, longPress: true, board: board))
    }
}

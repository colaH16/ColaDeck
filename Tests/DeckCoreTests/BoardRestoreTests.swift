import Foundation
import XCTest
@testable import DeckCore

/// AC-058 · Restore comparisons are pure. No local target is opened.
final class BoardRestoreTests: XCTestCase {
    private let tile = Tile(title: "Key", symbol: "", colorIndex: 0)

    private func key(_ action: KeyAction, hold: KeyAction? = nil, visible: Bool = false) -> Entry {
        var entry = Entry(tile: tile, visible: visible)
        entry.action = action
        entry.longAction = hold
        return entry
    }

    func testAppendIndependentSharedGraphAndRemapStepIDs() throws {
        var backup = Board(first: [])
        let first = backup.normalStart, second = try backup.addPage()
        let shared = try backup.createFolder(name: "Folder"), nested = try backup.createFolder(name: "Nested")
        _ = try backup.createFolder(name: "Unused")
        let launch = MultiStep(command: .local(.app("/Example.app"), wait: true))
        let chord = ShortcutChord(keyCode: 0, modifiers: .command)
        let list = MultiAction(name: "Open", steps: [
            launch, MultiStep(command: .shortcut(chord, openedBy: launch.id)), MultiStep(command: .folder(nested))
        ])
        try backup.saveMulti(list)
        try backup.saveMulti(MultiAction(name: "Unused", steps: list.steps))
        try backup.renamePage(first, to: "Desk")
        try backup.set(key(.multi(list.id)), at: 1, on: shared)
        try backup.set(key(.folder(shared), hold: .multi(list.id)), at: 2, on: first)
        var folder = Entry(tile: tile, kind: .folder)
        folder.child = shared
        try backup.set(folder, at: 3, on: second)
        try backup.set(key(.nextPage), at: 1, on: nested)
        var current = Board(first: [])
        try current.renamePage(current.normalStart, to: "DESK")
        let old = try current.createFolder(name: "Folder")
        // AC-058 exercises a subset. AC-082 covers all-page imports, including unused definitions.
        _ = try backup.addPage()
        current.timing.recognition = 42
        let preview = try BoardRestore.plan(current: current, backup: backup, pages: [second, first], trusted: true)
        let board = preview.board
        XCTAssertEqual(board.normalStart, current.normalStart)
        XCTAssertEqual(board.timing, current.timing)
        XCTAssertEqual(board.pages.count, 3)
        XCTAssertEqual(board.pageName(board.pages[1]), "Desk (2)")
        XCTAssertEqual(board.folderIDs.count, 3)
        XCTAssertEqual(board.multis.count, 1)
        let copy = try XCTUnwrap(board.slots(board.pages[2])[3]?.child)
        XCTAssertFalse([old, shared].contains(copy))
        XCTAssertEqual(board.slots(board.pages[1])[2]?.action, .folder(copy))
        let copied = try XCTUnwrap(board.multis.first)
        XCTAssertNotEqual(copied.id, list.id)
        XCTAssertNotEqual(copied.steps[0].id, launch.id)
        XCTAssertEqual(copied.steps[1].command, .shortcut(chord, openedBy: copied.steps[0].id))
        XCTAssertEqual(board.slots(copy)[1]?.action, .multi(copied.id))
        XCTAssertEqual(board.slots(board.pages[1])[2]?.longAction, .multi(copied.id))
        let end = try XCTUnwrap(copied.folder)
        XCTAssertNotEqual(end, nested)
        XCTAssertEqual(board.slots(end)[1]?.action, .nextPage)
        XCTAssertEqual(try board.validated(), board)
    }

    func testMissingPageExcludesWholeListAndCannotEnableDefaultHold() throws {
        var backup = Board(first: [])
        let second = try backup.addPage()
        let list = MultiAction(name: "List", steps: [
            MultiStep(command: .obs(.startRecord)), MultiStep(command: .page(backup.normalStart))
        ])
        try backup.saveMulti(list)
        try backup.set(key(.obs(.record), hold: .multi(list.id)), at: 1, on: second)
        let current = Board(first: [])
        let plan = try BoardRestore.plan(current: current, backup: backup, pages: [second], trusted: true)
        XCTAssertTrue(plan.board.multis.isEmpty)
        let entry = try XCTUnwrap(plan.board.slots(plan.board.pages[1])[1])
        XCTAssertNil(entry.longAction)
        XCTAssertTrue(entry.suppressDefaultLong)
        XCTAssertTrue(plan.warnings.contains { $0.contains("List") })
        let all = try BoardRestore.plan(current: current, backup: backup, pages: Set(backup.pages), trusted: true)
        XCTAssertEqual(all.board.multis.first?.destination, all.board.pages[1])
    }

    func testFanRestoreKeepsArtworkButOnlyTrustedBackupsRestoreLiveBindings() throws {
        var backup = Board(first: [])
        let page = backup.normalStart, server = UUID()
        var fan = key(.ha(HABinding(serverID: server, entityID: "fan.desk")),
                      hold: .ha(HABinding(serverID: server, entityID: "switch.socket")))
        fan.tile = Tile(title: "Fan", symbol: "fan.fill", colorIndex: 0)
        fan.display = KeyDisplay(kind: .sensor, serverID: server, entityID: "sensor.speed")
        try backup.set(fan, at: 0, on: page)
        for trusted in [true, false] {
            let plan = try BoardRestore.plan(current: Board(first: []), backup: backup, pages: nil, trusted: trusted)
            let restored = try XCTUnwrap(plan.board.slots(page)[0])
            XCTAssertEqual(restored.tile, fan.tile)
            XCTAssertEqual(restored.action, trusted ? fan.action : nil)
            XCTAssertEqual(restored.longAction, trusted ? fan.longAction : nil)
            XCTAssertEqual(restored.display, trusted ? fan.display : nil)
            XCTAssertEqual(restored.importIssue, trusted ? nil : .unapproved)
            XCTAssertEqual(backup.slots(page)[0], fan)
        }
    }

    func testForeignBackupCannotGrantOrRunExternalActions() throws {
        var backup = Board(first: [])
        let page = backup.normalStart
        let list = MultiAction(name: "List", steps: [
            MultiStep(command: .delay(3)), MultiStep(command: .local(.file("/Example"), wait: false))
        ])
        try backup.saveMulti(list)
        var entry = key(.multi(list.id), hold: .discord(DiscordBinding(.mute, muteWhileLocked: true)), visible: true)
        entry.serviceDisplay = .codex
        entry.serviceLocked = true
        try backup.set(entry, at: 0, on: page)
        try backup.set(key(.local(.url("https://example.com"))), at: 1, on: page)
        try backup.setPageLocked(page, enabled: true)
        let plan = try BoardRestore.plan(current: Board(first: []), backup: backup, pages: nil, trusted: false,
                                         allowDisplay: true, allowDynamic: true, allowExecution: true)
        XCTAssertNil(plan.board.activeLockedStart)
        XCTAssertTrue(plan.board.multis.isEmpty)
        for index in 0...1 {
            let restored = try XCTUnwrap(plan.board.slots(page)[index])
            XCTAssertNil(restored.action)
            XCTAssertNil(restored.longAction)
            XCTAssertEqual(restored.importIssue, .unapproved)
            XCTAssertNil(restored.effectiveService)
            XCTAssertFalse(restored.visible)
        }
    }

    func testIndependentApprovalAndSameTargetPreservation() throws {
        var backup = Board(first: [])
        let page = backup.normalStart, server = UUID()
        var entry = key(.ha(HABinding(serverID: server, entityID: "light.a", controlLocked: true)), visible: true)
        entry.homeStatusLocked = true
        try backup.set(entry, at: 0, on: page)
        try backup.setPageLocked(page, enabled: true)
        let same = try BoardRestore.plan(current: backup, backup: backup, pages: nil, trusted: true)
        XCTAssertEqual(same.board, backup)
        XCTAssertTrue(same.executionChanges.isEmpty && same.displayChanges.isEmpty && same.dynamicChanges.isEmpty)
        var current = backup
        entry.ha = HABinding(serverID: server, entityID: "light.b", controlLocked: true)
        entry.homeStatusLocked = true
        try current.set(entry, at: 0, on: page)
        for dynamic in [false, true] {
            for execute in [false, true] {
                let plan = try BoardRestore.plan(current: current, backup: backup, pages: nil, trusted: true,
                                                 allowDynamic: dynamic, allowExecution: execute)
                let restored = try XCTUnwrap(plan.board.slots(page, locked: true)[0])
                XCTAssertEqual(restored.homeStatusLocked, dynamic)
                XCTAssertEqual(restored.ha?.controlLocked, execute)
                XCTAssertEqual(plan.dynamicChanges.count, 1)
                XCTAssertEqual(plan.executionChanges.count, 1)
            }
        }
    }

    func testAdditionalEntranceDoesNotInheritSharedGrants() throws {
        var current = Board(first: [])
        let page = current.normalStart, outer = try current.createFolder(name: "A")
        let inner = try current.createFolder(name: "B")
        try current.set(key(.folder(outer), visible: true), at: 1, on: page)
        try current.set(key(.folder(inner), visible: true), at: 1, on: outer)
        try current.set(key(.discord(DiscordBinding(.mute, muteWhileLocked: true)), visible: true), at: 1, on: inner)
        try current.setPageLocked(page, enabled: true)
        var backup = current
        try backup.set(key(.folder(outer), visible: true), at: 2, on: page)
        let plan = try BoardRestore.plan(current: current, backup: backup, pages: nil, trusted: true,
                                         allowDisplay: true, allowExecution: true)
        XCTAssertEqual(plan.board.slots(inner)[1]?.discord?.muteWhileLocked, false)
        XCTAssertFalse(plan.executionChanges.isEmpty)
        XCTAssertFalse(plan.dynamicChanges.isEmpty)
    }

    func testIdenticalHiddenSensorGrantCannotBecomeVisibleWithoutApproval() throws {
        var current = Board(first: [])
        let page = current.normalStart
        var sensor = Entry(tile: tile)
        sensor.display = KeyDisplay(kind: .sensor, serverID: UUID(), entityID: "sensor.a", showLocked: true)
        try current.set(sensor, at: 0, on: page)
        try current.set(key(.nextPage, visible: true), at: 1, on: page)
        try current.setPageLocked(page, enabled: true)
        XCTAssertEqual(try BoardRestore.plan(current: current, backup: current, pages: nil, trusted: true).board, current)
        var backup = current
        sensor.visible = true
        try backup.set(sensor, at: 0, on: page)
        let plan = try BoardRestore.plan(current: current, backup: backup, pages: nil, trusted: true,
                                         allowDisplay: true)
        XCTAssertEqual(plan.board.slots(page, locked: true)[0]?.display?.showLocked, false)
        XCTAssertEqual(plan.dynamicChanges.count, 1)
    }

    func testPresetFolderKeepsItsBindingAndCopiedPageStaysOff() throws {
        var backup = Board(first: [])
        let page = backup.normalStart
        let climate = HABinding(serverID: UUID(), entityID: "climate.room", controlLocked: true)
        let folder = try backup.createFolder(name: "Presets", climate: climate)
        let preset = ClimatePreset(serverID: climate.serverID, climateID: climate.entityID,
                                   item: HAPreset(entityID: "scene.a", title: tile.title,
                                                  visible: true, controlLocked: true))
        try backup.set(key(.preset(preset), visible: true), at: 1, on: folder)
        try backup.set(key(.ha(climate), hold: .folder(folder), visible: true), at: 0, on: page)
        try backup.setPageLocked(page, enabled: true)
        let plan = try BoardRestore.plan(current: backup, backup: backup, pages: [page], trusted: true,
                                         allowDisplay: true, allowDynamic: true, allowExecution: true)
        XCTAssertEqual(plan.board.lockedPages, [page])
        XCTAssertEqual(plan.board.activeLockedStart, page)
        let copied = try XCTUnwrap(plan.board.folderIDs.first { $0 != folder })
        XCTAssertEqual(plan.board.climateSource(copied), backup.climateSource(folder))
        XCTAssertEqual(plan.board.slots(copied)[1]?.action, .preset(preset))
        let sanitized = try BoardRestore.plan(current: Board(first: []), backup: backup, pages: nil, trusted: true)
        XCTAssertFalse(try XCTUnwrap(sanitized.board.slots(folder)[1]).visible)
        XCTAssertNil(sanitized.board.activeLockedStart)
        XCTAssertEqual(try sanitized.board.validated(), sanitized.board)
    }

    func testSettingsOnlyAndPanelLimit() throws {
        var current = Board(first: [])
        for _ in 1..<64 { _ = try current.addPage() }
        let backup = Board(first: [tile])
        let plan = try BoardRestore.plan(current: current, backup: backup, pages: [], trusted: false)
        XCTAssertEqual(plan.board, current)
        XCTAssertThrowsError(try BoardRestore.plan(current: current, backup: backup, pages: [UUID()], trusted: true)) {
            XCTAssertEqual($0 as? BoardError, .unknownPage)
        }
        XCTAssertThrowsError(try BoardRestore.plan(current: current, backup: backup, pages: [backup.normalStart], trusted: true)) {
            XCTAssertEqual($0 as? BoardError, .panelLimitExceeded)
        }
    }
}

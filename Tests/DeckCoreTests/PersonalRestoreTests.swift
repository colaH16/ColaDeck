import Foundation
import XCTest
@testable import DeckCore

/// A backup from another Mac that the user proved or claimed to own. Plans are pure; nothing is opened.
final class PersonalRestoreTests: XCTestCase {
    /// Two pages, a climate with presets, a shared folder, and a folder and a list that no key uses.
    private struct Fixture {
        let home = UUID(), cabin = UUID()
        var board = Board(first: [])
        let desk: UUID, bedroom: UUID, presets: UUID, shared: UUID, spare: UUID
        let evening: MultiAction, goToBed: MultiAction, unused: MultiAction

        init() throws {
            let climate = HABinding(serverID: home, entityID: "climate.living", controlLocked: true)
            desk = board.normalStart
            bedroom = try board.addPage()
            try board.renamePage(desk, to: "책상")
            try board.renamePage(bedroom, to: "침실")
            presets = try board.createFolder(name: "에어컨", climate: climate)
            shared = try board.createFolder(name: "조명")
            spare = try board.createFolder(name: "보관")

            let music = AppTarget(path: "/Applications/Music.app", bundleID: "com.apple.Music", identity: "digest")
            evening = MultiAction(name: "저녁", steps: [
                MultiStep(command: .local(.openApp(music), wait: true)),
                MultiStep(command: .ha(cabin, "light.porch", .on)),
                MultiStep(command: .folder(shared))
            ])
            goToBed = MultiAction(name: "취침", steps: [
                MultiStep(command: .delay(5)), MultiStep(command: .page(bedroom))
            ])
            unused = MultiAction(name: "외출", steps: [
                MultiStep(command: .ha(home, "switch.heater", .off)), MultiStep(command: .page(bedroom))
            ])
            for list in [evening, goToBed, unused] { try board.saveMulti(list) }

            func key(_ title: String, _ action: KeyAction?, hold: KeyAction? = nil) -> Entry {
                var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 0), visible: true)
                entry.action = action
                entry.longAction = hold
                return entry
            }
            let cool = HAPreset(entityID: "scene.cool", title: "냉방", visible: true, controlLocked: true)
            try board.set(key("냉방", .preset(ClimatePreset(serverID: home, climateID: "climate.living", item: cool))),
                          at: 1, on: presets)
            try board.set(key("침실등", .ha(HABinding(serverID: cabin, entityID: "light.bedroom", controlLocked: true))),
                          at: 1, on: shared)
            var humidity = key("습도", nil)
            humidity.display = KeyDisplay(kind: .humidity, serverID: cabin, entityID: "sensor.humidity", showLocked: true)
            try board.set(humidity, at: 1, on: spare)

            var cooler = key("에어컨", .ha(climate), hold: .folder(presets))
            cooler.homeStatusLocked = true
            cooler.display = KeyDisplay(kind: .temperature, serverID: home, entityID: "climate.living",
                                        attribute: "current_temperature", showLocked: true)
            try board.set(cooler, at: 0, on: desk)
            var mute = key("음소거", .discord(DiscordBinding(.mute, muteWhileLocked: true)))
            mute.serviceDisplay = .microphone
            mute.serviceLocked = true
            try board.set(mute, at: 1, on: desk)
            try board.set(key("녹화", .obs(.record), hold: .multi(goToBed.id)), at: 2, on: desk)
            var player = key("음악", .local(.openApp(music)), hold: .local(.quit(music)))
            player.appBackground = AppBackground(target: music, showLocked: true)
            try board.set(player, at: 3, on: desk)
            var scene = key("저녁", .multi(evening.id))
            scene.serviceDisplay = .fixed
            scene.battery = BatteryRule(target: BatteryTarget(kind: .mouse, id: String(repeating: "a", count: 64)),
                                        icon: true, showLocked: true)
            try board.set(scene, at: 4, on: desk)
            var usage = key("사용량", .quota(QuotaBinding(.codex, allowLocked: true)))
            usage.serviceDisplay = .codex
            usage.serviceLocked = true
            try board.set(usage, at: 14, on: desk)
            var lights = Entry(tile: Tile(title: "조명", symbol: "lightbulb", colorIndex: 0), kind: .folder)
            lights.child = shared
            try board.set(lights, at: 0, on: bedroom)
            try board.setPageLocked(desk, enabled: true)
        }

        var homeEntities: Set<String> { ["climate.living", "scene.cool", "switch.heater"] }
        var cabinEntities: Set<String> { ["light.porch", "light.bedroom", "sensor.humidity"] }
        var panels: [UUID] { board.pages + board.folderIDs }
    }

    private func personal(_ fixture: Fixture, onto current: Board = Board(first: []), pages: Set<UUID>? = nil,
                          mapping: [UUID: UUID] = [:]) throws -> BoardRestore {
        // The flags must have no effect without a local receipt.
        try BoardRestore.plan(current: current, backup: fixture.board, pages: pages, trusted: false,
                              allowDisplay: true, allowDynamic: true, allowExecution: true,
                              allowPersonalActions: true, homeMapping: mapping)
    }

    private func assertNoGrants(_ board: Board, in panels: [UUID], line: UInt = #line) {
        for case let entry? in panels.flatMap({ board.slots($0) }) {
            var revoked = entry
            revoked.revokeLockGrants()
            XCTAssertEqual(entry, revoked, entry.tile.title, line: line)
        }
    }

    func testSourcesIncludeEverythingThatNamesAServer() throws {
        let fixture = try Fixture()
        XCTAssertEqual(fixture.board.restoreHomeSources,
                       [fixture.home: fixture.homeEntities, fixture.cabin: fixture.cabinEntities])
        XCTAssertTrue(Board(first: []).restoreHomeSources.isEmpty)
    }

    func testFullRestoreKeepsEveryDefinitionWithoutLockGrants() throws {
        let fixture = try Fixture()
        // Even a current board that already holds the same grants is no reason to restore them.
        for current in [Board(first: []), fixture.board] {
            let plan = try personal(fixture, onto: current)
            XCTAssertEqual(plan.board.multis, fixture.board.multis)
            XCTAssertEqual(plan.board.climateSource(fixture.presets), fixture.board.climateSource(fixture.presets))
            for panel in fixture.panels {
                for (old, new) in zip(fixture.board.slots(panel), plan.board.slots(panel)) {
                    guard var expected = old, expected.kind == .regular else {
                        XCTAssertEqual(new?.child, old?.child)
                        continue
                    }
                    expected.revokeLockGrants()
                    XCTAssertEqual(new, expected)
                }
            }
            assertNoGrants(plan.board, in: fixture.panels)
            XCTAssertTrue(plan.board.lockedPages.isEmpty)
            XCTAssertNil(plan.board.activeLockedStart)
            XCTAssertFalse(plan.warnings.contains { $0.contains("다시 지정 필요") })
        }
    }

    func testAppendingEveryPageKeepsUnusedListsAndFolders() throws {
        let fixture = try Fixture()
        for trusted in [true, false] {
            let plan = try BoardRestore.plan(current: Board(first: []), backup: fixture.board,
                                             pages: Set(fixture.board.pages), trusted: trusted,
                                             allowPersonalActions: !trusted)
            let board = plan.board
            XCTAssertEqual(board.multis.map(\.name), ["저녁", "취침", "외출"])
            XCTAssertEqual(board.multis[2].destination, board.pages[2])
            XCTAssertEqual(Set(board.folderIDs.compactMap(board.folderName)), ["에어컨", "조명", "보관"])
            XCTAssertTrue(Set(board.folderIDs).isDisjoint(with: fixture.board.folderIDs))
            XCTAssertTrue(Set(board.multis.map(\.id)).isDisjoint(with: fixture.board.multis.map(\.id)))
            XCTAssertEqual(board.slots(board.pages[1])[4]?.action, .multi(board.multis[0].id))
            XCTAssertEqual(board.restoreHomeSources, fixture.board.restoreHomeSources)
            assertNoGrants(board, in: board.pages + board.folderIDs)
        }
    }

    func testMappingIsCoherentAndLeavesCurrentContentAlone() throws {
        let fixture = try Fixture()
        let home = UUID(), cabin = UUID()
        var current = Board(first: [])
        var lamp = Entry(tile: Tile(title: "거실등", symbol: "", colorIndex: 0), visible: true)
        lamp.action = .ha(HABinding(serverID: fixture.home, entityID: "light.own", controlLocked: true))
        try current.set(lamp, at: 0, on: current.normalStart)
        try current.setPageLocked(current.normalStart, enabled: true)
        let mapping = [fixture.home: home, fixture.cabin: cabin]

        let full = try personal(fixture, onto: current, mapping: mapping)
        XCTAssertEqual(full.board.restoreHomeSources, [home: fixture.homeEntities, cabin: fixture.cabinEntities])
        XCTAssertFalse(full.warnings.contains { $0.contains("서버를 지정하지 않은") })
        assertNoGrants(full.board, in: fixture.panels)

        let added = try personal(fixture, onto: current, pages: Set(fixture.board.pages), mapping: mapping)
        XCTAssertEqual(added.board.restoreHomeSources, [
            fixture.home: ["light.own"], home: fixture.homeEntities, cabin: fixture.cabinEntities
        ])
        XCTAssertEqual(added.board.slots(current.normalStart), current.slots(current.normalStart))
        XCTAssertEqual(added.board.lockedPages, current.lockedPages)
        XCTAssertEqual(added.board.activeLockedStart, current.activeLockedStart)
    }

    func testServersCanBeExchanged() throws {
        let fixture = try Fixture()
        let plan = try personal(fixture, mapping: [fixture.home: fixture.cabin, fixture.cabin: fixture.home])
        XCTAssertEqual(plan.board.restoreHomeSources,
                       [fixture.cabin: fixture.homeEntities, fixture.home: fixture.cabinEntities])
    }

    func testMappingRevokesGrantsOfChangedKeysEvenWhenTrusted() throws {
        let fixture = try Fixture()
        let target = UUID()
        func plan(_ mapping: [UUID: UUID]) throws -> BoardRestore {
            try BoardRestore.plan(current: fixture.board, backup: fixture.board, pages: nil, trusted: true,
                                  allowDisplay: true, allowDynamic: true, allowExecution: true, homeMapping: mapping)
        }
        let mapped = try plan([fixture.home: target])
        let old = fixture.board.slots(fixture.desk), new = mapped.board.slots(fixture.desk)
        XCTAssertEqual(new[0]?.ha, HABinding(serverID: target, entityID: "climate.living"))
        XCTAssertEqual(new[0]?.longAction, .folder(fixture.presets))
        assertNoGrants(mapped.board, in: [fixture.presets])
        XCTAssertEqual(new[0]?.visible, false)
        XCTAssertEqual(new[0]?.homeStatusLocked, false)
        XCTAssertEqual(new[0]?.display?.showLocked, false)
        XCTAssertEqual(Array(new.dropFirst()), Array(old.dropFirst()), "Other keys keep their grants")
        XCTAssertEqual(mapped.board.slots(fixture.shared), fixture.board.slots(fixture.shared))
        XCTAssertEqual(mapped.board.activeLockedStart, fixture.desk)
        XCTAssertTrue(mapped.warnings.contains { $0.contains("서버를 바꾼 키") })
        // An explicit identity is a confirmation, not a change.
        XCTAssertEqual(try plan([fixture.home: fixture.home]).board, fixture.board)
    }

    /// Joining two servers can connect a key to a preset folder it could not open before.
    func testMappingCannotOpenANewLockedRouteWithoutApproval() throws {
        let known = UUID(), other = UUID()
        var backup = Board(first: [])
        let page = backup.normalStart
        let folder = try backup.createFolder(name: "프리셋", climate: HABinding(serverID: other, entityID: "climate.room"))
        var mute = Entry(tile: Tile(title: "음소거", symbol: "", colorIndex: 0), visible: true)
        mute.action = .discord(DiscordBinding(.mute, muteWhileLocked: true))
        try backup.set(mute, at: 1, on: folder)
        var climate = Entry(tile: Tile(title: "에어컨", symbol: "", colorIndex: 0), visible: true)
        climate.action = .ha(HABinding(serverID: known, entityID: "climate.room", controlLocked: true))
        climate.longAction = .folder(folder)
        try backup.set(climate, at: 0, on: page)
        try backup.setPageLocked(page, enabled: true)
        XCTAssertFalse(backup.canEnter(from: page, index: 0, longPress: true, locked: true))
        let plan = try BoardRestore.plan(current: backup, backup: backup, pages: nil, trusted: true,
                                         homeMapping: [other: known])
        XCTAssertEqual(plan.board.climateSource(folder)?.serverID, known)
        XCTAssertFalse(plan.board.canEnter(from: page, index: 0, longPress: true, locked: true))
        XCTAssertEqual(plan.board.slots(folder)[1]?.discord?.muteWhileLocked, false)
        XCTAssertFalse(plan.executionChanges.isEmpty)
    }

    func testUnmappedServersAreKeptAndReported() throws {
        let fixture = try Fixture()
        let plan = try personal(fixture, mapping: [fixture.home: UUID()])
        XCTAssertEqual(plan.board.restoreHomeSources[fixture.cabin], fixture.cabinEntities)
        let warning = try XCTUnwrap(plan.warnings.first { $0.contains("서버를 지정하지 않은") })
        XCTAssertTrue(fixture.cabinEntities.allSatisfy { warning.contains($0) })
        XCTAssertFalse(warning.contains("climate.living"))
    }

    func testPartialSelectionLeavesOutListsWithMissingPages() throws {
        let fixture = try Fixture()
        let plan = try personal(fixture, pages: [fixture.desk])
        let board = plan.board
        XCTAssertEqual(board.multis.map(\.name), ["저녁"])
        XCTAssertEqual(Set(board.folderIDs.compactMap(board.folderName)), ["에어컨", "조명"])
        let record = try XCTUnwrap(board.slots(board.pages[1])[2])
        XCTAssertEqual(record.action, .obs(.record))
        XCTAssertNil(record.longAction)
        XCTAssertTrue(record.suppressDefaultLong)
        XCTAssertTrue(plan.warnings.contains { $0.contains("취침") && $0.contains("침실") })
        XCTAssertTrue(plan.warnings.contains { $0.contains("외출") })
        XCTAssertTrue(plan.warnings.contains { $0.contains("보관") })
    }

    func testUnknownBackupStaysStrictAndNamesWhatIsMissing() throws {
        let fixture = try Fixture()
        for pages: Set<UUID>? in [nil, Set(fixture.board.pages)] {
            let plan = try BoardRestore.plan(current: Board(first: []), backup: fixture.board, pages: pages,
                                             trusted: false, allowDisplay: true, allowDynamic: true,
                                             allowExecution: true, homeMapping: [fixture.home: UUID()])
            let board = plan.board
            XCTAssertTrue(board.restoreHomeSources.isEmpty)
            XCTAssertEqual(board.multis.map(\.name), ["취침"], "Only harmless steps remain")
            assertNoGrants(board, in: board.pages + board.folderIDs)
            let page = try XCTUnwrap(pages == nil ? board.pages.first : board.pages.dropFirst().first)
            for index in [0, 1, 3, 4, 14] {
                let entry = try XCTUnwrap(board.slots(page)[index])
                XCTAssertNil(entry.action)
                XCTAssertNil(entry.display)
                XCTAssertNil(entry.appBackground)
                XCTAssertNil(entry.battery)
                XCTAssertNil(entry.effectiveService)
            }
            let text = plan.warnings.joined(separator: "\n")
            XCTAssertFalse(text.contains("외부"))
            for name in ["Home Assistant climate.living", "Discord", "OBS", "앱 ‘Music’", "마우스 배터리",
                         "Codex 사용량", "‘저녁’", "‘외출’"] {
                XCTAssertTrue(text.contains(name), name)
            }
        }
    }
}

import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-058, AC-061, AC-062. Synthetic backup, simulated app availability, no disk probe.
struct BackupAppAppearanceTests {
    @Test(arguments: [
        AppTarget(path: "/Example.app", bundleID: "test.example", identity: "sample"),
        AppTarget(path: "/Site.app", bundleID: "com.apple.Safari.WebApp.\(UUID().uuidString)",
                  identity: "web", isWebApp: true)
    ])
    func appAppearanceSurvivesArchiveFullAndPageRestore(_ target: AppTarget) throws {
        let pixels = Data(repeating: 42, count: 64 * 64 * 4)
        var entry = Entry(tile: Tile(title: "", symbol: "app.fill", colorIndex: 1), visible: true)
        entry.tile.appIcon = AppIcon(rgba: pixels)
        entry.appBackground = AppBackground(target: target, running: 0x123456, stopped: 0x789ABC, showLocked: true)
        var board = Board(first: [])
        try board.set(entry, at: 1, on: board.normalStart)
        let settings = BackupGeneral(UserDefaults(suiteName: UUID().uuidString)!)
        let payload = BackupPayload(board: board, settings: settings)
        let archive = BackupDocument(id: UUID(), date: Date(), kind: .manual, payload: payload)
        let backup = try BackupDocument.decode(archive.encode()).payload.board
        for pages: Set<UUID>? in [nil, [board.normalStart]] {
            func restore(trusted: Bool, dynamic: Bool) throws -> BoardRestore {
                try BoardRestore.plan(current: Board(first: []), backup: backup, pages: pages,
                                      trusted: trusted, allowDisplay: true, allowDynamic: dynamic)
            }
            let approved = try restore(trusted: true, dynamic: true)
            let page = try #require(approved.board.pages.last)
            #expect(approved.board.slots(page)[1] == entry)
            #expect(approved.board.hasHistoryDiskTargets)
            #expect(approved.dynamicChanges.count == 1)
            var checked = [LocalAction]()
            let warnings = BackupTargetCheck.warnings(in: approved.board) { checked.append($0); return false }
            #expect(checked == [.openApp(target)])
            #expect(warnings.count == 1 && warnings[0].contains("배경") && !warnings[0].contains(target.path))
            let denied = try restore(trusted: true, dynamic: false).board
            let deniedPage = try #require(denied.pages.last)
            let deniedEntry = try #require(denied.slots(deniedPage)[1])
            #expect(deniedEntry.appBackground?.showLocked == false)
            #expect(deniedEntry.tile == entry.tile)
            let foreign = try restore(trusted: false, dynamic: true)
            let copy = try #require(foreign.board.pages.last)
            let inert = try #require(foreign.board.slots(copy)[1])
            #expect(!inert.visible && inert.appBackground == nil)
            #expect(!foreign.board.hasHistoryDiskTargets)
            #expect(inert.tile.appIcon?.rgba == pixels)
            #expect(foreign.warnings.contains { $0.contains("앱 배경") })
            #expect(BackupTargetCheck.warnings(in: foreign.board) { _ in false }.isEmpty)
        }
    }
}

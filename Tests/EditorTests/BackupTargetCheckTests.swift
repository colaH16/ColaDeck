import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-058. No apps, accounts or URLs are opened.
struct BackupTargetCheckTests {
    private let tile = Tile(title: "Example", symbol: "", colorIndex: 0)

    @Test func sharedTargetsCheckedOncePerComparison() throws {
        var board = Board(first: [])
        let target = LocalAction.file("/private/tmp/missing-example.txt")
        var key = Entry(tile: tile)
        key.action = .local(target)
        key.longAction = .local(.url("https://example.com"))
        try board.set(key, at: 1, on: board.normalStart)
        key.action = .local(.media(.mute))
        key.longAction = .local(target)
        try board.set(key, at: 2, on: board.normalStart)
        let list = MultiAction(name: "List", steps: [
            MultiStep(command: .delay(1)), MultiStep(command: .local(target, wait: false))
        ])
        try board.saveMulti(list)
        var checked: [LocalAction] = []
        let warnings = BackupTargetCheck.warnings(in: board) { checked.append($0); return false }
        #expect(checked == [target])
        #expect(warnings.count == 3)
        #expect(warnings.allSatisfy { !$0.contains("missing-example") })
        #expect(BackupTargetCheck.warnings(in: board) { _ in true }.isEmpty)
    }

    @Test func restoredWebStepsCheckTheSelectedAppForBothCommands() throws {
        let target = AppTarget(path: "/Example/Web.app", bundleID: "com.apple.Safari.WebApp." + UUID().uuidString,
                               identity: "web2:fixture", isWebApp: true)
        var board = Board(first: [])
        let commands: [LocalAction] = [.openApp(target), .quit(target)]
        try board.saveMulti(MultiAction(name: "Web", steps: commands.map {
            MultiStep(command: .local($0, wait: $0 == .openApp(target)))
        }))
        var seen: [LocalAction] = []
        let warnings = BackupTargetCheck.warnings(in: board) { seen.append($0); return false }
        #expect(seen == commands)
        #expect(warnings.count == 2)
        #expect(warnings.allSatisfy { !$0.contains(target.path) })
    }

    @Test func diskCheckDistinguishesMissingFileFromExistingOne() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: file) }
        var board = Board(first: [])
        var key = Entry(tile: tile)
        key.action = .local(.file(file.path))
        try board.set(key, at: 0, on: board.normalStart)
        #expect(BackupTargetCheck.warnings(in: board).count == 1)
        try Data("fixture".utf8).write(to: file)
        #expect(BackupTargetCheck.warnings(in: board).isEmpty)
    }

    @Test func onlyFixedShortcutAndVerifiedAppNeedDiskIdentity() throws {
        let chord = ShortcutChord(keyCode: 0, modifiers: .command)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app").path
        let app = AppTarget(path: path, bundleID: "test.app", identity: "absent")
        var board = Board(first: [])
        var key = Entry(tile: tile)
        key.action = .local(.openApp(app))
        key.longAction = .local(.shortcut(ShortcutBinding(chord: chord)))
        try board.set(key, at: 0, on: board.normalStart)
        key.action = .local(.quit(app))
        key.longAction = .local(.shortcut(ShortcutBinding(chord: chord, target: .application(bundleID: app.bundleID, path: path))))
        try board.set(key, at: 1, on: board.normalStart)
        #expect(BackupTargetCheck.warnings(in: board).count == 3)
    }
}

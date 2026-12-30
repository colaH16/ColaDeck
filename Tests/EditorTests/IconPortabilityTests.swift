import DeckCore
import Foundation
import Testing
@testable import ColaDeck

@MainActor
struct IconPortabilityTests {
    @Test func wideIconSurvivesLocalPeerRestoreStorageAndCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: name)
        }
        func coordinator(_ grid: DeckGrid) -> BackupCoordinator {
            let archive = BackupArchive(root: root.appending(path: grid.rawValue), grid: grid)
            return BackupCoordinator(archive: archive, grid: grid, defaults: defaults, session: { .unlocked })
        }

        let d200 = coordinator(.d200), mk2 = coordinator(.mk2)
        mk2.peer = d200
        d200.peer = mk2
        var data = Data(repeating: 127, count: 804 * 392 * 4)
        data[0] = 3
        data[data.count - 1] = 255
        let icon = try #require(AppIcon(width: 804, height: 392, rgba: data))
        var board = Board(first: [], grid: .d200)
        var key = Entry(tile: Tile(title: "Wide", symbol: "app.fill", colorIndex: 0))
        key.tile.appIcon = icon
        try board.set(key, at: 13, on: board.normalStart)
        let store = BoardStore(url: root.appending(path: "board.json"), grid: .d200)
        try store.save(board)
        let payload = BackupPayload(board: try store.load(), settings: BackupGeneral(defaults))
        let first = try await d200.archive.save(payload, kind: .automatic, policy: BackupPolicy())
        let read = try await mk2.read(first.url, password: "")
        #expect(read.trusted)
        var small = try BoardRestore.plan(current: Board(first: []), backup: read.payload.board,
                                          pages: nil, trusted: true).board
        try small.transferKey(from: 13, on: small.normalStart, to: 14, on: small.normalStart, moving: false)
        let back = try BoardRestore.plan(current: Board(first: [], grid: .d200), backup: small,
                                         pages: nil, trusted: true).board
        var moved = back
        try moved.move(from: 14, to: 0, on: moved.normalStart)
        for i in [0, 13] {
            let result = try #require(moved.slots(moved.normalStart)[i]?.tile.appIcon)
            #expect(result.width == 804)
            #expect(result.height == 392)
            #expect(result.rgba == data)
        }

        let share = try SharedLayout.encode(moved, address: nil, server: nil, symbols: ["star", "app.fill"])
        let imported = try SharedLayout.decode(share).board
        let sharedIcons = imported.slots(imported.normalStart).compactMap { $0?.tile.appIcon }
        #expect(sharedIcons.isEmpty)
        #expect(share.count < 8192)
    }
}

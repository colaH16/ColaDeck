import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// A realistic sequence of saves without touching any real library or image.
struct IconStorageSeriesTests {
    @Test func historyKeepsOriginalPixelsWithoutRepeatingAllImages() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let archive = BackupArchive(root: root, grid: .d200)
        let settings = BackupGeneral(defaults)
        let policy = BackupPolicy()
        var board = Board(first: [], grid: .d200)
        var entries = [BackupEntry]()
        var standaloneBytes = 0
        let icons: [AppIcon] = try (0..<15).map { variant in
            var data = Data(capacity: 392 * 392 * 4)
            for y in 0..<392 {
                for x in 0..<392 {
                    data.append(UInt8((variant * 11 + x / 4) % 256))
                    data.append(UInt8(y / 3))
                    data.append(UInt8(100 + variant))
                    data.append(255)
                }
            }
            return try #require(AppIcon(width: 392, height: 392, rgba: data))
        }
        for index in 0..<14 {
            var key = Entry(tile: Tile(title: "Icon", symbol: "app.fill", colorIndex: 0))
            key.tile.appIcon = icons[index]
            try board.set(key, at: index, on: board.normalStart)
        }
        for generation in 0..<50 {
            var key = try #require(board.slots(board.normalStart)[0])
            key.tile.title = String(generation)
            if generation == 25 { key.tile.appIcon = icons[14] }
            try board.set(key, at: 0, on: board.normalStart)
            let payload = BackupPayload(board: board, settings: settings)
            let entry = try await archive.save(payload, kind: .automatic, policy: policy)
            entries.append(entry)
            // Compare two halves of equal length against complete portable files.
            if generation == 0 || generation == 25 {
                let document = BackupDocument(id: entry.id, date: entry.date, kind: .automatic, payload: payload)
                standaloneBytes += try document.encode().count * 25
            }
        }
        let reopened = BackupArchive(root: root, grid: .d200)
        let status = try await reopened.status(policy: policy)
        #expect(status.entries.count == 50)
        #expect(status.localBytes < standaloneBytes / 2)
        for index in [0, 24, 25, 49] {
            let read = try await reopened.read(entries[index].url, password: nil)
            let result = read.payload.board
            #expect(read.trusted)
            #expect(result.slots(result.normalStart)[0]?.tile.appIcon == icons[index < 25 ? 0 : 14])
            #expect(result.slots(result.normalStart)[13]?.tile.appIcon == icons[13])
        }
        print("Synthetic 50 saves: reported bytes \(status.localBytes), estimated portable bytes \(standaloneBytes)")
    }
}

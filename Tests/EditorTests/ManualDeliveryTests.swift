import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-089. Separate app and command processes each own their own archive actor.
struct ManualDeliveryTests {
    @Test func onlyCommandSnapshotIsSentAndReceiptIsRequired() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let local = base.appending(path: "local")
        let folder = base.appending(path: "provider")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let policy = BackupPolicy(localCount: 10, localDays: 0, folder: folder, encrypted: false)
        let payload = BackupPayload(board: Board(first: [Tile(title: "A", symbol: "star", colorIndex: 1)]),
                                    settings: BackupGeneral(UserDefaults(suiteName: UUID().uuidString)!))
        let editor = BackupArchive(root: local)
        let command = BackupArchive(root: local)
        let other = try await editor.save(payload, kind: .automatic, policy: policy)
        _ = try await editor.save(payload, kind: .automatic, policy: policy)
        var stale = policy
        stale.folderCount = 1
        stale.localCount = 1
        let item = try await command.save(payload, kind: .manual, policy: stale, commandOnly: true)
        await #expect(throws: BackupArchiveError.storage) {
            try await command.flushManual(id: other.id, policy: policy, password: nil)
        }
        do {
            let writer = try BackupArchive.deliveryLock(for: folder, in: BackupDirectory(local))
            defer { withExtendedLifetime(writer) {} }
            await #expect(throws: BackupArchiveError.storage) {
                try await command.flushManual(id: item.id, policy: stale, password: nil)
            }
            #expect(try await editor.status(policy: policy).pending == 3)
        }
        try await command.flushManual(id: item.id, policy: stale, password: nil)
        #expect(try await editor.status(policy: policy).pending == 2)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .flatMap { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
        #expect(files.filter { $0.pathExtension == "coladeckbackup" }.map(\.lastPathComponent) == [item.url.lastPathComponent])
    }
}

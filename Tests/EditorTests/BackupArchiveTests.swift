import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-057, AC-058. No account, service, real keychain or user folder involved.
struct BackupArchiveTests {
    private struct Denied: BackupVault {
        func load() throws -> String { throw BackupArchiveError.keychain }
        func store(_ password: String) throws { throw BackupArchiveError.keychain }
        func delete() throws { throw BackupArchiveError.keychain }
    }

    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var folder: URL { root.appending(path: "shared") }
    private var local: URL { root.appending(path: "local") }
    private var archive: BackupArchive { BackupArchive(root: local, vault: Denied()) }
    private let payload = BackupPayload(
        board: Board(first: [Tile(title: "sample-private", symbol: "star", colorIndex: 1)]),
        settings: BackupGeneral(UserDefaults(suiteName: UUID().uuidString)!))

    private func cleanup() { try? FileManager.default.removeItem(at: root) }
    private func exports() throws -> [URL] {
        let manager = FileManager.default
        return try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .flatMap { try manager.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
            .filter { $0.pathExtension == "coladeckbackup" }
    }

    @Test func durableQueueAndIndependentRetention() async throws {
        defer { cleanup() }
        let policy = BackupPolicy(localCount: 1, localDays: 0, folder: folder, folderCount: 3,
                                  folderDays: 0, encrypted: false)
        let store = archive
        var items = [BackupEntry]()
        for _ in 0..<5 { items.append(try await store.save(payload, kind: .automatic, policy: policy)) }
        await #expect(throws: BackupArchiveError.storage) { try await store.flush(policy: policy, password: nil) }
        let resumed = archive
        let status = try await resumed.status(policy: policy)
        #expect(status.pending == 3 && status.entries.count == 3)
        #expect(status.oldestPending == items[2].date && status.pendingSince == items[0].date)
        #expect(status.missed == 2 && status.firstMissed == items[0].date && status.lastMissed == items[1].date)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await resumed.flush(policy: policy, password: nil)
        let after = try await archive.status(policy: policy)
        #expect(after.pending == 0 && after.pendingSince == nil && after.missed == 2 && after.lastExport != nil)
        #expect(after.entries == [items[4]] && after.folderBytes > after.localBytes)
        #expect(try exports().count == 3)
        for file in try exports() {
            let read = try await resumed.read(file, password: nil)
            #expect(read.payload == payload && read.trusted)
        }
    }

    @Test func separateMacsManualAndProtection() async throws {
        defer { cleanup() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let policy = BackupPolicy(localCount: 1, localDays: 0, folder: folder, folderCount: 1,
                                  folderDays: 0, encrypted: false)
        let store = archive
        let other = BackupArchive(root: root.appending(path: "other"), vault: Denied())
        let manual = try await store.save(payload, kind: .manual, policy: policy)
        let foreign = try await other.save(payload, kind: .automatic, policy: policy)
        async let first: Void = store.flush(policy: policy, password: nil)
        async let second: Void = other.flush(policy: policy, password: nil)
        _ = try await (first, second)
        let foreignFile = try #require(exports().first { $0.lastPathComponent == foreign.url.lastPathComponent })
        #expect(try await !store.read(foreignFile, password: nil).trusted)
        for _ in 0..<6 { try await store.save(payload, kind: .protection, policy: policy) }
        #expect(try await store.status(policy: policy).pending == 0)
        for _ in 0..<2 {
            try await store.save(payload, kind: .automatic, policy: policy)
            try await store.flush(policy: policy, password: nil)
        }
        let entries = try await archive.status(policy: policy).entries
        #expect(entries.contains(manual) && entries.count == 7)
        #expect(try exports().count == 3)
        #expect(try await other.read(foreignFile, password: nil).trusted)
        let protection = try #require(entries.first { $0.kind == .protection })
        #expect(try await archive.read(protection.url, password: nil).payload == payload)
    }

    @Test func dailyLastAndRecentUnion() async throws {
        defer { cleanup() }
        let policy = BackupPolicy(localCount: 2, localDays: 3)
        var lastOfDay = [BackupEntry]()
        let base = Date(timeIntervalSince1970: 1_740_000_000)
        for day in 0..<4 {
            let date = base.addingTimeInterval(Double(day * 86400))
            let store = BackupArchive(root: local, vault: Denied(), now: { date })
            try await store.save(payload, kind: .automatic, policy: policy)
            lastOfDay.append(try await store.save(payload, kind: .automatic, policy: policy))
        }
        let entries = try await archive.status(policy: policy).entries
        #expect(entries.count == 4 && !entries.contains(lastOfDay[0]))
        #expect(lastOfDay.dropFirst().allSatisfy { entries.contains($0) })
    }

    @Test func encryptedRetryAndPasswordChange() async throws {
        defer { cleanup() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var policy = BackupPolicy(folder: folder)
        let store = archive
        try await store.save(payload, kind: .manual, policy: policy)
        await #expect(throws: BackupArchiveError.keychain) { try await store.loadPassword() }
        await #expect(throws: BackupArchiveError.password) { try await store.flush(policy: policy, password: nil) }
        #expect(try exports().isEmpty)
        policy.encrypted = false
        #expect(try await store.status(policy: policy).requiresPassword)
        try await store.flush(policy: policy, password: "테스트")
        let encrypted = try #require(exports().first)
        var bytes = try Data(contentsOf: encrypted)
        #expect(bytes.range(of: Data("sample-private".utf8)) == nil)
        policy.encrypted = true
        try await store.save(payload, kind: .manual, policy: policy)
        try await store.flush(policy: policy, password: "different")
        await #expect(throws: BackupArchiveError.password) { try await store.read(encrypted, password: "different") }
        #expect(try await archive.read(encrypted, password: "테스트").payload == payload)
        bytes[bytes.count - 1] ^= 1
        try bytes.write(to: encrypted)
        await #expect(throws: BackupArchiveError.password) { try await store.read(encrypted, password: "테스트") }
    }

    @Test func copiedIDsAndReplacedFilesDoNotGrantTrustOrPruneRights() async throws {
        defer { cleanup() }
        let policy = BackupPolicy(localCount: 1, localDays: 0)
        let store = archive
        let old = try await store.save(payload, kind: .automatic, policy: policy)
        let altered = BackupDocument(id: old.id, date: old.date, kind: .manual, payload: payload)
        let replacement = try altered.encode()
        try replacement.write(to: old.url)
        #expect(try await !store.read(old.url, password: nil).trusted)
        try await store.save(payload, kind: .automatic, policy: policy)
        #expect(try Data(contentsOf: old.url) == replacement)
        try replacement.dropLast().write(to: old.url)
        await #expect(throws: BackupArchiveError.invalid) { try await store.read(old.url, password: nil) }
    }

    @Test func noRedirectOrResendingOnFolderChange() async throws {
        defer { cleanup() }
        let manager = FileManager.default
        let alternate = root.appending(path: "alternate")
        try manager.createDirectory(at: alternate, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: folder, withDestinationURL: alternate)
        let policy = BackupPolicy(folder: folder, encrypted: false)
        let store = archive
        try await store.save(payload, kind: .manual, policy: policy)
        await #expect(throws: BackupArchiveError.storage) { try await store.flush(policy: policy, password: nil) }
        let changed = BackupPolicy(folder: alternate, encrypted: false)
        try await store.flush(policy: changed, password: nil)
        #expect(try manager.contentsOfDirectory(atPath: alternate.path).isEmpty)
        #expect(try await store.status(policy: changed).pending == 0)
        #expect(try await store.status(policy: policy).pending == 1)
        try manager.removeItem(at: folder)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try await store.flush(policy: policy, password: nil)
        let old = try #require(exports().first)
        let bytes = try Data(contentsOf: old)
        try await store.save(payload, kind: .manual, policy: changed)
        try await store.flush(policy: changed, password: nil)
        #expect(try Data(contentsOf: old) == bytes)
    }

    @Test func invalidOrOversizedFilesCannotBecomeTrusted() async throws {
        defer { cleanup() }
        let store = archive
        let policy = BackupPolicy(localCount: 1)
        let good = try await store.save(payload, kind: .automatic, policy: policy)
        var settings = payload.settings
        settings.brightness.normal = 101
        let invalid = BackupPayload(board: payload.board, settings: settings)
        await #expect(throws: BackupProblem.invalid) { try await store.save(invalid, kind: .automatic, policy: policy) }
        #expect(try await store.status(policy: policy).entries == [good])
        let unknown = local.appending(path: "future")
        try Data("ColaDeck2P".utf8).write(to: unknown)
        await #expect(throws: BackupArchiveError.unsupported) { try await store.read(unknown, password: nil) }
        let handle = try FileHandle(forWritingTo: unknown)
        try handle.truncate(atOffset: UInt64(BackupDocument.limit + 1))
        try handle.close()
        await #expect(throws: BackupArchiveError.invalid) { try await store.read(unknown, password: nil) }
    }

    // AC-057. The provider is deliberately stalled while the local actor processes another save.
    @Test func providerStallDoesNotBlockOrReplaceNewerSaves() async throws {
        defer { cleanup() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let policy = BackupPolicy(localCount: 1, localDays: 0, folder: folder, folderCount: 1,
                                  folderDays: 0, encrypted: false)
        let signal = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let store = BackupArchive(root: local, vault: Denied(), beforeExport: {
            signal.continuation.yield(())
            #expect(release.wait(timeout: .now() + 5) == .success)
        })
        let original = try await store.save(payload, kind: .automatic, policy: policy)
        async let flush: Void = store.flush(policy: policy, password: nil)
        var iterator = signal.stream.makeAsyncIterator()
        _ = await iterator.next()
        await #expect(throws: BackupArchiveError.storage) { try await store.flush(policy: policy, password: nil) }
        let latest = try await store.save(payload, kind: .automatic, policy: policy)
        #expect(try await store.read(original.url, password: nil).trusted)
        release.signal()
        try await flush
        let status = try await archive.status(policy: policy)
        #expect(status.pending == 1 && status.newest == latest && status.pendingSince == latest.date)
        #expect(status.missed == 0)
        #expect(try exports().first?.lastPathComponent == original.url.lastPathComponent)
        try await archive.flush(policy: policy, password: nil)
        #expect(try exports().first?.lastPathComponent == latest.url.lastPathComponent)
    }

    // AC-058. A selected protection copy must survive the pre-restore write.
    @Test func sixthProtectionPinsSelectedOldestUntilNextRotation() async throws {
        defer { cleanup() }
        let store = archive
        let policy = BackupPolicy()
        let oldest = try await store.save(payload, kind: .protection, policy: policy)
        for _ in 0..<4 { try await store.save(payload, kind: .protection, policy: policy) }
        try await store.save(payload, kind: .protection, policy: policy, protecting: oldest.id)
        #expect(try await store.read(oldest.url, password: nil).trusted)
        try await store.save(payload, kind: .protection, policy: policy)
        #expect(try await store.status(policy: policy).entries.count == 5)
        #expect(!FileManager.default.fileExists(atPath: oldest.url.path))
    }

    // AC-057. Emulate a crash after publishing but before recording an export.
    @Test func interruptedExportCanRetryAfterPasswordChange() async throws {
        defer { cleanup() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let policy = BackupPolicy(folder: folder)
        let store = archive
        try await store.save(payload, kind: .automatic, policy: policy)
        let catalog = local.appending(path: "catalog.json")
        let pending = try Data(contentsOf: catalog)
        try await store.flush(policy: policy, password: "prior")
        let first = try #require(exports().first)
        let original = try Data(contentsOf: first)
        try pending.write(to: catalog, options: .atomic)
        try await archive.flush(policy: policy, password: "current")
        let second = try #require(exports().first { $0 != first })
        #expect(try await archive.read(second, password: "current").trusted)
        #expect(try Data(contentsOf: first) == original)
        #expect(try await archive.status(policy: policy).pending == 0)
    }
}

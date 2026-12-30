import CryptoKit
import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-057, AC-058, AC-061. Synthetic icons and temporary folders only.
struct BackupIconTests {
    private struct Denied: BackupVault {
        func load() throws -> String { throw BackupArchiveError.keychain }
        func store(_ password: String) throws { throw BackupArchiveError.keychain }
        func delete() throws { throw BackupArchiveError.keychain }
    }

    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var local: URL { root.appending(path: "local") }
    private var blobs: URL { local.appending(path: "icons") }
    private var folder: URL { root.appending(path: "shared") }
    private var archive: BackupArchive { BackupArchive(root: local, vault: Denied()) }
    private let settings = BackupGeneral(UserDefaults(suiteName: UUID().uuidString)!)

    private func cleanup() { try? FileManager.default.removeItem(at: root) }
    private func names(_ url: URL) throws -> Set<String> {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return Set(try FileManager.default.contentsOfDirectory(atPath: url.path))
    }
    private func exports() throws -> [URL] {
        let manager = FileManager.default
        return try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .flatMap { try manager.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
            .filter { $0.lastPathComponent != "icons" }
    }

    /// Opaque noise, so that compression alone cannot hide a repeated icon.
    private func icon(_ seed: UInt64) -> AppIcon {
        var state = seed &+ 1
        var bytes = [UInt8](repeating: 255, count: 64 * 64 * 4)
        for index in bytes.indices where index % 4 != 3 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            bytes[index] = UInt8(truncatingIfNeeded: state >> 33)
        }
        return AppIcon(rgba: Data(bytes))!
    }
    private func tile(_ seed: UInt64) -> Tile {
        var tile = Tile(title: "K\(seed)", symbol: "app.fill", colorIndex: 1)
        tile.appIcon = icon(seed)
        return tile
    }
    private func payload(_ seeds: [UInt64], grid: DeckGrid = .mk2) -> BackupPayload {
        BackupPayload(board: Board(first: seeds.map { tile($0) }, grid: grid), settings: settings)
    }

    /// The same icon on a page, in a folder and in the slot that D200 only stores.
    private func nested(_ grid: DeckGrid) throws -> BackupPayload {
        var board = Board(first: [tile(1)], grid: grid)
        try board.set(Entry(tile: tile(2), kind: .folder), at: 3, on: board.normalStart)
        let child = try #require(board.slots(board.normalStart)[3]?.child)
        try board.set(Entry(tile: tile(1)), at: 14, on: child)
        try board.set(Entry(tile: tile(3)), at: 14, on: board.normalStart)
        let page = try board.addPage()
        try board.set(Entry(tile: tile(1)), at: 0, on: page)
        return BackupPayload(board: board, settings: settings)
    }

    @Test func fiftySavesStoreOneNewIcon() async throws {
        defer { cleanup() }
        let policy = BackupPolicy(localCount: 50, localDays: 0)
        let store = archive
        let original = payload([1, 2, 3, 4]), changed = payload([1, 2, 3, 5])
        var entries: [BackupEntry] = []
        for _ in 0..<49 { entries.append(try await store.save(original, kind: .automatic, policy: policy)) }
        let before = try names(blobs)
        #expect(before.count == 4)
        entries.append(try await store.save(changed, kind: .automatic, policy: policy))
        let after = try names(blobs)
        #expect(after.count == 5 && after.isSuperset(of: before))

        let reopened = archive
        let status = try await reopened.status(policy: policy)
        #expect(status.entries.count == 50)
        for entry in [entries[0], entries[48]] {
            let read = try await reopened.read(entry.url, password: nil)
            #expect(read.trusted && read.payload == original)
        }
        #expect(try await reopened.read(entries[49].url, password: nil).payload == changed)
        let files = entries.map(\.url) + after.map { blobs.appending(path: $0) }
        let size = try files.reduce(Int64(0)) { $0 + Int64(try Data(contentsOf: $1).count) }
        #expect(status.localBytes == size)
    }

    @Test(arguments: DeckGrid.allCases)
    func everyTileSurvivesBothForms(grid: DeckGrid) async throws {
        defer { cleanup() }
        let store = BackupArchive(root: local, grid: grid, vault: Denied())
        let source = try nested(grid)
        for kind in [BackupKind.automatic, .manual, .protection] {
            let entry = try await store.save(source, kind: kind, policy: BackupPolicy())
            #expect(try await store.read(entry.url, password: nil).payload == source)
            let isShared = try Data(contentsOf: entry.url).starts(with: BackupIconFormat.local)
            #expect(isShared == (kind == .automatic))
        }
        #expect(try names(blobs).count == 3)
    }

    @Test func rotationPrunesOnlyUnusedIntactBlobs() async throws {
        defer { cleanup() }
        let policy = BackupPolicy(localCount: 1, localDays: 0)
        let store = archive
        try await store.save(payload([1, 2]), kind: .automatic, policy: policy)
        let first = try names(blobs)
        try await store.save(payload([2, 3]), kind: .automatic, policy: policy)
        let second = try names(blobs)
        #expect(second.count == 2 && second.intersection(first).count == 1)

        let foreign = blobs.appending(path: "foreign")
        try Data("mine".utf8).write(to: foreign)
        let damaged = blobs.appending(path: try #require(second.subtracting(first).first))
        try Data("damaged".utf8).write(to: damaged)
        let last = payload([2, 4])
        let entry = try await store.save(last, kind: .automatic, policy: policy)
        #expect(try Data(contentsOf: foreign) == Data("mine".utf8))
        #expect(try Data(contentsOf: damaged) == Data("damaged".utf8))
        #expect(try await archive.read(entry.url, password: nil).payload == last)

        // Without icons the catalog and the snapshot are version 1 again.
        let plain = try await store.save(payload([]), kind: .automatic, policy: policy)
        #expect(try Data(contentsOf: plain.url).starts(with: Data("ColaDeck1P".utf8)))
        #expect(try names(blobs) == ["foreign", damaged.lastPathComponent])
        let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: local.appending(path: "catalog.json")))
        #expect((catalog as? [String: Any])?["version"] as? Int == 1)
    }

    // AC-088. Automatic exports need their sibling icons, but nothing from the source Mac.
    @Test(arguments: [false, true])
    func delayedExportsNeedNoLocalArchive(encrypted: Bool) async throws {
        defer { cleanup() }
        let policy = BackupPolicy(localCount: 1, localDays: 0, folder: folder, folderCount: 5,
                                  folderDays: 0, encrypted: encrypted)
        let password = encrypted ? "암호" : nil
        let store = archive
        var saved: [String: BackupPayload] = [:]
        for seeds: [UInt64] in [[1, 2], [2, 3], [4]] {
            let source = payload(seeds)
            let entry = try await store.save(source, kind: .automatic, policy: policy)
            saved[entry.url.lastPathComponent] = source
        }
        #expect(try names(blobs).count == 4)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await store.flush(policy: policy, password: password)
        #expect(try names(blobs).count == 1)
        for file in try exports() {
            let read = try await store.read(file, password: password)
            #expect(read.trusted && read.passwordAuthenticated == encrypted)
        }

        // Neither the archive nor its icons are needed anymore.
        try FileManager.default.removeItem(at: local)
        let stranger = BackupArchive(root: root.appending(path: "other"), vault: Denied())
        let files = try exports()
        #expect(files.count == 3)
        for file in files {
            let read = try await stranger.read(file, password: password)
            #expect(!read.trusted && read.payload == saved[file.lastPathComponent])
        }
    }

    @Test func savesDuringAnExportKeepItsIcons() async throws {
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
        let original = payload([1])
        try await store.save(original, kind: .automatic, policy: policy)
        async let flush: Void = store.flush(policy: policy, password: nil)
        var iterator = signal.stream.makeAsyncIterator()
        _ = await iterator.next()
        for seed: UInt64 in 2...3 { try await store.save(payload([seed]), kind: .automatic, policy: policy) }
        #expect(try names(blobs).count == 2)
        release.signal()
        try await flush
        let file = try #require(exports().first)
        #expect(try await store.read(file, password: nil).payload == original)
    }

    @Test func corruptedInRangeReferenceCannotPruneLiveIcons() async throws {
        defer { cleanup() }
        let store = archive
        let policy = BackupPolicy()
        let first = payload([1])
        let second = payload([2])
        let a = try await store.save(first, kind: .automatic, policy: policy)
        let b = try await store.save(second, kind: .automatic, policy: policy)
        let original = try names(blobs)
        #expect(original.count == 2)
        let url = local.appending(path: "catalog.json")
        let good = try Data(contentsOf: url)
        var catalog = try #require(JSONSerialization.jsonObject(with: good) as? [String: Any])
        var records = try #require(catalog["records"] as? [[String: Any]])
        records[1]["icons"] = records[0]["icons"]
        catalog["records"] = records
        let damaged = try JSONSerialization.data(withJSONObject: catalog)
        try damaged.write(to: url)
        await #expect(throws: BackupArchiveError.invalid) {
            try await store.save(first, kind: .manual, policy: policy)
        }
        #expect(try names(blobs) == original)
        #expect(try Data(contentsOf: url) == damaged)
        try good.write(to: url)
        #expect(try await store.read(a.url, password: nil).payload == first)
        #expect(try await store.read(b.url, password: nil).payload == second)
    }

    @Test func damagedBlobsFailClosed() async throws {
        defer { cleanup() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let policy = BackupPolicy(folder: folder, encrypted: false)
        let store = archive
        let source = payload([1])
        let entry = try await store.save(source, kind: .automatic, policy: policy)
        let blob = blobs.appending(path: try #require(names(blobs).first))
        let intact = try Data(contentsOf: blob)
        var damaged = intact
        damaged[damaged.count / 2] ^= 1
        try damaged.write(to: blob)
        await #expect(throws: BackupArchiveError.invalid) { try await store.read(entry.url, password: nil) }
        await #expect(throws: BackupArchiveError.invalid) { try await store.flush(policy: policy, password: nil) }
        #expect(try exports().isEmpty)
        #expect(try await store.status(policy: policy).pending == 1)

        // A new snapshot does not depend on the damaged blob, and leaves it as it is.
        try await store.save(payload([2, 1]), kind: .automatic, policy: policy)
        #expect(try names(blobs) == [blob.lastPathComponent])
        let next = try await store.save(source, kind: .automatic, policy: policy)
        #expect(try Data(contentsOf: next.url).starts(with: BackupIconFormat.portable))
        #expect(try await store.read(next.url, password: nil).payload == source)
        #expect(try Data(contentsOf: blob) == damaged)

        try FileManager.default.removeItem(at: blob)
        await #expect(throws: BackupArchiveError.invalid) { try await store.read(entry.url, password: nil) }
        let elsewhere = root.appending(path: "elsewhere")
        try intact.write(to: elsewhere)
        try FileManager.default.createSymbolicLink(at: blob, withDestinationURL: elsewhere)
        await #expect(throws: BackupArchiveError.storage) { try await store.read(entry.url, password: nil) }
        try FileManager.default.removeItem(at: blob)

        // Saving the same icon again also repairs the older snapshot.
        try await store.save(source, kind: .automatic, policy: policy)
        #expect(try await store.read(entry.url, password: nil).payload == source)
    }

    @Test func localReferencesNeedTheirOwnFolderAndReceipt() async throws {
        defer { cleanup() }
        let store = archive
        let source = payload([1])
        let entry = try await store.save(source, kind: .automatic, policy: BackupPolicy())
        let bytes = try Data(contentsOf: entry.url)

        // A complete copy, with its catalog and icons, is still an external file.
        let copy = root.appending(path: "copy")
        try FileManager.default.copyItem(at: local, to: copy)
        let outside = copy.appending(path: entry.url.lastPathComponent)
        await #expect(throws: BackupArchiveError.unsupported) { try await store.read(outside, password: nil) }
        let stranger = BackupArchive(root: root.appending(path: "other"), vault: Denied())
        await #expect(throws: BackupArchiveError.unsupported) { try await stranger.read(entry.url, password: nil) }

        let sealed = root.appending(path: "sealed")
        try BackupDocument.seal(bytes, password: "p").write(to: sealed)
        await #expect(throws: BackupArchiveError.unsupported) { try await store.read(sealed, password: "p") }

        // Inside the folder, a file needs the name and contents of its record.
        let renamed = local.appending(path: UUID().uuidString)
        try bytes.write(to: renamed)
        await #expect(throws: BackupArchiveError.invalid) { try await store.read(renamed, password: nil) }

        // Only an explicit peer on BackupCoordinator routes a read to the owning catalog.
        let other = BackupArchive(root: root.appending(path: "d200"), grid: .d200, vault: Denied())
        await #expect(throws: BackupArchiveError.unsupported) { try await other.read(entry.url, password: nil) }
        let read = try await store.read(entry.url, password: nil)
        #expect(read.trusted && read.payload == source)
        #expect(await store.recognizes(id: read.id, digest: read.digest, source: .mk2))
    }

    @Test func portableFilesDeduplicateAndDetectDamage() throws {
        func encoded(_ seeds: [UInt64]) throws -> Data {
            try BackupDocument(id: UUID(), date: Date(), kind: .manual, payload: payload(seeds)).encode()
        }
        let single = try encoded([1]), repeated = try encoded([UInt64](repeating: 1, count: 15))
        #expect(repeated.count < single.count + 2048)
        for offset in [10, 42, repeated.count - 1] {
            var damaged = repeated
            damaged[offset] ^= 1
            #expect(throws: BackupArchiveError.invalid) { try BackupDocument.decode(damaged) }
        }
        #expect(throws: BackupArchiveError.invalid) { try BackupDocument.decode(repeated.dropLast()) }
    }

    @Test func expansionAndReferencesAreBounded() throws {
        func file(_ positions: [Any], list: [Any]) throws -> Data {
            let keys: [[String: Any]] = positions.map { ["appIcon": $0] }
            return try BackupIconFormat.pack(["keys": keys], list: list, magic: BackupIconFormat.portable)
        }
        let large = String(repeating: "A", count: 64 * 1024)
        let files = [
            try file([Int](repeating: 0, count: 1000), list: [large]), // 64 MB once expanded
            try file([1], list: [large]), try file([-1], list: [large]),
            try file([0], list: [large, "unused"]), try file(["inline"], list: []), try file([], list: [])
        ]
        for data in files {
            #expect(throws: BackupArchiveError.invalid) { try BackupDocument.decode(data) }
        }
        // The declared size must match exactly.
        for size: UInt32 in [0, 1, .max] {
            let content = withUnsafeBytes(of: size.bigEndian) { Data($0) } + files[1].dropFirst(46)
            let data = BackupIconFormat.portable + Data(SHA256.hash(data: content)) + content
            #expect(throws: BackupArchiveError.invalid) { try BackupDocument.decode(data) }
        }
    }

    @Test func versionOneStaysReadableAndUnchangedWithoutIcons() throws {
        func versionOne(_ document: BackupDocument) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            let body = try encoder.encode(document)
            return Data("ColaDeck1P".utf8) + Data(SHA256.hash(data: body)) + body
        }
        let old = BackupDocument(id: UUID(), date: Date(), kind: .automatic, payload: payload([1, 1, 2]))
        let bytes = try versionOne(old)
        #expect(try BackupDocument.decode(bytes) == old)
        let sealed = try BackupDocument.seal(bytes, password: "p")
        #expect(try BackupDocument.decode(BackupDocument.open(sealed, password: "p")) == old)

        let plain = BackupDocument(id: UUID(), date: Date(), kind: .manual, payload: payload([]))
        let encoded = try plain.encode()
        #expect(encoded.starts(with: Data("ColaDeck1P".utf8)))
        #expect(try BackupDocument.decode(encoded) == plain)
    }
}

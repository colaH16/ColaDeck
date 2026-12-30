import CryptoKit
import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-088. Shared icons of automatic exports. Synthetic icons and temporary folders only.
struct BackupCloudTests {
    private struct Denied: BackupVault {
        func load() throws -> String { throw BackupArchiveError.keychain }
        func store(_ password: String) throws { throw BackupArchiveError.keychain }
        func delete() throws { throw BackupArchiveError.keychain }
    }

    /// Runs once, at the start of the next export.
    private final class Hook: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (@Sendable () -> Void)?
        func set(_ action: @escaping @Sendable () -> Void) { lock.withLock { self.action = action } }
        func run() {
            let next = lock.withLock { () -> (@Sendable () -> Void)? in
                defer { action = nil }
                return action
            }
            next?()
        }
    }

    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var local: URL { root.appending(path: "local") }
    private var catalog: URL { local.appending(path: "catalog.json") }
    private var folder: URL { root.appending(path: "shared") }
    private var archive: BackupArchive { BackupArchive(root: local, vault: Denied(), computerName: { "Studio" }) }
    private var stranger: BackupArchive { BackupArchive(root: root.appending(path: "other"), vault: Denied()) }
    private let settings = BackupGeneral(UserDefaults(suiteName: UUID().uuidString)!)

    private func policy(_ count: Int = 50, encrypted: Bool = false) -> BackupPolicy {
        BackupPolicy(localCount: 1, localDays: 0, folder: folder, folderCount: count, folderDays: 0, encrypted: encrypted)
    }
    private func prepare() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    private func cleanup() { try? FileManager.default.removeItem(at: root) }

    private func device() throws -> URL {
        try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
    }
    private func icons() throws -> URL { try device().appending(path: "icons") }
    private func names(_ url: URL) throws -> Set<String> {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return Set(try FileManager.default.contentsOfDirectory(atPath: url.path))
    }
    private func exported(_ entry: BackupEntry) throws -> URL { try device().appending(path: entry.url.lastPathComponent) }
    private func size(_ url: URL) throws -> Int {
        let files = try #require(FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil))
        var total = 0
        for case let file as URL in files
        where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            total += try Data(contentsOf: file).count
        }
        return total
    }

    /// Opaque noise, so that compression alone cannot hide a repeated icon.
    private func tile(_ seed: UInt64) -> Tile {
        var state = seed &+ 1
        var bytes = [UInt8](repeating: 255, count: 64 * 64 * 4)
        for index in bytes.indices where index % 4 != 3 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            bytes[index] = UInt8(truncatingIfNeeded: state >> 33)
        }
        var tile = Tile(title: "sample-\(seed)", symbol: "app.fill", colorIndex: 1)
        tile.appIcon = AppIcon(rgba: Data(bytes))!
        return tile
    }
    private func payload(_ seeds: [UInt64]) -> BackupPayload {
        BackupPayload(board: Board(first: seeds.map { tile($0) }), settings: settings)
    }
    private func plainName(_ seed: UInt64) throws -> String {
        let document = BackupDocument(id: UUID(), date: Date(), kind: .automatic, payload: payload([seed]))
        return try #require(BackupIconFormat.split(document.body()).icons.first).receipt.name
    }

    @discardableResult
    private func export(_ seeds: [UInt64], _ policy: BackupPolicy, password: String? = nil,
                        kind: BackupKind = .automatic, from store: BackupArchive? = nil) async throws -> BackupEntry {
        let store = store ?? archive
        let entry = try await store.save(payload(seeds), kind: kind, policy: policy)
        try await store.flush(policy: policy, password: password)
        return entry
    }

    // AC-088
    @Test(arguments: [false, true])
    func repeatedExportsStoreEachIconOnce(encrypted: Bool) async throws {
        try prepare()
        defer { cleanup() }
        let policy = policy(encrypted: encrypted), password = encrypted ? "암호" : nil
        var entries: [BackupEntry] = []
        for _ in 0..<5 { entries.append(try await export([1, 2, 2, 3], policy, password: password)) }
        let first = try names(icons())
        #expect(first.count == 3)
        entries.append(try await export([1, 2, 4], policy, password: password))
        #expect(try names(icons()).count == 4 && names(icons()).isSuperset(of: first))

        let standalone = try entries.enumerated().reduce(0) { total, element in
            let item = element.element
            let document = BackupDocument(id: item.id, date: item.date, kind: .automatic,
                                          payload: payload(element.offset == 5 ? [1, 2, 4] : [1, 2, 2, 3]))
            let data = try document.encode()
            let old = encrypted ? try BackupDocument.seal(data, password: password) : data
            return total + old.count
        }
        let measured = try size(folder)
        #expect(measured * 3 < standalone)
        #expect(try await archive.status(policy: policy).folderBytes == Int64(measured))
        print("Synthetic 6 exports (encrypted=\(encrypted)): shared \(measured) bytes, standalone \(standalone) bytes")

        // Another Mac needs only the device folder, wherever it is.
        let moved = root.appending(path: "moved")
        try FileManager.default.moveItem(at: device(), to: moved)
        try FileManager.default.removeItem(at: local)
        for (index, entry) in entries.enumerated() {
            let file = moved.appending(path: entry.url.lastPathComponent)
            #expect(try Data(contentsOf: file).count < 8192)
            let read = try await stranger.read(file, password: password)
            #expect(read.payload == payload(index == 5 ? [1, 2, 4] : [1, 2, 2, 3]) && read.id == entry.id)
            #expect(!read.trusted && read.passwordAuthenticated == encrypted)
        }
    }

    // AC-088
    @Test func trustStaysIndependentOfThePassword() async throws {
        try prepare()
        defer { cleanup() }
        let plain = try await exported(export([1], policy()))
        let sealed = try await exported(export([1], policy(encrypted: true), password: "p"))
        for password in [nil, "p"] as [String?] {
            let own = try await archive.read(plain, password: password)
            #expect(own.trusted && !own.passwordAuthenticated)
            let foreign = try await stranger.read(plain, password: password)
            #expect(!foreign.trusted && !foreign.passwordAuthenticated)
        }
        let own = try await archive.read(sealed, password: "p")
        #expect(own.trusted && own.passwordAuthenticated)
        for password in [nil, "", "wrong"] as [String?] {
            await #expect(throws: BackupArchiveError.password) { try await stranger.read(sealed, password: password) }
        }
    }

    // AC-088
    @Test func encryptedFilesRevealNoContentsOrDigests() async throws {
        try prepare()
        defer { cleanup() }
        let policy = policy(encrypted: true)
        let store = archive
        try await store.save(payload([1, 2]), kind: .automatic, policy: policy)
        await #expect(throws: BackupArchiveError.password) { try await store.flush(policy: policy, password: nil) }
        #expect(try names(icons()).isEmpty)
        try await store.flush(policy: policy, password: "p")

        let known = Set([try plainName(1), try plainName(2)].map { String($0.prefix(64)) })
        let stored = try names(icons())
        #expect(stored.count == 2)
        #expect(stored.allSatisfy { $0.hasSuffix(".sealed") && !known.contains(String($0.prefix(64))) })
        for name in stored {
            let data = try Data(contentsOf: icons().appending(path: name))
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            #expect(!name.hasPrefix(digest) && data.range(of: Data("rgba".utf8)) == nil)
            // Neither an extracted icon nor its container is readable without the secret.
            #expect(throws: BackupArchiveError.self) { try BackupDocument.decode(data) }
        }
        let manifest = try #require(names(device()).first { $0 != "icons" })
        let data = try Data(contentsOf: device().appending(path: manifest))
        #expect(data.range(of: Data("sample-".utf8)) == nil)
    }

    // AC-088
    @Test func aNewPasswordKeepsOldIconsAndBackups() async throws {
        try prepare()
        defer { cleanup() }
        let policy = policy(encrypted: true)
        let old = try await exported(export([1, 2], policy, password: "before"))
        let before = try names(icons())
        let bytes = try Dictionary(uniqueKeysWithValues: before.map {
            ($0, try Data(contentsOf: icons().appending(path: $0)))
        })
        let new = try await exported(export([1, 2, 3], policy, password: "after"))
        // Password changes start a separate image pool even for unchanged pictures.
        #expect(try names(icons()).count == 5)
        let oldKey = try BackupCloudFormat.unseal(Data(contentsOf: old), password: "before").key
        let newKey = try BackupCloudFormat.unseal(Data(contentsOf: new), password: "after").key
        #expect(oldKey != newKey)
        for (name, data) in bytes { #expect(try Data(contentsOf: icons().appending(path: name)) == data) }
        #expect(try await stranger.read(old, password: "before").payload == payload([1, 2]))
        #expect(try await stranger.read(new, password: "after").payload == payload([1, 2, 3]))
        await #expect(throws: BackupArchiveError.password) { try await stranger.read(old, password: "after") }
        await #expect(throws: BackupArchiveError.password) { try await stranger.read(new, password: "before") }
    }

    // AC-088
    @Test(arguments: [false, true])
    func damagedMissingSwappedAndLinkedIconsFailClosed(encrypted: Bool) async throws {
        try prepare()
        defer { cleanup() }
        let password = encrypted ? "p" : nil
        let file = try await exported(export([1, 2], policy(encrypted: encrypted), password: password))
        let paths = try names(icons()).sorted().map { try icons().appending(path: $0) }
        let intact = try paths.map { try Data(contentsOf: $0) }
        let reader = stranger
        func rejected(_ error: BackupArchiveError = .invalid) async {
            await #expect(throws: error) { try await reader.read(file, password: password) }
        }

        for offset in [0, 12, intact[0].count / 2, intact[0].count - 1] {
            var damaged = intact[0]
            damaged[offset] ^= 1
            try damaged.write(to: paths[0])
            await rejected()
        }
        try intact[0].dropLast().write(to: paths[0])
        await rejected()
        try (intact[0] + Data(count: 1_000_000)).write(to: paths[0])
        await rejected()
        try intact[1].write(to: paths[0])
        await rejected()
        try FileManager.default.removeItem(at: paths[0])
        await rejected()
        let elsewhere = root.appending(path: "elsewhere")
        try intact[0].write(to: elsewhere)
        try FileManager.default.createSymbolicLink(at: paths[0], withDestinationURL: elsewhere)
        await rejected(.storage)
        try FileManager.default.removeItem(at: paths[0])
        try intact[0].write(to: paths[0])
        #expect(try await reader.read(file, password: password).payload == payload([1, 2]))

        let away = root.appending(path: "away")
        try FileManager.default.moveItem(at: icons(), to: away)
        await rejected(.storage)
        try FileManager.default.createSymbolicLink(at: icons(), withDestinationURL: away)
        await rejected(.storage)

        var manifest = try Data(contentsOf: file)
        manifest[manifest.count - 1] ^= 1
        try manifest.write(to: file)
        await rejected(encrypted ? .password : .invalid)
    }

    // AC-088
    @Test func manifestsAreBoundedAndCannotNamePaths() throws {
        func manifest(_ list: [Any]) throws -> Data {
            try BackupIconFormat.pack(["appIcon": 0], list: list, magic: BackupCloudFormat.plain)
        }
        func entry(_ byte: UInt8, size: Int) -> [String: Any] {
            ["digest": Data(repeating: byte, count: 32).base64EncodedString(), "size": size]
        }
        #expect(try BackupCloudFormat.unpack(manifest([entry(1, size: 10)]), encrypted: false).icons.count == 1)
        let half = BackupDocument.limit / 2 + 1
        let invalid: [[Any]] = [
            [], ["../../secret.icon"], [entry(1, size: 0)], [entry(1, size: -1)], [entry(1, size: .max)],
            [entry(1, size: 10), entry(1, size: 10)], [entry(1, size: half), entry(2, size: half)],
            [["digest": Data("../x".utf8).base64EncodedString(), "size": 10] as [String: Any]]
        ]
        for list in invalid {
            #expect(throws: BackupArchiveError.invalid) { try BackupCloudFormat.unpack(manifest(list), encrypted: false) }
        }
        let many = (0...BackupCloudFormat.maxIcons).map { index -> [String: Any] in
            ["digest": Data(SHA256.hash(data: Data(String(index).utf8))).base64EncodedString(), "size": 1]
        }
        #expect(throws: BackupArchiveError.invalid) { try BackupCloudFormat.unpack(manifest(many), encrypted: false) }

        // A small file that would expand far beyond the size in the manifest.
        let bomb = try BackupIconFormat.pack(String(repeating: "A", count: 4_000_000), list: [],
                                             magic: Data("ColaDeck1B".utf8))
        let receipt = BackupIconReceipt(Data("small".utf8))
        #expect(throws: BackupArchiveError.invalid) { try BackupCloudFormat.decode(bomb, as: receipt, secret: nil) }
    }

    // AC-088
    @Test func plainAndEncryptedFormsCannotBeMixed() async throws {
        try prepare()
        defer { cleanup() }
        let file = try await exported(export([1], policy()))
        let bytes = try Data(contentsOf: file)
        // A plain manifest in either envelope never gets the encrypted status.
        let ordinary = try device().appending(path: "ordinary")
        try BackupDocument.seal(bytes, password: "p").write(to: ordinary)
        await #expect(throws: BackupArchiveError.unsupported) { try await stranger.read(ordinary, password: "p") }
        let wrapped = try device().appending(path: "wrapped")
        try BackupCloudFormat.seal(bytes, key: BackupCloudSecret.random(), password: "p").write(to: wrapped)
        await #expect(throws: BackupArchiveError.unsupported) { try await stranger.read(wrapped, password: "p") }
    }

    // AC-088
    @Test(arguments: [false, true])
    func retentionDeletesOnlyUnusedOwnIcons(encrypted: Bool) async throws {
        try prepare()
        defer { cleanup() }
        let policy = policy(2, encrypted: encrypted), password = encrypted ? "p" : nil
        try await export([1, 2], policy, password: password)
        let first = try names(icons())
        let second = try await export([2, 3], policy, password: password)
        #expect(try names(icons()).count == 3)
        let foreign = try icons().appending(path: "foreign")
        try Data("mine".utf8).write(to: foreign)
        let third = try await export([3, 4], policy, password: password)
        let left = try names(icons())
        #expect(left.count == 4 && left.contains("foreign") && left.intersection(first).count == 1)
        for (entry, seeds) in [(second, [2, 3]), (third, [3, 4])] as [(BackupEntry, [UInt64])] {
            #expect(try await stranger.read(exported(entry), password: password).payload == payload(seeds))
        }
        let status = try await archive.status(policy: policy)
        #expect(status.folderBytes == Int64(try size(folder)) - 4)

        // An icon that was deleted can come back.
        let again = try await export([1, 4], policy, password: password)
        #expect(try await stranger.read(exported(again), password: password).payload == payload([1, 4]))
    }

    // AC-088
    @Test func unknownManifestsPostponeCleanup() async throws {
        try prepare()
        defer { cleanup() }
        let policy = policy(1, encrypted: true)
        let old = try await exported(export([1], policy, password: "p"))
        let copy = try device().appending(path: UUID().uuidString + ".coladeckbackup")
        try FileManager.default.copyItem(at: old, to: copy)
        try await export([2], policy, password: "p")
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(try names(icons()).count == 2)
        #expect(try await stranger.read(copy, password: "p").payload == payload([1]))

        // An unfinished file is just as uncertain. Without either, the next export catches up.
        try FileManager.default.removeItem(at: copy)
        let unfinished = try device().appending(path: ".\(UUID().uuidString).tmp")
        try Data().write(to: unfinished)
        try await export([2], policy, password: "p")
        #expect(try names(icons()).count == 2)
        try FileManager.default.removeItem(at: unfinished)
        try await export([2], policy, password: "p")
        #expect(try names(icons()).count == 1)
    }

    // AC-088
    @Test func changedAndForeignIconsAreNeverDeletedOrReplaced() async throws {
        try prepare()
        defer { cleanup() }
        let policy = policy(1)
        try await export([1], policy)
        let changed = try icons().appending(path: plainName(1))
        try Data("changed".utf8).write(to: changed)
        try await export([2], policy)
        #expect(try Data(contentsOf: changed) == Data("changed".utf8))

        // A damaged file at the needed name leads to a complete standalone copy.
        let entry = try await export([1, 3], policy)
        #expect(try Data(contentsOf: exported(entry)).starts(with: BackupIconFormat.portable))
        #expect(try await stranger.read(exported(entry), password: nil).payload == payload([1, 3]))
        #expect(try Data(contentsOf: changed) == Data("changed".utf8))
        #expect(try !names(icons()).contains(plainName(3)))

        // An intact icon that was there before us is used, but not ours to delete.
        try FileManager.default.removeItem(at: changed)
        let secret: BackupCloudSecret? = nil
        let document = BackupDocument(id: UUID(), date: Date(), kind: .automatic, payload: payload([1]))
        let icon = try #require(BackupIconFormat.split(document.body()).icons.first)
        try BackupCloudFormat.encode(icon, secret: secret).write(to: changed)
        let reused = try await export([1], policy)
        #expect(try Data(contentsOf: exported(reused)).starts(with: BackupCloudFormat.plain))
        try await export([2], policy)
        #expect(try names(icons()) == [plainName(1), plainName(2)])
    }

    // AC-088
    @Test func aQueuedSnapshotKeepsItsIcons() async throws {
        try prepare()
        defer { cleanup() }
        let policy = policy(1)
        try await export([1], policy)
        let hook = Hook()
        let store = BackupArchive(root: local, vault: Denied(), computerName: { "Studio" }, beforeExport: { hook.run() })
        try await store.save(payload([2]), kind: .automatic, policy: policy)
        let signal = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        hook.set {
            signal.continuation.yield(())
            #expect(release.wait(timeout: .now() + 5) == .success)
        }
        async let flush: Void = store.flush(policy: policy, password: nil)
        var iterator = signal.stream.makeAsyncIterator()
        _ = await iterator.next()
        let queued = try await store.save(payload([1]), kind: .automatic, policy: policy)
        release.signal()
        try await flush
        #expect(try names(icons()) == [plainName(1), plainName(2)])
        try await store.flush(policy: policy, password: nil)
        #expect(try await stranger.read(exported(queued), password: nil).payload == payload([1]))
        #expect(try names(icons()) == [plainName(1)])
    }

    // AC-088. Emulate a crash after publishing the manifest but before recording it.
    @Test(arguments: [false, true])
    func interruptedExportsAreAdoptedOrKept(changed: Bool) async throws {
        try prepare()
        defer { cleanup() }
        let policy = policy(1, encrypted: true)
        let hook = Hook(), saved = root.appending(path: "saved"), catalog = catalog
        hook.set { try? FileManager.default.copyItem(at: catalog, to: saved) }
        let store = BackupArchive(root: local, vault: Denied(), computerName: { "Studio" }, beforeExport: { hook.run() })
        let file = try await exported(export([1], policy, password: "p", from: store))
        let bytes = try Data(contentsOf: file)
        try Data(contentsOf: saved).write(to: catalog, options: .atomic)

        try await archive.flush(policy: policy, password: changed ? "new" : "p")
        #expect(try await archive.status(policy: policy).pending == 0)
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try names(icons()).count == (changed ? 2 : 1))
        #expect(try names(device()).count == (changed ? 3 : 2))
        try await export([2], policy, password: "p")
        // The unreadable manifest may still need the first icon.
        #expect(try names(icons()).count == (changed ? 3 : 1))
        if changed { #expect(try await stranger.read(file, password: "p").payload == payload([1])) }
    }

    // AC-088
    @Test func damagedCloudReferencesStopEverything() async throws {
        try prepare()
        defer { cleanup() }
        let policy = policy(2)
        try await export([1], policy)
        try await export([2], policy)
        let before = try names(icons())
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: catalog)) as? [String: Any])
        var records = try #require(object["records"] as? [[String: Any]])
        #expect(records.count == 2 && records.allSatisfy { $0["cloud"] != nil })
        records[1]["cloud"] = records[0]["cloud"]
        object["records"] = records
        try JSONSerialization.data(withJSONObject: object).write(to: catalog)
        await #expect(throws: BackupArchiveError.invalid) { try await export([3], policy) }
        #expect(try names(icons()) == before)
    }

    // AC-088
    @Test(arguments: [false, true])
    func otherKindsAndOldFilesStayStandalone(encrypted: Bool) async throws {
        try prepare()
        defer { cleanup() }
        let policy = policy(encrypted: encrypted), password = encrypted ? "p" : nil
        let manual = try await export([1, 1, 2], policy, password: password, kind: .manual)
        let empty = try await export([], policy, password: password)
        #expect(try names(device()) == [manual.url.lastPathComponent, empty.url.lastPathComponent])
        for (entry, seeds) in [(manual, [1, 1, 2]), (empty, [])] as [(BackupEntry, [UInt64])] {
            let alone = root.appending(path: "alone-" + entry.url.lastPathComponent)
            try FileManager.default.copyItem(at: exported(entry), to: alone)
            let data = try Data(contentsOf: alone)
            #expect(BackupDocument.isStandalone(data) && data.starts(with: Data("ColaDeck1E".utf8)) == encrypted)
            #expect(try await stranger.read(alone, password: password).payload == payload(seeds))
        }

        // An automatic copy written before icons were shared.
        let document = BackupDocument(id: UUID(), date: Date(), kind: .automatic, payload: payload([1, 2]))
        let bytes = try encrypted ? BackupDocument.seal(document.encode(), password: "p") : document.encode()
        let old = root.appending(path: "old.coladeckbackup")
        try bytes.write(to: old)
        #expect(try await stranger.read(old, password: password).payload == document.payload)
    }
}

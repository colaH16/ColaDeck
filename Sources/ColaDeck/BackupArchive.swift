import CryptoKit
import DeckCore
import Foundation

enum BackupKind: String, Codable, Sendable { case automatic, manual, protection }

struct BackupPolicy: Equatable, Sendable {
    var localCount = 50
    var localDays = 30
    var folder: URL? = nil
    var folderCount = 50
    var folderDays = 30
    var encrypted = true
}

struct BackupEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let date: Date
    let kind: BackupKind
    let url: URL
}

struct BackupRead: Equatable, Sendable {
    let payload: BackupPayload
    let id: UUID
    let trusted: Bool
    let digest: Data
    let date: Date
    /// The password opened this exact encrypted file. Independent of `trusted`,
    /// which means a receipt in the local catalog.
    var passwordAuthenticated: Bool = false
}

struct BackupStatus: Equatable, Sendable {
    let entries: [BackupEntry]
    let pending: Int
    let oldestPending: Date?
    let pendingSince: Date?
    let requiresPassword: Bool
    let localBytes: Int64
    let folderBytes: Int64
    let lastExport: Date?
    let missed: Int
    let firstMissed: Date?
    let lastMissed: Date?
    var newest: BackupEntry? { entries.first }
}

/// The catalog lives exclusively in Application Support. Neither a filename nor any
/// metadata supplied by an imported backup confers trust or permission to prune.
actor BackupArchive {
    private struct Receipt: Codable {
        let digest: Data
        let size: Int64

        init(_ data: Data) {
            digest = Data(SHA256.hash(data: data))
            size = Int64(data.count)
        }
    }

    private struct Record: Codable {
        let id: UUID
        let date: Date
        let kind: BackupKind
        var local: Receipt?
        var destination: String?
        let encrypted: Bool
        /// Sanitized when queued, so retries and pruning survive a renamed Mac.
        /// Absent in older records, whose folder is named by UUID only.
        let computer: String?
        var exported: Receipt?
        var alternateID: UUID?
        /// Positions in `Catalog.icons`, in the order of the snapshot's own list. Only for a local
        /// file with shared icons.
        var icons: [Int]?
        /// Identifiers in the `BackupCloudFolder` of an exported manifest. Nil for standalone copies.
        var cloud: [Int]?
        var exportName: String { (alternateID ?? id).uuidString + ".coladeckbackup" }

        var name: String { id.uuidString + ".coladeckbackup" }
        var pending: Bool { destination != nil && exported == nil }

        func entry(in root: URL) -> BackupEntry {
            BackupEntry(id: id, date: date, kind: kind, url: root.appending(path: name))
        }
    }

    private struct ExpiredExport: Sendable {
        let computer: String?
        let name: String
        let receipt: Receipt
    }

    /// A device folder at a destination, and its key in `Catalog.cloud`.
    private struct CloudPlace: Sendable {
        let key: String
        let name: String
    }

    private struct Cleanup: Sendable {
        var expired: [ExpiredExport] = []
        var places: [CloudPlace] = []
    }

    private struct Swept: Sendable {
        var retired = Set<String>()
        var icons = Set<Int>()
    }

    private struct Delivery: Codable {
        var lastExport: Date?
        var pendingSince: Date?
        var missed = 0
        var firstMissed: Date?
        var lastMissed: Date?

        mutating func miss(_ date: Date) {
            missed += 1
            firstMissed = min(firstMissed ?? date, date)
            lastMissed = max(lastMissed ?? date, date)
        }
    }

    private struct Catalog: Codable {
        var version = 1
        var model: DeckGrid?
        var device = UUID()
        var records: [Record] = [] // newest first, including saves in the same clock tick
        var deliveries: [String: Delivery] = [:]
        /// Every blob used by a record, once. A catalog with blobs has version 2, because an older
        /// app would drop this list and the blobs could no longer be pruned safely.
        var icons: [BackupIconReceipt]?
        var iconChecksum: Data?
        /// Shared icons of automatic exports. An older app drops this together with the references
        /// and checksum. Their files then count as unknown, so they are kept.
        var cloud: [String: BackupCloudFolder]?
        var cloudChecksum: Data?

        static func cloudPrefix(_ destination: String) -> String {
            (destination.count > 1 && destination.hasSuffix("/") ? String(destination.dropLast()) : destination) + "\n"
        }

        func cloudPlace(of record: Record, grid: DeckGrid) -> CloudPlace? {
            guard let destination = record.destination,
                  let name = try? BackupOrigin.folder(computer: record.computer, grid: grid, device: device)
            else { return nil }
            return CloudPlace(key: Self.cloudPrefix(destination) + name, name: name)
        }

        /// Like `referenceChecksum`: a damaged reference must never let a used icon be deleted.
        func cloudReferenceChecksum() throws -> Data? {
            guard let cloud else { return nil }
            struct Reference: Encodable {
                let id: UUID
                let digest: Data?
                let destination: String?
                let computer: String?
                let icons: [Int]
            }
            let references = records.compactMap { record in
                record.cloud.map { Reference(id: record.id, digest: record.exported?.digest,
                                             destination: record.destination, computer: record.computer, icons: $0) }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var hash = SHA256()
            hash.update(data: try encoder.encode(cloud))
            hash.update(data: try encoder.encode(references))
            return Data(hash.finalize())
        }

        func hasValidCloud(grid: DeckGrid) -> Bool {
            let known = (cloud ?? [:]).mapValues { Set($0.icons.map(\.id)) }
            return (cloud ?? [:]).allSatisfy { $0.value.isValid } && records.allSatisfy { record in
                guard let used = record.cloud else { return true }
                guard record.kind == .automatic, record.exported != nil, !used.isEmpty, Set(used).count == used.count,
                      let place = cloudPlace(of: record, grid: grid), let ids = known[place.key] else { return false }
                return used.allSatisfy(ids.contains)
            }
        }

        func usedCloudIcons(grid: DeckGrid) -> [String: Set<Int>] {
            var used: [String: Set<Int>] = [:]
            for record in records {
                guard let icons = record.cloud, let place = cloudPlace(of: record, grid: grid) else { continue }
                used[place.key, default: []].formUnion(icons)
            }
            return used
        }

        /// The device folders at a destination that still hold expired manifests or unused icons.
        func cloudCleanup(at destination: String, grid: DeckGrid) -> [CloudPlace] {
            let prefix = Self.cloudPrefix(destination)
            let used = usedCloudIcons(grid: grid)
            return (cloud ?? [:]).compactMap { key, folder in
                let live = used[key] ?? []
                guard key.hasPrefix(prefix),
                      !folder.retired.isEmpty || folder.icons.contains(where: { !live.contains($0.id) })
                else { return nil }
                return CloudPlace(key: key, name: String(key.dropFirst(prefix.count)))
            }
        }

        /// Detect damage even when a corrupted position still indexes another valid icon.
        /// Cover the snapshot identity and its exact receipt as well as the ordered table.
        /// This checksum is for corruption detection only, never for establishing origin.
        func referenceChecksum() throws -> Data? {
            guard let icons else { return nil }
            struct Reference: Encodable {
                let id: UUID
                let digest: Data
                let positions: [Int]
            }
            let references = records.compactMap { record -> Reference? in
                guard let local = record.local, let positions = record.icons else { return nil }
                return Reference(id: record.id, digest: local.digest, positions: positions)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var hash = SHA256()
            hash.update(data: try encoder.encode(icons))
            hash.update(data: try encoder.encode(references))
            return Data(hash.finalize())
        }

        /// Keep the catalog far below the file limit, however many snapshots and icons there are.
        private static let maxIcons = 50_000
        private static let maxReferences = 1_000_000
        /// Limits for new shared exports. Beyond them, copies are standalone.
        static let maxCloudIcons = 20_000
        static let maxCloudReferences = 500_000

        var hasValidIcons: Bool {
            let table = icons ?? []
            guard (version == 1) == table.isEmpty, table.count <= Self.maxIcons,
                  records.reduce(0, { $0 + ($1.icons?.count ?? 0) }) <= Self.maxReferences else { return false }
            return table.allSatisfy(\.isValid) && Set(table.map(\.digest)).count == table.count
                && records.allSatisfy { record in
                    guard let used = record.icons else { return true }
                    return record.kind == .automatic && record.local != nil && !used.isEmpty
                        && used.allSatisfy(table.indices.contains) && Set(used).count == used.count
                }
        }

        func receipts(of record: Record) -> [BackupIconReceipt] {
            guard let icons, let used = record.icons else { return [] }
            return used.map { icons[$0] }
        }

        func hasRoom(for added: [BackupIconReceipt]) -> Bool {
            let references = records.reduce(0) { $0 + ($1.icons?.count ?? 0) }
            return (icons?.count ?? 0) + added.count <= Self.maxIcons
                && references + added.count <= Self.maxReferences
        }

        mutating func adopt(_ added: [BackupIconReceipt]) -> [Int] {
            var table = icons ?? []
            var positions = Dictionary(uniqueKeysWithValues: table.enumerated().map { ($0.element.digest, $0.offset) })
            var result: [Int] = []
            for icon in added {
                let position = positions[icon.digest] ?? table.count
                if position == table.count {
                    positions[icon.digest] = position
                    table.append(icon)
                }
                result.append(position)
            }
            icons = table
            return result
        }

        /// Drops the blobs that no record uses anymore, and returns them.
        mutating func releaseIcons() -> [BackupIconReceipt] {
            let table = icons ?? []
            var positions = [Int?](repeating: nil, count: table.count)
            var kept: [BackupIconReceipt] = []
            for i in records.indices {
                guard let used = records[i].icons else { continue }
                var moved: [Int] = []
                for old in used {
                    if positions[old] == nil {
                        positions[old] = kept.count
                        kept.append(table[old])
                    }
                    if let position = positions[old] { moved.append(position) }
                }
                records[i].icons = moved
            }
            icons = kept.isEmpty ? nil : kept
            version = kept.isEmpty ? 1 : 2
            return table.indices.filter { positions[$0] == nil }.map { table[$0] }
        }
    }

    nonisolated let root: URL
    nonisolated let grid: DeckGrid
    private let vault: any BackupVault
    private let now: @Sendable () -> Date
    private let beforeExport: @Sendable () -> Void
    private let computerName: @Sendable () -> String?
    private var inFlight = Set<UUID>()
    private var destinations = Set<String>()
    private var retentionRevision = UUID()

    func policyWillChange() { retentionRevision = UUID() }
    private let queue = DispatchSerialQueue(label: "com.github.colaH16.ColaDeck.backups")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    init(root: URL, grid: DeckGrid = .mk2, vault: (any BackupVault)? = nil, now: @escaping @Sendable () -> Date = { Date() },
         computerName: @escaping @Sendable () -> String? = { BackupOrigin.computerName() },
         beforeExport: @escaping @Sendable () -> Void = {}) {
        self.beforeExport = beforeExport
        self.computerName = computerName
        self.root = root
        self.grid = grid
        self.vault = vault ?? BackupKeychain(grid: grid)
        self.now = now
    }

    private static func location(_ url: URL) -> String {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    func loadPassword() throws -> String { try vault.load() }
    func storePassword(_ password: String) throws { try vault.store(password) }
    func deletePassword() throws { try vault.delete() }

    private func catalog(_ directory: BackupDirectory) throws -> Catalog {
        try Self.catalog(directory, grid: grid)
    }

    private static func catalog(_ directory: BackupDirectory, grid: DeckGrid) throws -> Catalog {
        guard let data = try directory.bytes("catalog.json") else { return Catalog(model: grid == .mk2 ? nil : grid) }
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        guard (1...2).contains(catalog.version), (catalog.model ?? .mk2) == grid else { throw BackupArchiveError.unsupported }
        guard catalog.hasValidIcons, try catalog.referenceChecksum() == catalog.iconChecksum,
              catalog.hasValidCloud(grid: grid), try catalog.cloudReferenceChecksum() == catalog.cloudChecksum else {
            throw BackupArchiveError.invalid
        }
        return catalog
    }

    /// The caller holds the lock on `local`, which also covers writing the blobs of a new snapshot.
    /// Nothing is deleted before the catalog that no longer refers to it is on disk.
    private static func commit(_ index: inout Catalog, expired: [(String, Receipt)] = [],
                               in local: BackupDirectory) throws {
        let released = index.releaseIcons()
        index.iconChecksum = try index.referenceChecksum()
        index.cloudChecksum = try index.cloudReferenceChecksum()
        try local.write(JSONEncoder().encode(index), name: "catalog.json", replace: true)
        prune(expired, in: local)
        BackupIconStore.prune(released, in: local)
    }

    // Provider I/O may stall indefinitely. Leave the local actor free to record saves,
    // including when the first read on launch races a pending export.
    private static func providerIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    private static func decode(_ url: URL, password: String?, root: URL, grid: DeckGrid) throws -> (BackupDocument, Data, Bool) {
        let parent = url.deletingLastPathComponent()
        let directory = try BackupDirectory(parent)
        guard let data = try directory.bytes(url.lastPathComponent) else { throw BackupArchiveError.invalid }
        let digest = Receipt(data).digest
        if data.starts(with: BackupIconFormat.local) {
            guard location(parent) == location(root) else { throw BackupArchiveError.unsupported }
            return (try shared(data, digest: digest, name: url.lastPathComponent, in: directory, grid: grid), digest, false)
        }
        if BackupCloudFormat.isManifest(data) {
            // Only the outermost file counts. A manifest inside an ordinary envelope is unsupported.
            let opened = try BackupCloudStore.open(data, password: password, in: directory)
            return (opened.document, digest, opened.key != nil)
        }
        let opened = try BackupDocument.unlock(data, password: password)
        return (try BackupDocument.decode(opened.data), digest, opened.authenticated)
    }

    /// Opens a snapshot with shared icons in an archive folder. Only an exact receipt in the catalog
    /// of that same folder may name the blobs to read.
    private static func shared(_ data: Data, digest: Data, name: String, in directory: BackupDirectory,
                               grid: DeckGrid) throws -> BackupDocument {
        let index = try catalog(directory, grid: grid)
        guard let record = index.records.first(where: { $0.name == name && $0.local?.digest == digest }) else {
            throw BackupArchiveError.invalid
        }
        let document = try BackupIconStore.open(data, icons: index.receipts(of: record), in: directory)
        guard document.id == record.id, document.kind == .automatic, document.payload.board.grid == grid else { throw BackupArchiveError.invalid }
        return document
    }

    // External file providers may never complete. Bound the preview and final
    // read without waiting for a stuck file descriptor on cancellation.
    static func boundedRead<T: Sendable>(_ read: @escaping @Sendable () throws -> T) async throws -> T {
        let input = AsyncThrowingStream<T, Error> { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    continuation.yield(try read())
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30) {
                continuation.finish(throwing: BackupArchiveError.storage)
            }
        }
        var iterator = input.makeAsyncIterator()
        guard let value = try await iterator.next() else { throw CancellationError() }
        return value
    }

    func read(_ url: URL, password: String?) async throws -> BackupRead {
        let (document, digest, authenticated) = try await Self.boundedRead { [root, grid] in
            try Self.decode(url, password: password, root: root, grid: grid)
        }
        let trusted = recognizes(id: document.id, digest: digest, source: document.payload.board.grid)
        return BackupRead(payload: document.payload, id: document.id, trusted: trusted, digest: digest, date: document.date,
                          passwordAuthenticated: authenticated)
    }

    /// Cross-model trust needs an exact receipt from the source catalog.
    /// The decoded model alone is not evidence of origin.
    func recognizes(id: UUID, digest: Data, source: DeckGrid) -> Bool {
        guard grid == source, let index = try? catalog(BackupDirectory(root)) else { return false }
        return index.records.contains {
            $0.id == id && ($0.local?.digest == digest || $0.exported?.digest == digest)
        }
    }

    func status(policy: BackupPolicy) throws -> BackupStatus {
        let index = try catalog(BackupDirectory(root, create: true))
        let local = index.records.filter { $0.local != nil }
        let folder = policy.folder?.path(percentEncoded: false)
        let copies = index.records.filter { $0.destination != nil && $0.destination == folder }
        let pending = copies.filter(\.pending)
        let delivery = index.deliveries[folder ?? ""] ?? Delivery()
        let snapshotBytes = local.reduce(Int64(0)) { $0 + ($1.local?.size ?? 0) }
        // Shared icons count once, however many snapshots use them.
        let iconBytes = (index.icons ?? []).reduce(Int64(0)) { $0 + Int64($1.size) }
        let prefix = folder.map(Catalog.cloudPrefix)
        let cloudBytes = (index.cloud ?? [:]).reduce(Int64(0)) { total, item in
            guard let prefix, item.key.hasPrefix(prefix) else { return total }
            return item.value.icons.reduce(total) { $0 + $1.size }
        }
        return BackupStatus(
            entries: local.map { $0.entry(in: root) }, pending: pending.count, oldestPending: pending.last?.date,
            pendingSince: delivery.pendingSince ?? pending.last?.date,
            requiresPassword: !pending.isEmpty && (policy.encrypted || pending.contains(where: \.encrypted)),
            localBytes: snapshotBytes + iconBytes,
            folderBytes: copies.reduce(cloudBytes) { $0 + ($1.exported?.size ?? 0) },
            lastExport: delivery.lastExport, missed: delivery.missed,
            firstMissed: delivery.firstMissed, lastMissed: delivery.lastMissed)
    }

    @discardableResult
    func save(_ payload: BackupPayload, kind: BackupKind, policy: BackupPolicy, protecting: UUID? = nil,
              commandOnly: Bool = false) throws -> BackupEntry {
        guard payload.board.grid == grid else { throw BackupProblem.changed }
        let local = try BackupDirectory(root, create: true)
        try local.lock()
        var index = try catalog(local)
        let document = BackupDocument(id: UUID(), date: now(), kind: kind, payload: payload)
        // If icons cannot be shared, for example because a blob is damaged, the snapshot still gets
        // saved with its own copies. Invalid contents fail again in `encode`.
        var shared: (data: Data, icons: [BackupIconReceipt])?
        if kind == .automatic {
            shared = try? BackupIconStore.save(document, in: local, fits: { index.hasRoom(for: $0) })
        }
        let data = try shared?.data ?? document.encode()
        let destination = kind == .protection ? nil : policy.folder?.path(percentEncoded: false)
        let record = Record(id: document.id, date: document.date, kind: kind, local: Receipt(data),
                            destination: destination, encrypted: policy.encrypted,
                            computer: destination == nil ? nil : BackupOrigin.sanitized(computerName()),
                            icons: shared.map { index.adopt($0.icons) })
        try local.write(data, name: record.name)
        index.records.insert(record, at: 0)
        if let folder = record.destination {
            // Rotating the oldest item must not postpone a scheduled flush.
            if index.deliveries[folder]?.pendingSince == nil {
                index.deliveries[folder, default: Delivery()].pendingSince = record.date
            }
            // A separate process cannot know which copies the editor is sending or its latest retention settings.
            if commandOnly {
                try Self.commit(&index, in: local)
                return record.entry(in: root)
            }
            // A queued copy is pinned locally until delivered or outside folder retention.
            let keep = retained(index.records.filter { $0.destination == folder },
                                count: policy.folderCount, days: policy.folderDays, today: document.date)
            for i in index.records.indices {
                let old = index.records[i]
                guard old.pending, old.destination == folder, !inFlight.contains(old.id), !keep.contains(old.id) else { continue }
                index.deliveries[folder, default: Delivery()].miss(old.date)
                index.records[i].destination = nil
            }
        }
        let expired = rotateLocal(&index, policy: policy, today: document.date, protecting: protecting)
        try Self.commit(&index, expired: expired, in: local)
        return record.entry(in: root)
    }

    private struct Export: Sendable {
        let receipt: Receipt
        var alternate: UUID?
        /// Nil for a standalone copy.
        var icons: [BackupCloudFile]?
    }

    private struct Batch: Sendable {
        var completed: [UUID: Export] = [:]
        var failure: (any Error)?
    }

    /// Stores the secret of every folder that may get shared icons before anything is written there.
    /// An interrupted export can then be adopted, and never leaves icons with a forgotten secret.
    private func prepareCloud(_ index: Catalog, pending: [Record]) throws -> Catalog {
        func missing(_ index: Catalog) -> Set<String> {
            Set(pending.filter { $0.kind == .automatic }.compactMap { index.cloudPlace(of: $0, grid: grid)?.key })
                .subtracting((index.cloud ?? [:]).keys)
        }
        guard !missing(index).isEmpty else { return index }
        let local = try BackupDirectory(root)
        try local.lock()
        var latest = try catalog(local)
        guard latest.device == index.device else { throw BackupArchiveError.storage }
        var folders = latest.cloud ?? [:]
        for key in missing(latest) { folders[key] = BackupCloudFolder() }
        latest.cloud = folders
        try Self.commit(&latest, in: local)
        return latest
    }

    /// Excludes another process with the same archive from exporting to, or cleaning, one device
    /// folder. Held on this Mac, because not every file provider supports locks.
    private static func exportLock(_ key: String, in local: BackupDirectory) throws -> BackupDirectory {
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let lock = try local.child("exports", create: true).child(name, create: true)
        try lock.lock()
        return lock
    }

    static func deliveryLock(for url: URL, in local: BackupDirectory) throws -> BackupDirectory {
        try exportLock("delivery\0" + location(url), in: local)
    }

    /// AC-089. The command must not drain a pre-existing queue or report another delivery as its own.
    func flushManual(id: UUID, policy: BackupPolicy, password: String?) async throws {
        guard let folder = policy.folder?.path(percentEncoded: false) else { throw BackupArchiveError.storage }
        try await deliver(policy: policy, password: password, only: id)
        let records = try catalog(BackupDirectory(root)).records
        guard records.contains(where: {
            $0.id == id && $0.kind == .manual && $0.destination == folder && $0.exported != nil
        }) else { throw BackupArchiveError.storage }
    }

    func flush(policy: BackupPolicy, password: String?) async throws {
        try await deliver(policy: policy, password: password, only: nil)
    }

    private func deliver(policy: BackupPolicy, password: String?, only requested: UUID?) async throws {
        guard let url = policy.folder else { return }

        let revision = retentionRevision
        // A CLI process and the editor have separate actors. Serialize provider writers
        // across processes without blocking local saves on slow provider I/O.
        let delivery = try Self.deliveryLock(for: url, in: BackupDirectory(root))
        defer { withExtendedLifetime(delivery) {} }
        let snapshot = try catalog(BackupDirectory(root))
        let folder = url.path(percentEncoded: false)
        let candidates = snapshot.records.filter { item in
            item.destination == folder && item.pending
                && (requested == nil || (item.id == requested && item.kind == .manual))
        }
        guard !candidates.isEmpty else { return }
        guard destinations.insert(folder).inserted else { throw BackupArchiveError.storage }
        let ids = Set(candidates.map(\.id))
        inFlight.formUnion(ids)
        defer {
            inFlight.subtract(ids)
            destinations.remove(folder)
        }
        let device = snapshot.device
        let index = try prepareCloud(snapshot, pending: candidates)
        // Catalog compaction can move icon positions. Resolve records against this same index.
        let pending = index.records.filter { ids.contains($0.id) && $0.pending && $0.destination == folder }
        guard pending.count == ids.count else { throw BackupArchiveError.storage }
        let batch = try await Self.providerIO { [root, grid, beforeExport] in
            let local = try BackupDirectory(root)
            let parent = try BackupDirectory(url)
            var batch = Batch()
            var folders = index.cloud ?? [:]
            var stored = folders.values.reduce(0) { $0 + $1.icons.count }
            var references = index.records.reduce(0) { $0 + ($1.cloud?.count ?? 0) }
            for item in pending {
                do {
                    beforeExport()
                    let name = try BackupOrigin.folder(computer: item.computer, grid: grid, device: device)
                    let target = try parent.child(name, create: true)
                    let key = item.kind == .automatic ? index.cloudPlace(of: item, grid: grid)?.key : nil
                    let lock = try key.map { try Self.exportLock($0, in: local) }
                    let result = try withExtendedLifetime(lock) {
                        try Self.export(item, icons: index.receipts(of: item), local: local, target: target,
                                        encrypted: policy.encrypted || item.encrypted, password: password,
                                        cloud: key.flatMap { folders[$0] },
                                        fits: { stored + $0 <= Catalog.maxCloudIcons
                                            && references + $0 <= Catalog.maxCloudReferences })
                    }
                    if let key, let icons = result.icons {
                        _ = folders[key]?.adopt(icons)
                        stored = folders.values.reduce(0) { $0 + $1.icons.count }
                        references += icons.count
                    }
                    batch.completed[item.id] = result
                } catch {
                    batch.failure = error
                }
            }
            return batch
        }
        if !batch.completed.isEmpty {
            let cleanup = try merge(batch, device: device, folder: folder, policy: policy,
                                    revision: requested == nil ? revision : nil, newest: snapshot.records.first?.id)
            if !cleanup.expired.isEmpty {
                // Cleanup is best effort. Delivery was already verified and committed.
                try? await Self.providerIO { [grid] in
                    let parent = try BackupDirectory(url)
                    for item in cleanup.expired {
                        guard let name = try? BackupOrigin.folder(computer: item.computer, grid: grid, device: device),
                              let target = try? parent.child(name, create: false) else { continue }
                        Self.prune([(item.name, item.receipt)], in: target)
                    }
                }
            }
            if batch.failure == nil, !cleanup.places.isEmpty {
                // `destinations` still keeps other exports of this archive out of the folder.
                let swept = try? await Self.providerIO { [root, grid] in
                    var result: [String: Swept] = [:]
                    for place in cleanup.places {
                        result[place.key] = try? Self.sweep(place, at: url, root: root, grid: grid)
                    }
                    return result
                }
                if let swept { try? settle(swept) }
            }
        }
        if let failure = batch.failure { throw failure }
    }

    /// Deletes icons that no export needs anymore. It gives up unless every entry of the device
    /// folder is understood: a manifest missing from the catalog, for example from an interrupted
    /// export or a copy made by the user, may need any of the icons.
    private static func sweep(_ place: CloudPlace, at url: URL, root: URL, grid: DeckGrid) throws -> Swept {
        let local = try BackupDirectory(root)
        let lock = try exportLock(place.key, in: local)
        return try withExtendedLifetime(lock) {
            var result = Swept()
            // Read under the lock, so it covers every finished export of this archive.
            let index = try catalog(local, grid: grid)
            guard let folder = index.cloud?[place.key] else { return result }
            let target = try BackupDirectory(url).child(place.name, create: false)
            for (name, digest) in folder.retired where (try? target.prune(name, digest: digest)) != nil {
                result.retired.insert(name)
            }

            let owned = index.records.filter { index.cloudPlace(of: $0, grid: grid)?.key == place.key }
            var used = Set<Int>()
            var manifests: [String: Data] = [:]
            for record in owned {
                if let exported = record.exported {
                    guard let icons = record.cloud else { continue }
                    used.formUnion(icons)
                    manifests[record.exportName] = exported.digest
                } else if record.kind == .automatic {
                    // A pending publication can use any password generation. Keep the whole
                    // pool until all automatic snapshots have delivery receipts.
                    return result
                }
            }
            let unused = folder.icons.filter { !used.contains($0.id) }
            guard !unused.isEmpty, let entries = try? target.names() else { return result }
            for name in entries where name != BackupCloudStore.folder && name != ".DS_Store" {
                guard name.hasSuffix(".coladeckbackup"), let head = try? target.head(name, count: 10) else { return result }
                if BackupDocument.isStandalone(head) { continue }
                guard BackupCloudFormat.isManifest(head), let digest = manifests[name],
                      let data = try? target.bytes(name), Receipt(data).digest == digest else { return result }
            }
            guard let icons = try? target.child(BackupCloudStore.folder, create: false) else { return result }
            for icon in unused {
                // Files that changed, or that we did not write, stay. We only stop tracking them.
                if let digest = icon.digest, (try? icons.prune(icon.name, digest: digest)) == nil { continue }
                result.icons.insert(icon.id)
            }
            return result
        }
    }

    private func settle(_ swept: [String: Swept]) throws {
        guard swept.values.contains(where: { !$0.retired.isEmpty || !$0.icons.isEmpty }) else { return }
        let local = try BackupDirectory(root)
        try local.lock()
        var index = try catalog(local)
        let used = index.usedCloudIcons(grid: grid)
        for (key, result) in swept {
            for name in result.retired { index.cloud?[key]?.retired[name] = nil }
            index.cloud?[key]?.forget(result.icons.subtracting(used[key] ?? []))
        }
        try Self.commit(&index, in: local)
    }

    /// Rebase the delivery receipts onto the latest local catalog under a short lock.
    /// Never carry that lock (or a mutable catalog) across a suspension.
    private func merge(_ batch: Batch, device: UUID, folder: String, policy: BackupPolicy,
                       revision: UUID?, newest: UUID?) throws -> Cleanup {
        let local = try BackupDirectory(root)
        try local.lock()
        var index = try catalog(local)
        guard index.device == device else { throw BackupArchiveError.storage }
        var verified: UUID?
        for i in index.records.indices {
            let item = index.records[i]
            guard item.destination == folder, item.pending, let result = batch.completed[item.id] else { continue }
            index.records[i].exported = result.receipt
            index.records[i].alternateID = result.alternate
            if let icons = result.icons, let place = index.cloudPlace(of: item, grid: grid) {
                index.records[i].cloud = index.cloud?[place.key]?.adopt(icons)
            }
            if verified == nil { verified = item.id }
        }
        guard let verified else { throw BackupArchiveError.storage }
        let date = now()
        index.deliveries[folder, default: Delivery()].lastExport = date
        let copies = index.records.filter { $0.destination == folder }
        let remaining = copies.filter(\.pending)
        if !remaining.contains(where: { inFlight.contains($0.id) }) {
            index.deliveries[folder]?.pendingSince = remaining.last?.date
        }
        // A delayed completion may acknowledge its own files, but must not prune
        // under superseded settings or across a concurrent save or restore.
        guard retentionRevision == revision, index.records.first?.id == newest else {
            try Self.commit(&index, in: local)
            return Cleanup()
        }
        var keep = retained(copies.filter { $0.exported != nil },
                            count: policy.folderCount, days: policy.folderDays, today: date)
        keep.insert(verified)
        var expired: [ExpiredExport] = []
        for i in index.records.indices {
            let item = index.records[i]
            guard item.destination == folder, let receipt = item.exported, !keep.contains(item.id) else { continue }
            expired.append(ExpiredExport(computer: item.computer, name: item.exportName, receipt: receipt))
            if item.cloud != nil, let place = index.cloudPlace(of: item, grid: grid) {
                index.cloud?[place.key]?.retired[item.exportName] = receipt.digest
            }
            index.records[i].destination = nil
            index.records[i].exported = nil
            index.records[i].cloud = nil
        }
        let released = rotateLocal(&index, policy: policy, today: date, protecting: verified, keepProtections: true)
        try Self.commit(&index, expired: released, in: local)
        return Cleanup(expired: expired, places: index.cloudCleanup(at: folder, grid: grid))
    }

    /// With `cloud`, an automatic snapshot with icons becomes a manifest that shares them. If they
    /// cannot be shared, and for everything else, the copy is standalone.
    private static func export(_ item: Record, icons: [BackupIconReceipt], local: BackupDirectory, target: BackupDirectory,
                               encrypted: Bool, password: String?, cloud: BackupCloudFolder?,
                               fits: (Int) -> Bool) throws -> Export {
        guard let stored = try local.bytes(item.name), Receipt(stored).digest == item.local?.digest else {
            throw BackupArchiveError.invalid
        }
        // References to the icons of this archive never leave the Mac.
        let isShared = stored.starts(with: BackupIconFormat.local)
        let document = isShared ? try BackupIconStore.open(stored, icons: icons, in: local) : try BackupDocument.decode(stored)
        guard document.id == item.id, document.kind == item.kind else { throw BackupArchiveError.invalid }
        func standalone() throws -> Data { isShared ? try document.encode() : stored }

        var alternate: UUID?
        if let existing = try target.bytes(item.name) {
            // An interruption may have left a complete copy with a previous password.
            // Only adopt an exact match. Otherwise leave it untouched and publish under a fresh name.
            if BackupCloudFormat.isManifest(existing) {
                if let cloud, let files = try? BackupCloudStore.adopt(existing, as: document, folder: cloud,
                                                                      encrypted: encrypted, password: password, in: target) {
                    return Export(receipt: Receipt(existing), icons: files)
                }
            } else {
                let bytes = try standalone()
                if (existing != bytes) == encrypted,
                   (try? BackupDocument.open(existing, password: password)) == bytes {
                    return Export(receipt: Receipt(existing))
                }
            }
            alternate = UUID()
        }
        let name = (alternate ?? item.id).uuidString + ".coladeckbackup"
        if let cloud, let shared = try BackupCloudStore.save(document, folder: cloud, encrypted: encrypted,
                                                             password: password, in: target, fits: fits) {
            // Every icon was read back. Only now does the manifest appear.
            try target.write(shared.data, name: name)
            return Export(receipt: Receipt(shared.data), alternate: alternate, icons: shared.files)
        }
        let bytes = try standalone()
        let data = encrypted ? try BackupDocument.seal(bytes, password: password) : bytes
        try target.write(data, name: name)
        return Export(receipt: Receipt(data), alternate: alternate)
    }

    private func rotateLocal(_ index: inout Catalog, policy: BackupPolicy, today: Date,
                             protecting verified: UUID? = nil, keepProtections: Bool = false) -> [(String, Receipt)] {
        let copies = index.records.filter { $0.local != nil }
        let keep = retained(copies, count: policy.localCount, days: policy.localDays, today: today)
        var expired: [(String, Receipt)] = []
        for i in index.records.indices {
            let item = index.records[i]
            if keepProtections && item.kind == .protection { continue }
            guard let receipt = item.local, !item.pending, item.id != verified, !keep.contains(item.id) else { continue }
            expired.append((item.name, receipt))
            index.records[i].local = nil
            index.records[i].icons = nil
        }
        index.records.removeAll { $0.local == nil && $0.exported == nil }
        return expired
    }

    private func retained(_ copies: [Record], count: Int, days: Int, today: Date) -> Set<UUID> {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: today)
        var dates = Set<Date>()
        var recent = max(1, count), protections = 5
        var keep = Set<UUID>()
        for record in copies {
            switch record.kind {
            case .manual:
                keep.insert(record.id)
            case .protection:
                if protections > 0 { keep.insert(record.id); protections -= 1 }
            case .automatic:
                let day = calendar.startOfDay(for: record.date)
                let age = calendar.dateComponents([.day], from: day, to: start).day ?? Int.max
                let daily = days > 0 && age < days && dates.insert(day).inserted
                if recent > 0 || daily { keep.insert(record.id) }
                if recent > 0 { recent -= 1 }
            }
        }
        return keep
    }

    private static func prune(_ expired: [(String, Receipt)], in directory: BackupDirectory) {
        for (name, receipt) in expired {
            // A failed cleanup leaves an extra file. It cannot invalidate a committed backup.
            try? directory.prune(name, digest: receipt.digest)
        }
    }
}

import CryptoKit
import Foundation

/// An icon file as found or written during one export.
struct BackupCloudFile: Equatable, Sendable {
    let name: String
    /// Of the stored file. Nil if it was already there and we cannot tell that we wrote it.
    let digest: Data?
    let size: Int64
}

/// What this Mac knows about one of its own export folders. Kept in the private catalog only.
struct BackupCloudFolder: Codable, Sendable {
    struct Icon: Codable, Sendable {
        let id: Int
        let name: String
        /// Without a digest the file is never deleted.
        var digest: Data?
        var size: Int64
    }

    let key: Data
    private(set) var next = 0
    private(set) var icons: [Icon] = []
    /// Expired manifests by name, until their removal succeeded.
    var retired: [String: Data] = [:]

    init() { key = BackupCloudSecret.random() }

    var isValid: Bool {
        next >= 0 && next < Int.max - 1_000_000 && key.count == BackupCloudSecret.size
            && Set(icons.map(\.id)).count == icons.count && Set(icons.map(\.name)).count == icons.count
            && icons.allSatisfy {
                (0..<max(next, 0)).contains($0.id) && $0.size >= 0 && BackupOrigin.isComponent($0.name)
                    && ($0.digest?.count ?? SHA256.byteCount) == SHA256.byteCount
            }
            && retired.allSatisfy { BackupOrigin.isComponent($0.key) && $0.value.count == SHA256.byteCount }
    }

    /// Returns the identifiers of the files, adding those that are new.
    mutating func adopt(_ files: [BackupCloudFile]) -> [Int] {
        var positions = Dictionary(uniqueKeysWithValues: icons.enumerated().map { ($0.element.name, $0.offset) })
        return files.map { file in
            if let position = positions[file.name] {
                icons[position].digest = file.digest
                icons[position].size = file.size
                return icons[position].id
            }
            positions[file.name] = icons.count
            icons.append(Icon(id: next, name: file.name, digest: file.digest, size: file.size))
            next += 1
            return next - 1
        }
    }

    mutating func forget(_ ids: Set<Int>) { icons.removeAll { ids.contains($0.id) } }
}

/// AC-088. Icons shared by the automatic exports in one device folder. Files are written once, never
/// replaced, and verified before the manifest that needs them is published.
enum BackupCloudStore {
    static let folder = "icons"

    /// Returns nil if the document must be exported with its own icons instead: it has none, `fits`
    /// rejects them, or an existing file is damaged or foreign. A password problem is always thrown,
    /// before anything is written.
    static func save(_ document: BackupDocument, folder: BackupCloudFolder, encrypted: Bool, password: String?,
                     in root: BackupDirectory, fits: (Int) -> Bool) throws -> (data: Data, files: [BackupCloudFile])? {
        guard document.kind == .automatic else { return nil }
        try document.payload.validate()
        let (stripped, icons) = try BackupIconFormat.split(document.body())
        guard (1...BackupCloudFormat.maxIcons).contains(icons.count), fits(icons.count) else { return nil }
        let key = encrypted ? try BackupDocument.cloudKey(password, folderSalt: folder.key) : nil
        let secret = try key.map(BackupCloudSecret.init)
        let body = try BackupCloudFormat.body(stripped, icons: icons.map(\.receipt), encrypted: encrypted)
        let data = try key.map { try BackupCloudFormat.seal(body, key: $0, password: password) } ?? body
        guard data.count <= BackupDocument.limit,
              let files = try? publish(icons, folder: folder, secret: secret, in: root),
              (try? read(body, secret: secret, in: root)) == document else { return nil }
        return (data, files)
    }

    /// Accepts a manifest left by an interrupted export if it is complete, holds this document, and
    /// has the wanted protection. Returns its icon files.
    static func adopt(_ data: Data, as document: BackupDocument, folder: BackupCloudFolder, encrypted: Bool,
                      password: String?, in root: BackupDirectory) throws -> [BackupCloudFile] {
        guard data.starts(with: encrypted ? BackupCloudFormat.sealed : BackupCloudFormat.plain) else {
            throw BackupArchiveError.invalid
        }
        let opened = try open(data, password: password, in: root)
        let key = encrypted ? try BackupDocument.cloudKey(password, folderSalt: folder.key) : nil
        guard opened.document == document, opened.key == key else {
            throw BackupArchiveError.invalid
        }
        let icons = try BackupIconFormat.split(document.body()).icons
        return try publish(icons, folder: folder, secret: key.map(BackupCloudSecret.init), in: root)
    }

    /// Needs only the manifest, its sibling `icons` folder, and the password if there is one.
    static func open(_ data: Data, password: String?,
                     in root: BackupDirectory) throws -> (document: BackupDocument, key: Data?) {
        guard data.starts(with: BackupCloudFormat.sealed) else { return (try read(data, secret: nil, in: root), nil) }
        let (body, key) = try BackupCloudFormat.unseal(data, password: password)
        return (try read(body, secret: BackupCloudSecret(key), in: root), key)
    }

    private static func read(_ body: Data, secret: BackupCloudSecret?, in root: BackupDirectory) throws -> BackupDocument {
        let (stripped, icons) = try BackupCloudFormat.unpack(body, encrypted: secret != nil)
        let directory = try root.child(folder, create: false)
        let values = try icons.map { icon -> (value: Any, size: Int) in
            guard let data = try directory.bytes(BackupCloudFormat.name(icon, secret: secret),
                                                 limit: BackupCloudFormat.fileLimit(icon))
            else { throw BackupArchiveError.invalid }
            return (try BackupCloudFormat.decode(data, as: icon, secret: secret), icon.size)
        }
        let document = try BackupDocument.parse(BackupIconFormat.join(stripped, icons: values))
        guard document.kind == .automatic else { throw BackupArchiveError.invalid }
        return document
    }

    /// Checks every existing file before writing the first new one.
    private static func publish(_ icons: [BackupIconFormat.Icon], folder state: BackupCloudFolder,
                                secret: BackupCloudSecret?, in root: BackupDirectory) throws -> [BackupCloudFile] {
        let directory = try root.child(folder, create: true)
        let known = Dictionary(uniqueKeysWithValues: state.icons.map { ($0.name, $0.digest) })
        var files: [BackupCloudFile] = []
        var missing: [BackupIconFormat.Icon] = []
        for icon in icons {
            let name = BackupCloudFormat.name(icon.receipt, secret: secret)
            guard let data = try directory.bytes(name, limit: BackupCloudFormat.fileLimit(icon.receipt)) else {
                missing.append(icon)
                continue
            }
            _ = try BackupCloudFormat.decode(data, as: icon.receipt, secret: secret)
            let digest = Data(SHA256.hash(data: data))
            // Only this Mac could have encrypted it with the secret of this folder. A plain file
            // is ours only if the catalog says so.
            let own = secret != nil || known[name] == .some(.some(digest))
            files.append(BackupCloudFile(name: name, digest: own ? digest : nil, size: Int64(data.count)))
        }
        for icon in missing {
            let name = BackupCloudFormat.name(icon.receipt, secret: secret)
            let data = try BackupCloudFormat.encode(icon, secret: secret)
            try directory.write(data, name: name)
            files.append(BackupCloudFile(name: name, digest: Data(SHA256.hash(data: data)), size: Int64(data.count)))
        }
        return files
    }
}

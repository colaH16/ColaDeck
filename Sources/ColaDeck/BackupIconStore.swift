import CryptoKit
import Foundation

/// Icon blobs shared by the automatic snapshots of one archive folder. A blob is named after its
/// contents and never rewritten. Call `save` and `prune` only while holding the folder's lock.
enum BackupIconStore {
    static let folder = "icons"

    /// Returns nil for a document without icons, or if `fits` rejects them. If this throws, blobs that
    /// were already written stay: another snapshot may use them, and a retry adopts them.
    static func save(_ document: BackupDocument, in root: BackupDirectory,
                     fits: ([BackupIconReceipt]) -> Bool) throws -> (data: Data, icons: [BackupIconReceipt])? {
        try document.payload.validate()
        let (stripped, icons) = try BackupIconFormat.split(document.body())
        let receipts = icons.map(\.receipt)
        guard !icons.isEmpty, fits(receipts) else { return nil }
        let directory = try root.child(folder, create: true)
        // Validate every existing blob before creating new ones. A corrupt later blob
        // must not strand the earlier new icons when the save falls back to a portable file.
        var missing: [BackupIconFormat.Icon] = []
        for icon in icons {
            if let existing = try directory.bytes(icon.receipt.name, limit: icon.receipt.size) {
                // Damaged or foreign. Neither reuse nor replace it.
                guard existing == icon.bytes else { throw BackupArchiveError.invalid }
            } else {
                missing.append(icon)
            }
        }
        for icon in missing {
            try directory.write(icon.bytes, name: icon.receipt.name)
        }
        let data = try BackupIconFormat.pack(stripped, list: receipts.map(\.name), magic: BackupIconFormat.local)
        guard data.count <= BackupDocument.limit, try open(data, icons: receipts, in: root) == document else {
            throw BackupArchiveError.invalid
        }
        return (data, receipts)
    }

    /// `icons` must come from the catalog record whose receipt matches `data`. The names in the file only
    /// have to agree with it, and never choose what is read.
    static func open(_ data: Data, icons: [BackupIconReceipt], in root: BackupDirectory) throws -> BackupDocument {
        let (stripped, list) = try BackupIconFormat.unpack(data, magic: BackupIconFormat.local)
        guard !icons.isEmpty, list as? [String] == icons.map(\.name) else { throw BackupArchiveError.invalid }
        _ = try icons.reduce(0) { try BackupIconFormat.adding($0, $1.size) }
        let directory = try root.child(folder, create: false)
        let values = try icons.map { icon -> (value: Any, size: Int) in
            guard let bytes = try directory.bytes(icon.name, limit: icon.size), BackupIconReceipt(bytes) == icon else {
                throw BackupArchiveError.invalid
            }
            return (try BackupIconFormat.parsed(bytes), icon.size)
        }
        return try BackupDocument.parse(BackupIconFormat.join(stripped, icons: values))
    }

    /// Best effort. A blob whose contents no longer match its name is left alone.
    static func prune(_ released: [BackupIconReceipt], in root: BackupDirectory) {
        guard !released.isEmpty, let directory = try? root.child(folder, create: false) else { return }
        for icon in released { try? directory.prune(icon.name, digest: icon.digest) }
    }
}

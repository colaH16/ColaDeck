import Compression
import CryptoKit
import DeckCore
import Foundation

/// Identifies one immutable icon by the SHA-256 of its sorted-key JSON.
struct BackupIconReceipt: Codable, Equatable, Sendable {
    let digest: Data
    let size: Int

    init(_ bytes: Data) {
        digest = Data(SHA256.hash(data: bytes))
        size = bytes.count
    }

    var name: String { digest.map { String(format: "%02x", $0) }.joined() + ".icon" }
    var isValid: Bool { digest.count == SHA256.byteCount && (1...BackupDocument.limit).contains(size) }
}

/// Backups with icons. The document is the v1 JSON, except that every `appIcon` holds a position in
/// an icon list. Backups without icons keep the v1 encoding.
///
/// Both forms are a magic, the SHA-256 of everything after it, the inflated size as a big-endian
/// UInt32, and raw DEFLATE data.
enum BackupIconFormat {
    /// Self-contained. The list holds the icons themselves.
    static let portable = Data("ColaDeck1I".utf8)
    /// Only for automatic snapshots in the archive's own folder. The list holds blob names.
    static let local = Data("ColaDeck1L".utf8)

    private static let field = "appIcon"
    private static let sizeBytes = 4

    struct Icon {
        let receipt: BackupIconReceipt
        let bytes: Data
        let value: Any
    }

    // MARK: - Documents

    /// Replaces each icon in a v1 body by its position in the returned list, which has no duplicates.
    static func split(_ body: Data) throws -> (document: Any, icons: [Icon]) {
        let document = try parsed(body)
        var positions: [Data: Int] = [:]
        var icons: [Icon] = []
        try replaceIcons(in: document) { value in
            let bytes = try serialized(value)
            let receipt = BackupIconReceipt(bytes)
            if let known = positions[receipt.digest] { return known }
            positions[receipt.digest] = icons.count
            icons.append(Icon(receipt: receipt, bytes: bytes, value: value))
            return icons.count - 1
        }
        return (document, icons)
    }

    /// Restores the v1 body. Repeated icons can expand a small file, so the result is limited
    /// before it is built. Every icon must be used, and none may be stored inline.
    static func join(_ document: Any, icons: [(value: Any, size: Int)]) throws -> Data {
        var used = Set<Int>()
        var total = 0
        try replaceIcons(in: document) { value in
            guard let position = value as? Int, icons.indices.contains(position) else { throw BackupArchiveError.invalid }
            total = try adding(total, icons[position].size)
            used.insert(position)
            return icons[position].value
        }
        guard !icons.isEmpty, used.count == icons.count else { throw BackupArchiveError.invalid }
        let body = try serialized(document)
        guard body.count <= BackupDocument.limit else { throw BackupArchiveError.invalid }
        return body
    }

    static func encodePortable(_ document: Any, icons: [Icon]) throws -> Data {
        try pack(document, list: icons.map(\.value), magic: portable)
    }

    static func portableBody(_ data: Data) throws -> Data {
        let (document, list) = try unpack(data, magic: portable)
        return try join(document, icons: list.map { ($0, try serialized($0).count) })
    }

    /// A sum of sizes that never exceeds the limit of a single backup.
    static func adding(_ total: Int, _ size: Int) throws -> Int {
        let (sum, overflow) = total.addingReportingOverflow(size)
        guard !overflow, size >= 0, sum <= BackupDocument.limit else { throw BackupArchiveError.invalid }
        return sum
    }

    // MARK: - Container

    static func pack(_ document: Any, list: [Any], magic: Data) throws -> Data {
        let raw = try serialized(["document": document, "icons": list] as [String: Any])
        guard raw.count <= BackupDocument.limit else { throw BackupArchiveError.invalid }
        let size = withUnsafeBytes(of: UInt32(raw.count).bigEndian) { Data($0) }
        let content = try size + deflated(raw)
        return magic + Data(SHA256.hash(data: content)) + content
    }

    static func unpack(_ data: Data, magic: Data) throws -> (document: Any, list: [Any]) {
        guard data.starts(with: magic) else { throw BackupArchiveError.unsupported }
        let digest = data.dropFirst(magic.count).prefix(SHA256.byteCount)
        let content = data.dropFirst(magic.count + SHA256.byteCount)
        guard content.count > sizeBytes, digest.elementsEqual(SHA256.hash(data: content)) else {
            throw BackupArchiveError.invalid
        }
        let size = content.prefix(sizeBytes).reduce(0) { ($0 << 8) | Int($1) }
        let raw = try inflated(content.dropFirst(sizeBytes), size: size)
        guard let root = try parsed(raw) as? NSDictionary, root.count == 2,
              let document = root["document"], let list = root["icons"] as? [Any]
        else { throw BackupArchiveError.invalid }
        return (document, list)
    }

    private static func deflated(_ input: Data) throws -> Data {
        // Incompressible data is stored in blocks, each with a few bytes of overhead.
        var output = Data(count: input.count + input.count / 100 + 4096)
        let written = output.withUnsafeMutableBytes { target in
            input.withUnsafeBytes { source -> Int in
                guard let to = target.bindMemory(to: UInt8.self).baseAddress,
                      let from = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(to, target.count, from, source.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { throw BackupArchiveError.invalid }
        return Data(output.prefix(written))
    }

    /// Never writes more than one byte past `size`, however far the data would expand.
    private static func inflated(_ input: Data, size: Int) throws -> Data {
        guard (1...BackupDocument.limit).contains(size),
              let result = ExactDeflate.unpack(input, count: size) else { throw BackupArchiveError.invalid }
        return result
    }

    // MARK: - JSON

    /// Containers are mutable, so icons are replaced in place without copying the tree.
    static func parsed(_ data: Data) throws -> Any {
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.mutableContainers, .fragmentsAllowed])
        else { throw BackupArchiveError.invalid }
        return value
    }

    static func serialized(_ value: Any) throws -> Data {
        // Serializing an invalid object raises an uncatchable Objective-C exception.
        guard JSONSerialization.isValidJSONObject([value]) else { throw BackupArchiveError.invalid }
        return try JSONSerialization.data(withJSONObject: value,
                                          options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    }

    /// Reaches every tile wherever it is stored: pages, folders, retained slots and lists. Keys are
    /// visited in order, so equal documents give equal files.
    private static func replaceIcons(in node: Any, _ replacement: (Any) throws -> Any) throws {
        if let list = node as? NSArray {
            for child in list { try replaceIcons(in: child, replacement) }
        } else if let object = node as? NSMutableDictionary {
            for key in object.allKeys.compactMap({ $0 as? String }).sorted() {
                guard let value = object[key] else { continue }
                if key == field {
                    object[key] = try replacement(value)
                } else {
                    try replaceIcons(in: value, replacement)
                }
            }
        }
    }
}

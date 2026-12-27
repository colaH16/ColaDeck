import Compression
import Foundation

/// Reads manifests straight out of a ZIP file. Only the directory and the requested files are
/// loaded, nothing is extracted to disk, and anything readers could disagree about is rejected.
enum ElgatoSourceArchive {
    private struct Entry {
        let name: [UInt8]
        let components: [String]
        let isFolder: Bool
        let flags: Int
        let method: Int
        let crc: Int
        let compressedSize: Int
        let size: Int
        let disk: Int
        let offset: Int

        var key: String { components.joined(separator: "/").lowercased() }
    }

    private static let sizeLimit = 1024 * 1024 * 1024
    private static let directoryLimit = 4 * 1024 * 1024
    private static let entryLimit = 20_000
    private static let endSize = 22
    /// Marks a value that is stored in a ZIP64 field instead.
    private static let zip64 = 0xFFFF_FFFF
    /// Encrypted, patched, strongly encrypted, or masked.
    private static let unsupportedFlags = 0x0001 | 0x0020 | 0x0040 | 0x2000

    static func read(_ node: ElgatoSourceNode) throws -> [String: Data] {
        let (entries, end) = try directory(of: node)
        let manifests = try select(entries)
        var budget = ElgatoSourceBudget()
        for entry in manifests.values { try budget.take(entry.size) }
        let files = try manifests.mapValues { Data(try contents(of: $0, in: node, before: end)) }
        guard let root = manifests[ElgatoSource.manifestName] else { throw ElgatoSourceError.notFound }
        let prefix = root.components.dropLast()
        // select() rejected duplicate paths and non-regular entries.
        var compressed = ElgatoSourceBudget()
        let index = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0) })
        return ElgatoSource.includingImages(in: files, budget: budget) { path, budget in
            let parts = Array(prefix) + path
            for depth in 1..<parts.count {
                let parent = parts.prefix(depth).joined(separator: "/").lowercased()
                if index[parent]?.isFolder == false { throw ElgatoSourceError.corrupt }
            }
            guard let entry = index[parts.joined(separator: "/").lowercased()] else { return nil }
            guard !entry.isFolder else { throw ElgatoSourceError.unsafeItem }
            try budget.take(entry.size)
            try compressed.take(entry.compressedSize)
            return Data(try contents(of: entry, in: node, before: end))
        }
    }

    // MARK: - Directory

    /// Returns all entries and the offset at which file data must have ended.
    private static func directory(of node: ElgatoSourceNode) throws -> ([Entry], Int) {
        guard node.size >= endSize else { throw ElgatoSourceError.corrupt }
        guard node.size <= sizeLimit else { throw ElgatoSourceError.tooLarge }
        let tailSize = min(node.size, endSize + 0xFFFF)
        let tail = try node.bytes(at: node.size - tailSize, count: tailSize)
        let ends = (0...(tailSize - endSize)).filter { (index: Int) -> Bool in
            guard u32(tail, index) == 0x0605_4B50 else { return false }
            return index + endSize + u16(tail, index + 20) == tailSize
        }
        // Two candidates would let a comment pose as a different archive.
        guard ends.count == 1, let end = ends.first else { throw ElgatoSourceError.corrupt }

        let count = u16(tail, end + 10), size = u32(tail, end + 12), offset = u32(tail, end + 16)
        guard count != 0xFFFF, size != zip64, offset != zip64,
              u16(tail, end + 4) == 0, u16(tail, end + 6) == 0, u16(tail, end + 8) == count
        else { throw ElgatoSourceError.unsupported }
        guard offset + size == node.size - tailSize + end else { throw ElgatoSourceError.corrupt }
        guard size <= directoryLimit, count <= entryLimit else { throw ElgatoSourceError.tooLarge }

        let bytes = try node.bytes(at: offset, count: size)
        var entries: [Entry] = []
        var position = 0
        for _ in 0..<count {
            guard position + 46 <= size, u32(bytes, position) == 0x0201_4B50 else {
                throw ElgatoSourceError.corrupt
            }
            let nameEnd = position + 46 + u16(bytes, position + 28)
            let next = nameEnd + u16(bytes, position + 30) + u16(bytes, position + 32)
            guard next <= size else { throw ElgatoSourceError.corrupt }
            entries.append(try entry(bytes, at: position, name: Array(bytes[(position + 46)..<nameEnd])))
            position = next
        }
        guard position == size else { throw ElgatoSourceError.corrupt }
        return (entries, offset)
    }

    private static func entry(_ bytes: [UInt8], at position: Int, name: [UInt8]) throws -> Entry {
        let flags = u16(bytes, position + 8)
        let attributes = u32(bytes, position + 38)
        // Unix file type, or 0 if the archiver recorded none.
        let type = (attributes >> 16) & 0xF000
        guard [0, 0x8000, 0x4000].contains(type) else { throw ElgatoSourceError.unsafeItem }

        // Split as bytes, since a combining character could hide a separator from String.
        var parts = name.split(separator: 0x2F, omittingEmptySubsequences: false)
        let endsInSlash = parts.count > 1 && parts.last?.isEmpty == true
        if endsInSlash { parts.removeLast() }
        let forbidden: [[UInt8]] = [[], [0x2E], [0x2E, 0x2E]]
        guard !name.contains(0), !name.contains(0x5C),
              !parts.contains(where: { forbidden.contains(Array($0)) })
        else { throw ElgatoSourceError.unsafeItem }
        let components = try parts.map { part -> String in
            if let text = String(bytes: part, encoding: .utf8) { return text }
            // Without the UTF-8 flag the encoding is unknown. This keeps such names distinct.
            guard flags & 0x0800 == 0, let text = String(bytes: part, encoding: .isoLatin1) else {
                throw ElgatoSourceError.corrupt
            }
            return text
        }

        return Entry(
            name: name, components: components,
            isFolder: endsInSlash || type == 0x4000 || attributes & 0x10 != 0,
            flags: flags, method: u16(bytes, position + 10), crc: u32(bytes, position + 16),
            compressedSize: u32(bytes, position + 20), size: u32(bytes, position + 24),
            disk: u16(bytes, position + 34), offset: u32(bytes, position + 42)
        )
    }

    // MARK: - Selection

    /// Manifests of the only profile in the archive, by path relative to that profile.
    private static func select(_ entries: [Entry]) throws -> [String: Entry] {
        var paths = Set<String>(), files = Set<String>()
        for entry in entries {
            guard paths.insert(entry.key).inserted else { throw ElgatoSourceError.corrupt }
            if !entry.isFolder { files.insert(entry.key) }
        }

        var root: String?
        var result: [String: Entry] = [:]
        for entry in entries {
            guard let place = try locate(entry.components) else { continue }
            guard !entry.isFolder else { throw ElgatoSourceError.unsafeItem }
            for length in 1..<max(entry.components.count, 1) {
                let parent = entry.components.prefix(length).joined(separator: "/").lowercased()
                guard !files.contains(parent) else { throw ElgatoSourceError.corrupt }
            }
            guard root == nil || root == place.root else { throw ElgatoSourceError.multipleProfiles }
            root = place.root
            result[place.path] = entry
        }
        guard result[ElgatoSource.manifestName] != nil else { throw ElgatoSourceError.notFound }
        return result
    }

    /// Splits a manifest path into profile root and relative path. Returns nil for other files.
    /// The root is the archive itself, or a `*.sdProfile` folder at most one folder deep.
    private static func locate(_ components: [String]) throws -> (root: String, path: String)? {
        guard components.last?.lowercased() == ElgatoSource.manifestName else { return nil }
        let rootLength = components.dropLast().firstIndex(where: ElgatoSource.isProfile).map { $0 + 1 } ?? 0
        guard rootLength <= 2 else { return nil }
        let rest = Array(components.dropFirst(rootLength))
        let isPage = rest.count == 3 && rest[0].lowercased() == ElgatoSource.pagesName.lowercased()
        guard rest.count == 1 || isPage else { return nil }
        guard rest.last == ElgatoSource.manifestName,
              !isPage || (rest[0] == ElgatoSource.pagesName && UUID(uuidString: rest[1]) != nil)
        else { throw ElgatoSourceError.unsupported }
        return (components.prefix(rootLength).joined(separator: "/").lowercased(), rest.joined(separator: "/"))
    }

    // MARK: - Contents

    private static func contents(of entry: Entry, in node: ElgatoSourceNode, before end: Int) throws -> [UInt8] {
        guard entry.flags & unsupportedFlags == 0, entry.method == 0 || entry.method == 8, entry.disk == 0,
              entry.compressedSize != zip64, entry.offset != zip64
        else { throw ElgatoSourceError.unsupported }
        // Compression may add a little to incompressible data, but not more than this.
        guard entry.compressedSize <= ElgatoSourceBudget.manifestLimit + 64 * 1024 else {
            throw ElgatoSourceError.tooLarge
        }
        guard entry.offset + 30 <= end else { throw ElgatoSourceError.corrupt }

        // The local header repeats the entry. A mismatch means the archive says two things at once.
        let header = try node.bytes(at: entry.offset, count: 30)
        let flags = u16(header, 6), nameSize = u16(header, 26)
        let start = entry.offset + 30 + nameSize + u16(header, 28)
        guard u32(header, 0) == 0x0403_4B50, flags & unsupportedFlags == 0,
              u16(header, 8) == entry.method, nameSize == entry.name.count,
              start + entry.compressedSize <= end,
              try node.bytes(at: entry.offset + 30, count: nameSize) == entry.name
        else { throw ElgatoSourceError.corrupt }
        // With flag 3 the sizes follow the data instead, and only the directory is needed.
        if flags & 0x0008 == 0 {
            guard u32(header, 14) == entry.crc, u32(header, 18) == entry.compressedSize,
                  u32(header, 22) == entry.size
            else { throw ElgatoSourceError.corrupt }
        }

        let stored = try node.bytes(at: start, count: entry.compressedSize)
        let bytes = try entry.method == 0 ? stored : inflate(stored, size: entry.size)
        guard bytes.count == entry.size, Int(crc32(bytes)) == entry.crc else { throw ElgatoSourceError.corrupt }
        return bytes
    }

    /// Never writes more than one byte past `size`, however far the data would expand.
    private static func inflate(_ input: [UInt8], size: Int) throws -> [UInt8] {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        // COMPRESSION_ZLIB is raw DEFLATE, as used in ZIP.
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
        else { throw ElgatoSourceError.corrupt }
        defer { _ = compression_stream_destroy(stream) }

        let capacity = size + 1
        var output = [UInt8](repeating: 0, count: capacity)
        let written: Int? = input.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { target in
                guard let from = source.baseAddress, let to = target.baseAddress else { return nil }
                stream.pointee.src_ptr = from
                stream.pointee.src_size = source.count
                stream.pointee.dst_ptr = to
                stream.pointee.dst_size = capacity
                while true {
                    let left = (stream.pointee.src_size, stream.pointee.dst_size)
                    let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                    if status == COMPRESSION_STATUS_END { return capacity - stream.pointee.dst_size }
                    // Truncated input or a full buffer makes no progress.
                    guard status == COMPRESSION_STATUS_OK,
                          left != (stream.pointee.src_size, stream.pointee.dst_size)
                    else { return nil }
                }
            }
        }
        guard written == size else { throw ElgatoSourceError.corrupt }
        output.removeLast()
        return output
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index)) { value, _ in
            value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1
        }
    }

    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        let table = crcTable
        return ~bytes.reduce(UInt32.max) { value, byte in
            table[Int((value ^ UInt32(byte)) & 0xFF)] ^ (value >> 8)
        }
    }

    /// Little-endian. Callers check bounds.
    private static func u16(_ bytes: [UInt8], _ index: Int) -> Int {
        Int(bytes[index]) | Int(bytes[index + 1]) << 8
    }

    private static func u32(_ bytes: [UInt8], _ index: Int) -> Int {
        u16(bytes, index) | u16(bytes, index + 2) << 16
    }
}

import zlib
import CryptoKit
import Foundation

/// AC-061. Inline pixels only. Restoring an icon never requires reading the original application.
/// Holds the pixels compressed. They are expanded only while someone reads `rgba`.
public struct AppIcon: Codable, Hashable, Sendable {
    /// Icons of this size are stored as a single value, as they were before there were other sizes.
    public static let side = 64
    public static let maxWidth = 804
    public static let maxHeight = 392

    public let width: Int
    public let height: Int
    /// Raw DEFLATE, already known to expand to exactly the pixels of this size.
    private let packed: Data
    /// Of the expanded pixels, since equal pixels may have been compressed differently.
    private let digest: Data

    /// RGBA8 with premultiplied alpha, no row padding. Expanded on every call.
    public var rgba: Data {
        Self.byteCount(width: width, height: height).flatMap { ExactDeflate.unpack(packed, count: $0) } ?? Data()
    }

    public init?(rgba: Data) {
        self.init(width: Self.side, height: Self.side, rgba: rgba)
    }

    public init?(width: Int, height: Int, rgba: Data) {
        guard let count = Self.byteCount(width: width, height: height), rgba.count == count,
              Self.isPremultiplied(rgba),
              let packed = try? (rgba as NSData).compressed(using: .zlib) as Data,
              packed.count <= Self.packedLimit(for: count),
              ExactDeflate.unpack(packed, count: count) == rgba else { return nil }
        self.init(width: width, height: height, packed: packed, checked: rgba)
    }

    private init(width: Int, height: Int, packed: Data, checked rgba: Data) {
        self.width = width
        self.height = height
        self.packed = packed
        digest = Data(SHA256.hash(data: rgba))
    }

    public static func == (left: AppIcon, right: AppIcon) -> Bool {
        left.width == right.width && left.height == right.height && left.digest == right.digest
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(width)
        hasher.combine(height)
        hasher.combine(digest)
    }

    // MARK: Storage

    private struct Field: CodingKey {
        static let width = Field(stringValue: "width")
        static let height = Field(stringValue: "height")
        static let pixels = Field(stringValue: "pixels")
        static let all: Set<String> = ["width", "height", "pixels"]

        let stringValue: String
        var intValue: Int? { nil }

        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    public init(from decoder: Decoder) throws {
        let invalid = DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                        debugDescription: "Invalid app icon pixels"))
        guard let container = try? decoder.container(keyedBy: Field.self) else {
            guard let icon = try AppIcon(rgba: decoder.singleValueContainer().decode(Data.self)) else { throw invalid }
            self = icon
            return
        }
        // Nothing but pixels may come along.
        guard Set(container.allKeys.map(\.stringValue)) == Field.all else { throw invalid }
        let width = try container.decode(Int.self, forKey: .width)
        let height = try container.decode(Int.self, forKey: .height)
        // The size decides how much may be expanded, so it is checked first. There is only one way to
        // store each size.
        guard let count = Self.byteCount(width: width, height: height),
              width != Self.side || height != Self.side else { throw invalid }
        let packed = try container.decode(Data.self, forKey: .pixels)
        guard packed.count <= Self.packedLimit(for: count), let rgba = ExactDeflate.unpack(packed, count: count),
              Self.isPremultiplied(rgba) else { throw invalid }
        self = AppIcon(width: width, height: height, packed: packed, checked: rgba)
    }

    /// Minimum JSON bytes for an inline icon, before JSON escapes and dimensions.
    var inlineBase64Bytes: Int {
        let bytes = width == Self.side && height == Self.side ? width * height * 4 : packed.count
        return ((bytes + 2) / 3) * 4
    }

    public func encode(to encoder: Encoder) throws {
        if width == Self.side, height == Self.side {
            let pixels = rgba
            guard pixels.count == Self.side * Self.side * 4 else {
                throw EncodingError.invalidValue(self, .init(codingPath: encoder.codingPath,
                                                             debugDescription: "Unreadable app icon pixels"))
            }
            var container = encoder.singleValueContainer()
            try container.encode(pixels)
        } else {
            var container = encoder.container(keyedBy: Field.self)
            try container.encode(width, forKey: .width)
            try container.encode(height, forKey: .height)
            try container.encode(packed, forKey: .pixels)
        }
    }

    // MARK: Pixels

    /// Nil for a size that is not allowed. Checked before anything is multiplied or allocated.
    private static func byteCount(width: Int, height: Int) -> Int? {
        guard (1...maxWidth).contains(width), (1...maxHeight).contains(height) else { return nil }
        return width * height * 4
    }

    /// Pixels that cannot be compressed grow a little.
    private static func packedLimit(for count: Int) -> Int { count + count / 64 + 1024 }

    private static func isPremultiplied(_ rgba: Data) -> Bool {
        rgba.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for offset in stride(from: 0, to: bytes.count, by: 4) {
                let alpha = bytes[offset + 3]
                if bytes[offset] > alpha || bytes[offset + 1] > alpha || bytes[offset + 2] > alpha {
                    return false
                }
            }
            return true
        }
    }

}

/// Apple's streaming decoder may consume trailing bytes. Require the end of the
/// raw DEFLATE stream at the end of the field, with the exact declared output.
package enum ExactDeflate {
    package static func unpack(_ packed: Data, count: Int) -> Data? {
        guard !packed.isEmpty, packed.count <= UInt32.max, count > 0, count < UInt32.max else { return nil }
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else { return nil }
        defer { inflateEnd(&stream) }
        var output = Data(count: count + 1)
        let exact = packed.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            output.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = uInt(source.count)
                stream.next_out = target.bindMemory(to: UInt8.self).baseAddress
                stream.avail_out = uInt(target.count)
                return inflate(&stream, Z_FINISH) == Z_STREAM_END && stream.avail_in == 0 && stream.avail_out == 1
            }
        }
        guard exact else { return nil }
        output.removeLast()
        return output
    }
}

/// AC-062. Independent of input actions and of any live value shown on the key.
public struct AppBackground: Codable, Hashable, Sendable {
    public var target: AppTarget {
        didSet {
            if oldValue != target { showLocked = false }
        }
    }
    public var running: Int
    public var stopped: Int
    public var showLocked: Bool

    public init(target: AppTarget, running: Int = 0x167549, stopped: Int = 0x28282B, showLocked: Bool = false) {
        self.target = target
        self.running = running
        self.stopped = stopped
        self.showLocked = showLocked
    }

    public var isValid: Bool {
        target.isValid && (0...0xFFFFFF).contains(running) && (0...0xFFFFFF).contains(stopped)
    }
}

import Foundation

/// Pure byte-level codec for the Stream Deck MK.2 HID protocol.
/// Keys are 0-based physical slots; JPEG payloads must already be rotated.
public enum MK2Codec {
    private static let keyCount = 15
    private static let inputHeader: [UInt8] = [1, 0, 15, 0]
    private static let maxInputSize = 512
    private static let packetSize = 1024
    private static let packetHeaderSize = 8
    private static let maxImageSize = 64 * 1024
    private static let fillSize = 32

    /// Returns the set of pressed keys, or nil if the report is malformed.
    public static func keys(_ report: [UInt8]) -> Set<Int>? {
        let minSize = inputHeader.count + keyCount
        guard (minSize...maxInputSize).contains(report.count),
              report.starts(with: inputHeader) else { return nil }

        var pressed = Set<Int>()
        for key in 0..<keyCount {
            switch report[inputHeader.count + key] {
            case 0: continue
            case 1: pressed.insert(key)
            default: return nil
            }
        }
        return pressed
    }

    /// Splits a JPEG into 1024-byte output reports, or nil on invalid input.
    public static func packets(key: Int, jpeg: Data) -> [[UInt8]]? {
        guard let slot = slot(key), !jpeg.isEmpty, jpeg.count <= maxImageSize else { return nil }

        // Copying to an array rebases indices, so Data slices are safe.
        let bytes = [UInt8](jpeg)
        let chunkSize = packetSize - packetHeaderSize
        var result: [[UInt8]] = []

        for (index, start) in stride(from: 0, to: bytes.count, by: chunkSize).enumerated() {
            let end = min(start + chunkSize, bytes.count)
            let length = end - start
            var packet: [UInt8] = [
                2, 7, slot, end == bytes.count ? 1 : 0,
                UInt8(length & 0xFF), UInt8((length >> 8) & 0xFF),
                UInt8(index & 0xFF), UInt8((index >> 8) & 0xFF),
            ]
            packet.reserveCapacity(packetSize)
            packet.append(contentsOf: bytes[start..<end])
            packet.append(contentsOf: repeatElement(0, count: packetSize - packet.count))
            result.append(packet)
        }
        return result
    }

    /// Returns the report that fills one key with black, or nil for an invalid key.
    public static func fill(key: Int) -> [UInt8]? {
        guard let slot = slot(key) else { return nil }
        let header: [UInt8] = [3, 6, slot]
        return header + [UInt8](repeating: 0, count: fillSize - header.count)
    }

    private static func slot(_ key: Int) -> UInt8? {
        (0..<keyCount).contains(key) ? UInt8(key) : nil
    }
}

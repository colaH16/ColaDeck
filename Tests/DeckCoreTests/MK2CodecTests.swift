import Foundation
import XCTest
import DeckCore

final class MK2CodecTests: XCTestCase {
    private let header: [UInt8] = [1, 0, 15, 0]
    private let idle = [UInt8](repeating: 0, count: 15)

    // AC-001
    func testKeysDecodesPressedSlots() {
        var values = idle
        XCTAssertEqual(MK2Codec.keys(header + values), [])
        values[0] = 1
        values[14] = 1
        XCTAssertEqual(MK2Codec.keys(header + values), [0, 14])
        XCTAssertEqual(MK2Codec.keys(header + [UInt8](repeating: 1, count: 15)), Set(0..<15))
    }

    // AC-001
    func testKeysIgnoresPaddingAndEnforcesSize() {
        let padded = header + idle + [UInt8](repeating: 0xFF, count: 493)
        XCTAssertEqual(padded.count, 512)
        XCTAssertEqual(MK2Codec.keys(padded), [])
        XCTAssertNil(MK2Codec.keys(padded + [0]))
        XCTAssertNil(MK2Codec.keys([]))
        XCTAssertNil(MK2Codec.keys(header + idle.dropLast()))
    }

    // AC-001
    func testKeysRejectsBadHeaderAndValues() {
        for index in header.indices {
            var report = header + idle
            report[index] ^= 0x80
            XCTAssertNil(MK2Codec.keys(report))
        }
        for index in 4..<19 {
            var report = header + idle
            report[index] = 2
            XCTAssertNil(MK2Codec.keys(report))
        }
    }

    // AC-003
    func testPacketsChunkBoundaries() throws {
        for size in [1, 1015, 1016, 1017, 2032, 2033, 65_536] {
            let bytes = (0..<size).map { UInt8($0 % 251) }
            let packets = try XCTUnwrap(MK2Codec.packets(key: 14, jpeg: Data(bytes)))
            XCTAssertEqual(packets.count, (size + 1015) / 1016)

            var joined: [UInt8] = []
            for (index, packet) in packets.enumerated() {
                guard packet.count == 1024 else { return XCTFail("Bad packet size") }
                let length = Int(packet[4]) | Int(packet[5]) << 8
                guard length <= 1016 else { return XCTFail("Bad payload length") }
                let isLast = index == packets.count - 1
                XCTAssertEqual(Array(packet[0..<4]), [2, 7, 14, isLast ? 1 : 0])
                XCTAssertEqual(length, isLast ? size - index * 1016 : 1016)
                XCTAssertEqual(Int(packet[6]) | Int(packet[7]) << 8, index)
                XCTAssertTrue(packet[(8 + length)...].allSatisfy { $0 == 0 })
                joined += packet[8..<(8 + length)]
            }
            XCTAssertEqual(joined, bytes)
        }
    }

    // AC-003
    func testPacketsAcceptsDataSlice() {
        let bytes = (0..<3000).map { UInt8($0 % 251) }
        let slice = Data(bytes)[500..<2600]
        XCTAssertNotEqual(slice.startIndex, 0)
        XCTAssertEqual(MK2Codec.packets(key: 3, jpeg: slice),
                       MK2Codec.packets(key: 3, jpeg: Data(bytes[500..<2600])))
        XCTAssertNil(MK2Codec.packets(key: 3, jpeg: slice[600..<600]))
    }

    // AC-003
    func testPacketsRejectsInvalidInput() {
        XCTAssertNil(MK2Codec.packets(key: 0, jpeg: Data()))
        XCTAssertNil(MK2Codec.packets(key: 0, jpeg: Data(count: 65_537)))
        for key in [-1, 15, 256, Int.min, Int.max] {
            XCTAssertNil(MK2Codec.packets(key: key, jpeg: Data([1])))
        }
    }

    // AC-003
    func testFill() {
        for key in 0..<15 {
            XCTAssertEqual(MK2Codec.fill(key: key),
                           [3, 6, UInt8(key)] + [UInt8](repeating: 0, count: 29))
        }
        for key in [-1, 15, 256, Int.min, Int.max] {
            XCTAssertNil(MK2Codec.fill(key: key))
        }
    }
}

import XCTest
import DeckCore

final class BrightnessCodecTests: XCTestCase {
    // AC-027
    func testBrightnessEncodesEveryValidPercent() {
        for percent in 1...100 {
            XCTAssertEqual(MK2Codec.brightness(percent),
                           [3, 8, UInt8(percent)] + [UInt8](repeating: 0, count: 29))
        }
    }

    // AC-027
    func testBrightnessRejectsInvalidPercent() {
        // 257 and 306 would truncate to the valid bytes 1 and 50.
        for percent in [0, -1, -50, 101, 255, 256, 257, 306, Int.min, Int.min + 1, Int.max] {
            XCTAssertNil(MK2Codec.brightness(percent), "\(percent)")
        }
    }
}

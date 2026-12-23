import Foundation
import XCTest
import AppKit
import DeckCore
@testable import ColaDeck

// AC-002, AC-003: no login session changes or external devices.
final class SessionTests: XCTestCase {
    func testConsoleOwnershipAndLock() {
        var user: [String: Any] = ["kCGSSessionUserIDKey": 501,
                                    "kCGSSessionOnConsoleKey": true,
                                    "kCGSessionLoginDoneKey": true]
        XCTAssertEqual(ConsoleSession.classify([user], uid: 501), .unlocked)
        XCTAssertEqual(ConsoleSession.classify([user], uid: 502), .unknown)
        XCTAssertEqual(ConsoleSession.classify([user, user], uid: 501), .unknown)
        XCTAssertEqual(ConsoleSession.classify([], uid: 501), .unknown)
        user["CGSSessionScreenIsLocked"] = true
        XCTAssertEqual(ConsoleSession.classify([user], uid: 501), .locked)
        user["CGSSessionScreenIsLocked"] = false
        XCTAssertEqual(ConsoleSession.classify([user], uid: 501), .unlocked)
        user["CGSSessionScreenIsLocked"] = "bad"
        XCTAssertEqual(ConsoleSession.classify([user], uid: 501), .unknown)
        user["kCGSessionLoginDoneKey"] = false
        user["CGSSessionScreenIsLocked"] = false
        XCTAssertEqual(ConsoleSession.classify([user], uid: 501), .unknown)
    }

    func testHeldKeyDoesNotTransfer() {
        var gate = KeyGate()
        XCTAssertEqual(gate.accept([0, 1], visible: [0]), [0])
        gate.transition()
        XCTAssertEqual(gate.accept([0, 1], visible: [0, 1]), [])
        XCTAssertEqual(gate.highlighted, [])
        XCTAssertEqual(gate.accept([1], visible: [0, 1]), [])
        XCTAssertEqual(gate.accept([0, 1], visible: [0, 1]), [0])
        XCTAssertEqual(gate.highlighted, [0])
    }

    @MainActor
    func testJPEGWithoutOpeningAWindow() throws {
        let tile = Tile(title: "예시", symbol: "star.fill", colorIndex: 2)
        let normal = try XCTUnwrap(KeyRenderer.jpeg(tile, pressed: false))
        let status = try XCTUnwrap(KeyRenderer.jpeg(tile, pressed: false, state: "23.5 °C"))
        XCTAssertNotEqual(status, normal)
        let pressed = try XCTUnwrap(KeyRenderer.jpeg(tile, pressed: true))
        XCTAssertNotEqual(normal, pressed)
        XCTAssertEqual(Array(normal.prefix(2)), [0xff, 0xd8])
        let image = try XCTUnwrap(NSBitmapImageRep(data: normal))
        XCTAssertEqual(image.pixelsWide, 72)
        XCTAssertEqual(image.pixelsHigh, 72)
    }
}

// AC-003, AC-006: sensor updates alone must not reset input on another key.
extension SessionTests {
    func testSensorOnlyChangesAreNotLayoutChanges() throws {
        var board = Board(first: [])
        for (i, id) in ["sensor.room", "switch.fan", "climate.home"].enumerated() {
            var item = Entry(tile: Tile(title: "상태", symbol: "star", colorIndex: 0), visible: true)
            item.ha = HABinding(serverID: UUID(), entityID: id)
            try board.set(item, at: i, on: board.normalStart)
        }
        var screen = DeviceScreen()
        screen.transition(to: .unlocked, board: board)
        XCTAssertTrue(screen.readOnlyChanges([0]))
        XCTAssertFalse(screen.readOnlyChanges([1]))
        XCTAssertFalse(screen.readOnlyChanges([0, 2]))
        XCTAssertFalse(screen.readOnlyChanges([3]))
        XCTAssertFalse(screen.readOnlyChanges([]))
    }
}

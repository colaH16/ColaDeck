import Foundation
import XCTest
@testable import ColaDeck

/// Stands in for the C layer. No test here reaches IOKit.
private final class FakeHID {
    /// One element per connected device.
    var serials: [String?] = ["TEST-DECK-A"]
    var findStatus: Int32?
    var startStatus: Int32 = 0
    var readResult: Int32 = 0
    var writeResult = true
    var isRemoved = false
    var closeResult = true
    private(set) var log = [String]()
    /// Devices found but not closed yet.
    private(set) var live = 0

    var calls: HIDCalls {
        var calls = HIDCalls()
        calls.find = { [self] in
            log.append("find")
            let status = findStatus ?? (serials.count == 1 ? 0 : serials.isEmpty ? 1 : 2)
            guard status == 0 else { return (nil, status) }
            live += 1
            return (OpaquePointer(bitPattern: 16), 0)
        }
        calls.serial = { [self] _ in log.append("serial"); return serials[0] }
        calls.start = { [self] _ in log.append("start"); return startStatus }
        calls.read = { [self] _, _, _ in log.append("read"); return readResult }
        calls.write = { [self] _, _, _ in log.append("write"); return writeResult }
        calls.removed = { [self] _ in log.append("removed"); return isRemoved }
        calls.close = { [self] _ in log.append("close"); live -= 1; return closeResult }
        return calls
    }
}

/// Written before recovery existed.
private final class OldTransport: DeckTransport {
    private(set) var opened = 0
    func open() throws { opened += 1 }
    func read() throws -> HIDReport? { nil }
    func write(_ bytes: [UInt8], feature: Bool) throws {}
    func close() -> Bool { true }
}

// AC-050: only the device that was unplugged may be reconnected automatically.
final class DeckIdentityTests: XCTestCase {
    private func identity(_ serial: String = "TEST-DECK-A") throws -> DeckIdentity {
        try XCTUnwrap(DeckIdentity(serial))
    }

    private func assertThrows(_ expected: USBError, _ message: String = "", line: UInt = #line,
                              _ body: () throws -> Void) {
        XCTAssertThrowsError(try body(), message, line: line) {
            XCTAssertEqual($0 as? USBError, expected, message, line: line)
        }
    }

    // MARK: Identity

    func testOnlyPlausibleSerialsIdentifyADevice() {
        for serial in ["TEST-DECK-A", "ab_1", String(repeating: "A1", count: 32)] {
            XCTAssertNotNil(DeckIdentity(serial))
        }
        let invalid = ["Unknown", "NONE", "1234", "0123456789", "SerialNumber", "", " ", "A1B", "0000", "000000000000", "FFFFFFFF", "TEST DECK", " TEST-DECK-A",
                       "TEST-DECK-A\n", "TEST\0DECK", "테스트기기", "TÉST-DECK", String(repeating: "A1", count: 33)]
        for (index, serial) in invalid.enumerated() {
            XCTAssertNil(DeckIdentity(serial), "case \(index)")
        }
    }

    func testIdentitiesCompareExactly() throws {
        XCTAssertEqual(try identity(), try identity())
        XCTAssertNotEqual(try identity(), try identity("TEST-DECK-B"))
        XCTAssertNotEqual(try identity(), try identity("test-deck-a"))
        XCTAssertNotEqual(try identity(), try identity("TEST-DECK-A1"))
    }

    func testSerialNeverAppearsInText() throws {
        let identity = try self.identity()
        let holder: (DeckIdentity?, [DeckIdentity]) = (identity, [identity])
        var dumped = ""
        dump(holder, to: &dumped)
        for text in ["\(identity)", String(reflecting: identity), "\(holder)", String(reflecting: holder), dumped] {
            XCTAssertFalse(text.contains("TEST"))
        }
        XCTAssertTrue(Mirror(reflecting: identity).children.isEmpty)
    }

    func testRecoveryErrorsHaveDistinctMessages() {
        let errors: [USBError] = [.missing, .multiple, .occupied, .connection, .disconnected, .output, .close,
                                  .unidentified, .replacement, .interrupted]
        XCTAssertEqual(Set(errors.map(\.message)).count, errors.count)
        XCTAssertFalse(errors.contains { $0.message.isEmpty })
    }

    // MARK: Defaults

    func testOldTransportFailsClosed() throws {
        let device = OldTransport()
        let transport: DeckTransport = device
        let expected = try identity()
        XCTAssertNil(transport.identity)
        XCTAssertFalse(transport.removed)
        assertThrows(.unidentified) { try transport.open(matching: expected) }
        XCTAssertEqual(device.opened, 0)
    }

    // MARK: Probe

    func testProbeNeverOpensAndAlwaysReleases() throws {
        let expected = try identity()
        let cases: [(USBError?, (FakeHID) -> Void)] = [
            (nil, { _ in }),
            (.missing, { $0.serials = [] }),
            (.multiple, { $0.serials = ["TEST-DECK-A", "TEST-DECK-B"] }),
            (.multiple, { $0.serials = ["TEST-DECK-A", "TEST-DECK-A"] }),
            (.connection, { $0.findStatus = 4 }),
            (.unidentified, { $0.serials = [nil] }),
            (.unidentified, { $0.serials = ["0000000000"] }),
            (.replacement, { $0.serials = ["TEST-DECK-B"] }),
        ]
        for (index, (error, configure)) in cases.enumerated() {
            let hid = FakeHID()
            configure(hid)
            if let error {
                assertThrows(error, "case \(index)") { try USBTransport.probe(matching: expected, calls: hid.calls) }
            } else {
                XCTAssertNoThrow(try USBTransport.probe(matching: expected, calls: hid.calls))
            }
            XCTAssertFalse(hid.log.contains("start"), "case \(index)")
            XCTAssertEqual(hid.live, 0, "case \(index)")
        }
    }

    // MARK: Open

    func testMatchingDeviceIsCheckedBeforeItIsOpened() throws {
        let hid = FakeHID(), expected = try identity()
        let transport = USBTransport(calls: hid.calls)
        try transport.open(matching: expected)
        XCTAssertEqual(hid.log, ["find", "serial", "start"])
        XCTAssertEqual(transport.identity, expected)
        XCTAssertTrue(transport.close())
        XCTAssertEqual(hid.live, 0)
    }

    func testDeviceSwappedAfterTheProbeIsNotOpened() throws {
        let hid = FakeHID(), expected = try identity()
        try USBTransport.probe(matching: expected, calls: hid.calls)
        hid.serials = ["TEST-DECK-B"]
        let transport = USBTransport(calls: hid.calls)
        assertThrows(.replacement) { try transport.open(matching: expected) }
        XCTAssertFalse(hid.log.contains("start"))
        XCTAssertNil(transport.identity)
        XCTAssertEqual(hid.live, 0)
    }

    func testDeviceWithoutSerialOpensOnlyByHand() throws {
        for serial in [nil, "00000000"] as [String?] {
            let hid = FakeHID(), expected = try identity()
            hid.serials = [serial]
            let transport = USBTransport(calls: hid.calls)
            assertThrows(.unidentified) { try transport.open(matching: expected) }
            XCTAssertFalse(hid.log.contains("start"))
            XCTAssertEqual(hid.live, 0)

            try transport.open()
            XCTAssertNil(transport.identity)
            XCTAssertTrue(transport.close())
            XCTAssertEqual(hid.live, 0)
        }
    }

    func testFailedOpenReleasesTheDevice() throws {
        for (status, error) in [(1, .missing), (3, .occupied), (4, .connection)] as [(Int32, USBError)] {
            let hid = FakeHID(), expected = try identity()
            hid.startStatus = status
            let transport = USBTransport(calls: hid.calls)
            assertThrows(error) { try transport.open() }
            assertThrows(error) { try transport.open(matching: expected) }
            XCTAssertNil(transport.identity)
            XCTAssertEqual(hid.live, 0)

            hid.startStatus = 0
            XCTAssertNoThrow(try transport.open(matching: expected))
        }
    }

    func testSecondOpenKeepsTheFirstDevice() throws {
        let hid = FakeHID(), expected = try identity()
        let transport = USBTransport(calls: hid.calls)
        try transport.open()
        assertThrows(.connection) { try transport.open(matching: expected) }
        XCTAssertEqual(hid.live, 1)
        XCTAssertEqual(transport.identity, expected)
        XCTAssertTrue(transport.close())
        XCTAssertEqual(hid.live, 0)
    }

    // MARK: Removal

    func testErrorsAloneAreNotARemoval() throws {
        let hid = FakeHID()
        hid.readResult = -1
        hid.writeResult = false
        hid.closeResult = false
        let transport = USBTransport(calls: hid.calls)
        try transport.open()
        assertThrows(.disconnected) { _ = try transport.read() }
        assertThrows(.output) { try transport.write([3, 2], feature: true) }
        XCTAssertFalse(transport.removed)
        XCTAssertFalse(transport.close(), "A close error of a present device must be reported.")
        XCTAssertFalse(transport.removed)
    }

    func testConfirmedRemovalIsKeptUntilTheNextOpen() throws {
        let hid = FakeHID(), expected = try identity()
        let transport = USBTransport(calls: hid.calls)
        XCTAssertFalse(transport.removed)
        try transport.open()
        hid.readResult = -1
        assertThrows(.disconnected) { _ = try transport.read() }
        // Confirmed only after the error.
        hid.isRemoved = true
        XCTAssertTrue(transport.removed)
        XCTAssertTrue(transport.removed)
        XCTAssertEqual(hid.log.filter { $0 == "removed" }.count, 1)
        XCTAssertTrue(transport.close())
        XCTAssertTrue(transport.removed)
        XCTAssertEqual(transport.identity, expected)

        hid.isRemoved = false
        try transport.open(matching: expected)
        XCTAssertFalse(transport.removed)
        XCTAssertTrue(transport.close())
    }

    func testClosedTransportNeverReachesTheDevice() throws {
        let hid = FakeHID()
        let transport = USBTransport(calls: hid.calls)
        try transport.open()
        XCTAssertTrue(transport.close())
        let calls = hid.log.count
        assertThrows(.disconnected) { _ = try transport.read() }
        assertThrows(.output) { try transport.write([3, 2], feature: true) }
        XCTAssertFalse(transport.removed)
        XCTAssertTrue(transport.close())
        XCTAssertEqual(hid.log.count, calls)
    }
}

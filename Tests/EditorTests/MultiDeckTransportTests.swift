import Foundation
import XCTest
@testable import ColaDeck

/// Several connected devices behind the C layer. No test here reaches IOKit.
private final class FakeBus {
    /// Serial by USB registry ID.
    var devices: [UInt64: String?] = [16: "TEST-DECK-A", 32: "TEST-DECK-B"]
    var listStatus: Int32 = 0
    var startStatus: Int32 = 0
    private(set) var started = [UInt64]()
    private(set) var written = [UInt64]()
    /// Devices found but not closed yet.
    private(set) var live = [UInt64]()

    private func id(_ device: OpaquePointer) -> UInt64 { UInt64(UInt(bitPattern: device)) }

    private func take(_ id: UInt64) -> (device: OpaquePointer?, status: Int32) {
        live.append(id)
        return (OpaquePointer(bitPattern: UInt(id)), 0)
    }

    var calls: HIDCalls {
        var calls = HIDCalls()
        calls.list = { [self] in (listStatus == 0 ? Array(devices.keys) : [], listStatus) }
        calls.find = { [self] in
            guard devices.count == 1, let only = devices.keys.first else { return (nil, devices.isEmpty ? 1 : 2) }
            return take(only)
        }
        calls.findSelected = { [self] id in
            guard devices.keys.contains(id) else { return (nil, 1) }
            return take(id)
        }
        calls.serial = { [self] in devices[id($0)] ?? nil }
        calls.start = { [self] in started.append(id($0)); return startStatus }
        calls.read = { [self] device, buffer, _ in
            guard devices.keys.contains(id(device)) else { return -1 }
            buffer[0] = UInt8(id(device))
            return 1
        }
        calls.write = { [self] device, _, _ in written.append(id(device)); return true }
        calls.removed = { [self] in !devices.keys.contains(id($0)) }
        calls.close = { [self] device in
            live.removeAll { $0 == id(device) }
            return true
        }
        return calls
    }
}

final class MultiDeckTransportTests: XCTestCase {
    private func identity(_ serial: String) throws -> DeckIdentity { try XCTUnwrap(DeckIdentity(serial)) }

    private func assertThrows(_ expected: USBError, line: UInt = #line, _ body: () throws -> Void) {
        XCTAssertThrowsError(try body(), line: line) { XCTAssertEqual($0 as? USBError, expected, line: line) }
    }

    func testListIsSortedAndOpensNothing() throws {
        let bus = FakeBus()
        XCTAssertEqual(try USBTransport.deviceIDs(calls: bus.calls), [16, 32])
        bus.devices = [:]
        XCTAssertEqual(try USBTransport.deviceIDs(calls: bus.calls), [])
        XCTAssertTrue(bus.started.isEmpty && bus.live.isEmpty)
    }

    func testUnclearListIsAnError() {
        let bus = FakeBus()
        for (status, error) in [(2, .multiple), (4, .connection)] as [(Int32, USBError)] {
            bus.listStatus = status
            assertThrows(error) { _ = try USBTransport.deviceIDs(calls: bus.calls) }
        }
    }

    func testUnselectedPathsStayAmbiguous() throws {
        let bus = FakeBus(), expected = try identity("TEST-DECK-A")
        let transport = USBTransport(calls: bus.calls)
        assertThrows(.multiple) { try transport.open() }
        assertThrows(.multiple) { try transport.open(matching: expected) }
        assertThrows(.multiple) { try USBTransport.probe(matching: expected, calls: bus.calls) }
        XCTAssertTrue(bus.started.isEmpty && bus.live.isEmpty)
    }

    func testTwoTransportsAreIndependent() throws {
        let bus = FakeBus()
        let first = USBTransport(deviceID: 16, calls: bus.calls)
        let second = USBTransport(deviceID: 32, calls: bus.calls)
        try first.open()
        try second.open()
        XCTAssertEqual(bus.started, [16, 32])
        XCTAssertEqual(first.identity, try identity("TEST-DECK-A"))
        XCTAssertEqual(second.identity, try identity("TEST-DECK-B"))
        XCTAssertEqual(try second.read()?.bytes, [32])
        XCTAssertEqual(try first.read()?.bytes, [16])
        try second.write([3, 2], feature: true)
        XCTAssertEqual(bus.written, [32])

        bus.devices[16] = nil
        assertThrows(.disconnected) { _ = try first.read() }
        XCTAssertTrue(first.removed)
        XCTAssertFalse(second.removed)
        XCTAssertTrue(first.close())
        XCTAssertEqual(bus.live, [32])
        XCTAssertEqual(try second.read()?.bytes, [32])
        XCTAssertTrue(second.close())
        XCTAssertTrue(bus.live.isEmpty)
    }

    func testSelectedDeviceIsNeverReplaced() throws {
        let bus = FakeBus()
        let transport = USBTransport(deviceID: 16, calls: bus.calls)
        // Plugged in again: the same device, but a new ID.
        bus.devices = [48: "TEST-DECK-A"]
        assertThrows(.missing) { try transport.open() }
        assertThrows(.missing) { try transport.open(matching: self.identity("TEST-DECK-A")) }
        XCTAssertTrue(bus.started.isEmpty && bus.live.isEmpty)
    }

    func testSelectedDeviceStillNeedsTheExpectedSerial() throws {
        let bus = FakeBus(), expected = try identity("TEST-DECK-A")
        XCTAssertNoThrow(try USBTransport.probe(matching: expected, deviceID: 16, calls: bus.calls))
        assertThrows(.replacement) { try USBTransport.probe(matching: expected, deviceID: 32, calls: bus.calls) }
        assertThrows(.missing) { try USBTransport.probe(matching: expected, deviceID: 48, calls: bus.calls) }
        let other = USBTransport(deviceID: 32, calls: bus.calls)
        assertThrows(.replacement) { try other.open(matching: expected) }
        bus.devices.updateValue(nil, forKey: 32)
        assertThrows(.unidentified) { try other.open(matching: expected) }
        assertThrows(.unidentified) { try USBTransport.probe(matching: expected, deviceID: 32, calls: bus.calls) }
        XCTAssertTrue(bus.started.isEmpty && bus.live.isEmpty)
    }

    func testFailedStartReleasesOnlyThatDevice() throws {
        let bus = FakeBus()
        let first = USBTransport(deviceID: 16, calls: bus.calls)
        try first.open()
        bus.startStatus = 1 // also the result if the USB parent changed while opening
        let second = USBTransport(deviceID: 32, calls: bus.calls)
        assertThrows(.missing) { try second.open() }
        XCTAssertNil(second.identity)
        XCTAssertEqual(bus.live, [16])
        XCTAssertTrue(first.close())
    }
}

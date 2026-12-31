import Foundation
import IOKit.hid
import Testing
@testable import ColaDeck

/// Framing and parsing only. Nothing here opens a device.
struct D200TransportTests {
    private func packet(_ group: UInt8, _ command: UInt8, length: Int, _ payload: [UInt8] = []) -> [UInt8] {
        let header: [UInt8] = [0x7c, 0x7c, group, command, UInt8(length & 0xff), UInt8(length >> 8 & 0xff), 0, 0]
        return header + payload + [UInt8](repeating: 0, count: 1016 - payload.count)
    }

    private func info(_ json: String) throws { try D200Wire.validate(info: Array(json.utf8)) }

    // MARK: Output

    @Test func duplicateFramesStillRequireAReplyAndLockCanDropTheQueue() {
        let link = D200Transport(consumerID: 0, event: { _ in })
        #expect(!link.discardPending())
        link.submit(Data([1]))
        #expect(link.discardPending())
        link.submit(Data([1]))
        #expect(link.discardPending())
    }

    @Test func onlyTheLatestQuestionIsTakenAndOnlyOnce() {
        let link = D200Transport(consumerID: 0, event: { _ in })
        #expect(link.takeHold() == nil)
        link.confirm(1)
        link.confirm(2)
        #expect(!link.discardPending())
        #expect(link.takeHold() == 2)
        #expect(link.takeHold() == nil)
    }

    @Test func fixedReports() {
        #expect(D200Wire.infoRequest == packet(0, 3, length: 0))
        #expect(D200Wire.background == packet(0, 6, length: 10, Array("2|||||24H|".utf8)))
        #expect(D200Wire.infoRequest.count == 1024)
        #expect(D200Wire.background.count == 1024)
    }

    @Test(arguments: [(1, 1), (1016, 1), (1017, 2), (2040, 2), (2041, 3), (70_000, 69)])
    func zipFraming(size: Int, count: Int) throws {
        let zip = Data((0..<size).map { UInt8($0 % 100 + 1) })
        #expect(try D200Wire.reportCount(zip: zip) == count)
        let reports = (0..<count).map { D200Wire.report(zip: zip, index: $0) }
        #expect(reports.allSatisfy { $0.count == 1024 })
        #expect(Array(reports[0][0..<4]) == [0x7c, 0x7c, 0, 1])
        let length = UInt32(size)
        #expect(Array(reports[0][4..<8]) == (0..<4).map { UInt8(truncatingIfNeeded: length >> (8 * UInt32($0))) })
        let body = Array(reports.joined().dropFirst(8))
        #expect(Array(body.prefix(size)) == Array(zip))
        #expect(body.dropFirst(size).allSatisfy { $0 == 0 })
    }

    @Test func slicedZipUsesItsOwnIndices() throws {
        let zip = Data(repeating: 9, count: 100) + Data(repeating: 5, count: 1500)
        let slice = zip.dropFirst(100)
        #expect(try D200Wire.reportCount(zip: slice) == 2)
        #expect(D200Wire.report(zip: slice, index: 0)[8] == 5)
        #expect(D200Wire.report(zip: slice, index: 1) ==
                [UInt8](repeating: 5, count: 484) + [UInt8](repeating: 0, count: 540))
    }

    @Test func zipRejectsAmbiguousContinuations() throws {
        #expect(throws: D200Fault.zip) { try D200Wire.reportCount(zip: Data()) }
        for offset in [1016, 2040] {
            for byte: UInt8 in [0, 0x7c] {
                var zip = Data(repeating: 1, count: 3000)
                zip[offset] = byte
                #expect(throws: D200Fault.zip) { try D200Wire.reportCount(zip: zip) }
            }
        }
        // Harmless anywhere else.
        var zip = Data(repeating: 1, count: 3000)
        for offset in [0, 1015, 1017, 2039, 2041] { zip[offset] = 0x7c }
        #expect(try D200Wire.reportCount(zip: zip) == 3)
    }

    // MARK: Input

    @Test func keys() throws {
        for length in [4, 1014] {
            for index: UInt8 in 0...13 {
                #expect(try D200Wire.parse(packet(1, 1, length: length, [1, index, 1, 1])) == .key(Int(index), true))
                #expect(try D200Wire.parse(packet(1, 1, length: length, [1, index, 1, 0])) == .key(Int(index), false))
            }
        }
        #expect(try D200Wire.parse(packet(1, 1, length: 4, [0, 13, 1, 1])) == .key(13, true))
    }

    @Test(arguments: [[0, 12, 1, 1], [2, 13, 1, 1], [1, 14, 1, 1], [1, 0, 0, 1], [1, 0, 1, 2]] as [[UInt8]])
    func malformedKeys(payload: [UInt8]) {
        #expect(throws: D200Fault.malformed) { try D200Wire.parse(packet(1, 1, length: 4, payload)) }
    }

    @Test func otherPackets() throws {
        #expect(throws: D200Fault.malformed) { try D200Wire.parse(packet(1, 3, length: 1017)) }
        #expect(try D200Wire.parse(packet(1, 3, length: 0)) == .heartbeat)
        #expect(try D200Wire.parse(packet(1, 11, length: 1014)) == .notice)
        #expect(throws: D200Fault.malformed) { try D200Wire.parse(packet(1, 11, length: 4)) }
        #expect(throws: D200Fault.malformed) { try D200Wire.parse(packet(1, 1, length: 5, [1, 0, 1, 1])) }
        #expect(throws: D200Fault.command(9, 9)) { try D200Wire.parse(packet(9, 9, length: 0)) }
    }

    @Test func envelope() {
        let valid = packet(1, 3, length: 0)
        #expect(throws: D200Fault.malformed) { try D200Wire.parse([]) }
        #expect(throws: D200Fault.malformed) { try D200Wire.parse(Array(valid.dropLast())) }
        #expect(throws: D200Fault.malformed) { try D200Wire.parse(valid + [0]) }
        for index in 0...1 {
            var bytes = valid
            bytes[index] = 0
            #expect(throws: D200Fault.malformed) { try D200Wire.parse(bytes) }
        }
    }

    @Test func infoLengthAndTrailingNULs() throws {
        #expect(try D200Wire.parse(packet(3, 3, length: 4, [123, 125, 0, 0])) == .info([123, 125]))
        #expect(try D200Wire.parse(packet(3, 3, length: 1016, [123, 125])) == .info([123, 125]))
        #expect(throws: D200Fault.malformed) { try D200Wire.parse(packet(3, 3, length: 0)) }
        #expect(throws: D200Fault.malformed) { try D200Wire.parse(packet(3, 3, length: 1017)) }
        var huge = packet(3, 3, length: 2, [123, 125])
        huge[7] = 0xff
        #expect(throws: D200Fault.malformed) { try D200Wire.parse(huge) }
    }

    @Test func acceptedInfo() throws {
        try info(#"{"Dversion":"2.0.3"}"#)
        try info(#"{"Dversion":"2.0.3","error":"0"}"#)
        try info(#"{"Dversion":"V2.0.3","DeviceType":"","error":0}"#)
        try info(#"{"Dversion":"v2.0.3","DeviceType":"D200","other":[1]}"#)
    }

    @Test func rejectedInfo() {
        #expect(throws: D200Fault.infoInvalid) { try D200Wire.validate(info: []) }
        #expect(throws: D200Fault.infoInvalid) { try D200Wire.validate(info: [0xff, 0xfe]) }
        #expect(throws: D200Fault.infoInvalid) { try info("[]") }
        #expect(throws: D200Fault.firmware) { try info("{}") }
        #expect(throws: D200Fault.firmware) { try info(#"{"Dversion":"2.0.30"}"#) }
        #expect(throws: D200Fault.model) { try info(#"{"Dversion":"2.0.3","DeviceType":"D200X"}"#) }
        #expect(throws: D200Fault.deviceError) { try info(#"{"Dversion":"2.0.3","error":1}"#) }
        #expect(throws: D200Fault.deviceError) { try info(#"{"Dversion":"2.0.3","error":false}"#) }
    }

    // MARK: Gates

    @Test func leaseNeverExceedsFourSeconds() {
        #expect(D200Wire.lease(until: 102, now: 100) == 102)
        #expect(D200Wire.lease(until: 500, now: 100) == 104)
        #expect(D200Wire.lease(until: 0, now: 100) == 0)
        #expect(D200Wire.lease(until: .infinity, now: 100) == 0)
        #expect(D200Wire.lease(until: .nan, now: 100) == 0)
    }

    @Test func onlyTheConsumerInterfaceMatches() {
        let valid: [String: Any] = [
            kIOHIDTransportKey: "USB", kIOHIDVendorIDKey: 0x2207, kIOHIDProductIDKey: 0x19,
            kIOHIDPrimaryUsagePageKey: 12, kIOHIDPrimaryUsageKey: 1,
            kIOHIDMaxInputReportSizeKey: 1024, kIOHIDMaxOutputReportSizeKey: 1024
        ]
        #expect(D200Wire.isConsumer { valid[$0] })
        for key in valid.keys {
            var missing = valid
            missing[key] = nil
            #expect(!D200Wire.isConsumer { missing[$0] })
            var wrong = valid
            wrong[key] = 6
            #expect(!D200Wire.isConsumer { wrong[$0] })
        }
        var keyboard = valid
        keyboard[kIOHIDDeviceUsagePairsKey] = [[kIOHIDDeviceUsagePageKey: 1, kIOHIDDeviceUsageKey: 6]]
        #expect(!D200Wire.isConsumer { keyboard[$0] })
    }

    /// Stopped before the thread looks at the registry, so no device is touched.
    @Test func stoppedStartClosesExactlyOnce() async {
        let (events, continuation) = AsyncStream.makeStream(of: D200Transport.Event.self)
        let transport = D200Transport(consumerID: 0) { event in
            continuation.yield(event)
            if case .closed = event { continuation.finish() }
        }
        transport.stop()
        transport.start()
        transport.start()
        var received: [String] = []
        for await event in events { received.append("\(event)") }
        #expect(received == ["closed(0)"])
    }
}

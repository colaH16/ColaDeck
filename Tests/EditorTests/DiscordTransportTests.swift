import Testing
import Foundation
import Darwin
@testable import ColaDeck

// Hermetic: socketpair and synthetic values only. No Discord, network or keychain.
private let appID = "123456789012345678"

private struct Packet: Equatable {
    let opcode: UInt32
    let body: Data
}

private func frame(_ opcode: UInt32, _ body: String, length: UInt32? = nil) -> [UInt8] {
    let words = [opcode, length ?? UInt32(body.utf8.count)]
    return words.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> UInt32($0 * 8)) } }
        + Array(body.utf8)
}

private final class Wire {
    let socket: DiscordSocket
    private var peer: Int32

    init() throws {
        var fds: [Int32] = [-1, -1]
        let status = socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        try #require(status == 0)
        var limit = timeval(tv_sec: 1, tv_usec: 0) // A broken test fails instead of hanging.
        _ = setsockopt(fds[1], SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        peer = fds[1]
        do { socket = try DiscordSocket(testingFD: fds[0]) } catch {
            _ = Darwin.close(fds[1])
            throw error
        }
    }

    deinit { hangUp() }

    func hangUp() {
        if peer >= 0 { _ = Darwin.close(peer) }
        peer = -1
    }

    func write(_ bytes: [UInt8]) throws {
        let count = Darwin.write(peer, bytes, bytes.count)
        try #require(count == bytes.count)
    }

    func read(_ wanted: Int) -> [UInt8] {
        var result: [UInt8] = []
        while result.count < wanted {
            var buffer = [UInt8](repeating: 0, count: wanted - result.count)
            let count = Darwin.read(peer, &buffer, buffer.count)
            guard count > 0 else { break }
            result += buffer[..<count]
        }
        return result
    }

    func receive(_ timeout: Double = 0.05) throws -> Packet? {
        try socket.receive(timeout: timeout).map { Packet(opcode: $0.0, body: $0.1) }
    }
}

@Suite struct DiscordTransportTests {
    // AC-009: opcode and length are little endian on the wire.
    @Test func sendsLittleEndianFrame() throws {
        let wire = try Wire()
        try wire.socket.send(0x0102_0304, Data(repeating: 0x61, count: 258), timeout: 0.05)
        let bytes = wire.read(266)
        #expect(Array(bytes.prefix(8)) == [4, 3, 2, 1, 2, 1, 0, 0])
        #expect(Array(bytes.dropFirst(8)) == [UInt8](repeating: 0x61, count: 258))
    }

    // AC-009: partial header and body bytes survive nil timeouts.
    @Test func reassemblesSingleByteChunks() throws {
        let wire = try Wire()
        let bytes = frame(0x0102_0304, "{\"a\":1}")
        for byte in bytes.dropLast() {
            try wire.write([byte])
            let early = try wire.receive(0.001)
            #expect(early == nil)
        }
        try wire.write([bytes[bytes.count - 1]])
        let packet = try wire.receive()
        #expect(packet == Packet(opcode: 0x0102_0304, body: Data("{\"a\":1}".utf8)))
    }

    // AC-009: merged packets, including an empty body, stay separate and ordered.
    @Test func splitsMergedPackets() throws {
        let wire = try Wire()
        try wire.write(frame(1, "one") + frame(3, "") + frame(2, "two"))
        for (opcode, body) in [(UInt32(1), "one"), (3, ""), (2, "two")] {
            let packet = try wire.receive()
            #expect(packet == Packet(opcode: opcode, body: Data(body.utf8)))
        }
        let extra = try wire.receive(0)
        #expect(extra == nil)
    }

    // AC-015: EOF closes the transport, whether clean, mid-header or mid-body.
    @Test(arguments: [0, 3, 10]) func reportsEOF(sent: Int) throws {
        let wire = try Wire()
        try wire.write(frame(1, "done") + Array(frame(1, "partial").prefix(sent)))
        wire.hangUp()
        let packet = try wire.receive()
        #expect(packet == Packet(opcode: 1, body: Data("done".utf8)))
        #expect(throws: DiscordSocketError.closed) { _ = try wire.receive() }
        #expect(throws: DiscordSocketError.closed) { try wire.socket.send(1, Data(), timeout: 0.01) }
    }

    // AC-015: an oversize header is rejected before its body arrives, and is terminal.
    @Test(arguments: [UInt32(4 * 1024 * 1024 + 1), .max]) func rejectsOversizeInbound(length: UInt32) throws {
        let wire = try Wire()
        try wire.write(frame(1, "", length: length))
        #expect(throws: DiscordSocketError.invalidFrame) { _ = try wire.receive() }
        #expect(throws: DiscordSocketError.closed) { _ = try wire.receive() }
    }

    // AC-015: an oversize send writes nothing; a stalled send times out and closes.
    @Test func boundsOutbound() throws {
        let wire = try Wire()
        #expect(throws: DiscordSocketError.invalidFrame) {
            try wire.socket.send(1, Data(count: 4 * 1024 * 1024 + 1), timeout: 0.01)
        }
        try wire.socket.send(1, Data("ok".utf8), timeout: 0.05)
        #expect(wire.read(10) == frame(1, "ok"))
        #expect(throws: DiscordSocketError.timedOut) {
            try wire.socket.send(1, Data(count: 4 * 1024 * 1024), timeout: 0.02)
        }
        #expect(throws: DiscordSocketError.closed) { _ = try wire.receive() }
    }
}

@Suite struct DiscordAuthTests {
    private func reply(_ refresh: String? = nil) -> Data {
        let extra = refresh.map { ",\"refresh_token\":\"\($0)\"" } ?? ""
        return Data("{\"access_token\":\"fake-access\",\"token_type\":\"Bearer\",\"expires_in\":3600\(extra)}".utf8)
    }

    // AC-014: PKCE shape and freshness. The S256 digest is not recomputed, as that needs CryptoKit.
    @Test func generatesPKCE() throws {
        let first = try DiscordPKCE(), second = try DiscordPKCE()
        for value in [first.verifier, first.challenge] {
            #expect(value.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil)
        }
        #expect(first.verifier != first.challenge)
        #expect(first.verifier != second.verifier)
        #expect(first.challenge != second.challenge)
    }

    // AC-014: a rotated refresh token wins; otherwise the previous one is kept.
    @Test func rotatesRefreshToken() throws {
        let start = Date()
        let rotated = try DiscordAuth.parse(reply("fake-new"), appID: appID, previousRefresh: "fake-old")
        #expect(rotated.appID == appID)
        #expect(rotated.access == "fake-access")
        #expect(rotated.refresh == "fake-new")
        #expect(rotated.expires >= start.addingTimeInterval(3600))
        #expect(rotated.expires <= Date().addingTimeInterval(3600))
        let kept = try DiscordAuth.parse(reply(), appID: appID, previousRefresh: "fake-old")
        #expect(kept.refresh == "fake-old")
        let absent = try DiscordAuth.parse(reply(), appID: appID, previousRefresh: nil)
        #expect(absent.refresh == nil)
    }

    // AC-014: malformed or out-of-range replies are rejected.
    @Test(arguments: [
        "", "{}", "not json",
        #"{"access_token":"a","token_type":"mac","expires_in":60}"#,
        #"{"access_token":"a","token_type":"Bearer","expires_in":0}"#,
        #"{"access_token":"a","token_type":"Bearer","expires_in":31536001}"#,
        #"{"access_token":"","token_type":"Bearer","expires_in":60}"#,
        #"{"access_token":"a b","token_type":"Bearer","expires_in":60}"#,
        #"{"access_token":"a","token_type":"Bearer","expires_in":60,"refresh_token":"x\n"}"#,
    ]) func rejectsBadReply(json: String) {
        #expect(throws: DiscordAuthError.rejected) {
            _ = try DiscordAuth.parse(Data(json.utf8), appID: appID, previousRefresh: "fake-old")
        }
    }

    // AC-014: valid JSON over the size cap and a non-numeric app ID are rejected.
    @Test func rejectsOversizeReplyAndBadAppID() {
        let padded = reply() + Data(repeating: 0x20, count: 65_536)
        #expect(throws: DiscordAuthError.rejected) {
            _ = try DiscordAuth.parse(padded, appID: appID, previousRefresh: nil)
        }
        #expect(throws: DiscordAuthError.rejected) {
            _ = try DiscordAuth.parse(reply(), appID: "12345678901234567x", previousRefresh: nil)
        }
    }

    // AC-015: no printing route exposes tokens or the app ID.
    @Test func redactsGrant() throws {
        let grant = try DiscordAuth.parse(reply("fake-refresh"), appID: appID, previousRefresh: nil)
        var dumped = ""
        dump(grant, to: &dumped)
        for text in ["\(grant)", String(reflecting: grant), dumped] {
            #expect(text.contains("redacted"))
            for secret in ["fake-access", "fake-refresh", appID] {
                #expect(!text.contains(secret))
            }
        }
    }
}

import DeckCore
import Foundation
import Testing
@testable import ColaDeck

private struct EmptyVault: OBSCredentialStore {
    func read() async throws -> OBSLogin { throw OBSVaultError.notFound }
    func save(_ login: OBSLogin) async throws {}
    func remove() async throws {}
}

/// Confirms every request. No socket, OBS or keychain.
@MainActor
private final class CustomActionWire: OBSWire {
    private(set) var controls: [OBSRequest] = []
    private var closed = false
    private var queued: [OBSMessage] = []
    private var reader: CheckedContinuation<OBSMessage, any Error>?

    func open(port: UInt16, password: String) async throws {}

    func send(_ request: OBSRequest, id: String) async throws {
        guard !closed else { throw OBSFailure.offline }
        let data: OBSData
        switch request {
        case .version: data = .available(Set(OBSRequest.allCases.map(\.rawValue)))
        case .bufferStatus: data = .buffer(true)
        case .recordStatus: data = .recording(active: true, paused: false)
        default:
            controls.append(request)
            data = .none
        }
        emit(.response(id: id, request: request, code: 100, data: data))
        if request == .split { emit(.fileChanged) }
        if request == .saveReplay { emit(.replaySaved) }
    }

    func receive() async throws -> OBSMessage {
        guard !closed else { throw OBSFailure.offline }
        if !queued.isEmpty { return queued.removeFirst() }
        return try await withCheckedThrowingContinuation { reader = $0 }
    }

    func emit(_ message: OBSMessage) {
        if let reader {
            self.reader = nil
            reader.resume(returning: message)
        } else {
            queued.append(message)
        }
    }

    func close() {
        closed = true
        reader?.resume(throwing: OBSFailure.offline)
        reader = nil
    }
}

@MainActor
struct CustomActionTests {
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(4))
        }
    }

    private func connected(_ wire: CustomActionWire) async throws -> OBSClient {
        let client = OBSClient(wireFactory: { wire }, vault: EmptyVault(), session: { .unlocked },
                               retryDelay: .seconds(60))
        client.connect(port: 4455, password: "mock", remember: false)
        try await waitUntil { client.ready && client.state.recording != nil && client.state.buffer != nil }
        return client
    }

    @Test func customOBSActionsUseOnlyTheShortCommand() async throws {
        let wire = CustomActionWire()
        let client = try await connected(wire)
        defer { client.disconnect() }
        let targets = client.targets(at: HIDReport.now)
        let record = try #require(targets.record), buffer = try #require(targets.buffer)
        #expect(client.runShort(.record, expecting: record))
        try await waitUntil { !client.state.recordBusy }
        #expect(client.runShort(.buffer, expecting: buffer))
        try await waitUntil { !client.state.bufferBusy }
        #expect(wire.controls == [.split, .saveReplay])
    }

    @Test func changedOrLostOutputIsNotControlled() async throws {
        let wire = CustomActionWire()
        let client = try await connected(wire)
        defer { client.disconnect() }
        let pressed = HIDReport.now
        let targets = client.targets(at: pressed)
        let record = try #require(targets.record), buffer = try #require(targets.buffer)
        // Stopped and restarted: the state looks the same but is a different recording.
        let revision = client.state.recordRevision
        wire.emit(.recording(active: false, paused: false))
        wire.emit(.recording(active: true, paused: false))
        try await waitUntil { client.state.recordRevision >= revision + 2 && client.state.recording == .recording }
        #expect(!client.runShort(.record, expecting: record))
        #expect(client.targets(at: pressed).record == nil)
        client.disconnect()
        #expect(!client.runShort(.buffer, expecting: buffer))
        #expect(client.targets(at: HIDReport.now) == OBSKeys.Targets())
        #expect(wire.controls.isEmpty)
    }

    // AC-020: a folder on the long press must open without starting the app on the tap.
    @Test func onlyTheChosenActionCanLaunch() {
        var located: [DeckService] = []
        let launcher = ServiceLauncher(running: { _ in false }, locate: { located.append($0); return nil },
                                       verify: { _, _ in false },
                                       launch: { _ in Issue.record("Unexpected launch") }, session: { .unlocked })
        var entry = Entry(tile: Tile(title: "OBS", symbol: "video", colorIndex: 0))
        entry.action = .obs(.record)
        entry.longAction = .folder(UUID())
        #expect(!launcher.consume(entry.longAction, screen: .unlocked))
        #expect(!launcher.consume(nil as KeyAction?, screen: .unlocked))
        #expect(located.isEmpty)
        #expect(launcher.consume(entry.action, screen: .unlocked))
        #expect(located == [.obs])
        #expect(launcher.consume(entry.action, screen: .locked))
        #expect(located == [.obs])
    }
}

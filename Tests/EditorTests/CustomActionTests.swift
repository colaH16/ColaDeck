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
        let targets = client.targets(at: HIDReport.now, screen: .unlocked)
        let record = try #require(targets.record), buffer = try #require(targets.buffer)
        #expect(client.runShort(.record, expecting: record, screen: .unlocked))
        try await waitUntil { !client.state.recordBusy }
        #expect(client.runShort(.buffer, expecting: buffer, screen: .unlocked))
        try await waitUntil { !client.state.bufferBusy }
        #expect(wire.controls == [.split, .saveReplay])
    }

    /// Presses and releases a key with two OBS actions and returns the press that was decided.
    private func decide(_ client: OBSClient, longPress: Bool, screen: ConsoleSession) throws -> HAKeys.Press {
        var entry = Entry(tile: Tile(title: "OBS", symbol: "video", colorIndex: 0))
        entry.action = .obs(.record)
        entry.longAction = .obs(.buffer)
        var keys = HAKeys()
        let start = HIDReport.now
        let down = keys.input(down: [0], held: [0], physical: [0], entries: [entry], commonTiming: false,
                              generation: 0, outputs: client.targets(at: start, screen: screen), now: start)
        #expect(down == .none)
        let up = keys.input(down: [], held: [], physical: [], entries: [entry], commonTiming: false,
                            generation: 0, outputs: OBSKeys.Targets(), now: start + (longPress ? 2 : 0.1))
        guard case .run(let press, let long) = up else {
            throw OBSFailure.offline
        }
        #expect(long == longPress)
        return press
    }

    // The console can already be unlocked while the deck still shows the locked frame.
    @Test(arguments: [ConsoleSession.locked, .unknown], [false, true])
    func lockedFrameNeverRunsCustomOBSAction(screen: ConsoleSession, longPress: Bool) async throws {
        let wire = CustomActionWire()
        let client = try await connected(wire)
        defer { client.disconnect() }
        let output: OBSAction = longPress ? .buffer : .record
        let press = try decide(client, longPress: longPress, screen: screen)
        #expect(press.outputs == OBSKeys.Targets())

        // Without a target the controller falls back to the launcher.
        let launcher = ServiceLauncher(running: { _ in false },
                                       locate: { _ in Issue.record("Unexpected launch"); return nil },
                                       verify: { _, _ in false },
                                       launch: { _ in Issue.record("Unexpected launch") }, session: { .unlocked })
        #expect(launcher.consume(press.action(longPress: longPress), screen: screen))

        // Even a valid target must not be used from such a frame.
        let target = try #require(client.targets(at: HIDReport.now, screen: .unlocked)[output])
        #expect(!client.runShort(output, expecting: target, screen: screen))
        #expect(!client.state.recordBusy && !client.state.bufferBusy)
        #expect(wire.controls.isEmpty)
    }

    @Test(arguments: [false, true])
    func unlockedFrameRunsTheChosenCustomOBSAction(longPress: Bool) async throws {
        let wire = CustomActionWire()
        let client = try await connected(wire)
        defer { client.disconnect() }
        let output: OBSAction = longPress ? .buffer : .record
        let press = try decide(client, longPress: longPress, screen: .unlocked)
        let target = try #require(press.outputs[output])
        #expect(client.runShort(output, expecting: target, screen: .unlocked, key: press.key, started: press.started))
        try await waitUntil { !client.state.recordBusy && !client.state.bufferBusy }
        #expect(wire.controls == [longPress ? .saveReplay : .split])
    }

    @Test func changedOrLostOutputIsNotControlled() async throws {
        let wire = CustomActionWire()
        let client = try await connected(wire)
        defer { client.disconnect() }
        let pressed = HIDReport.now
        let targets = client.targets(at: pressed, screen: .unlocked)
        let record = try #require(targets.record), buffer = try #require(targets.buffer)
        // Stopped and restarted: the state looks the same but is a different recording.
        let revision = client.state.recordRevision
        wire.emit(.recording(active: false, paused: false))
        wire.emit(.recording(active: true, paused: false))
        try await waitUntil { client.state.recordRevision >= revision + 2 && client.state.recording == .recording }
        #expect(!client.runShort(.record, expecting: record, screen: .unlocked))
        #expect(client.targets(at: pressed, screen: .unlocked).record == nil)
        client.disconnect()
        #expect(!client.runShort(.buffer, expecting: buffer, screen: .unlocked))
        #expect(client.targets(at: HIDReport.now, screen: .unlocked) == OBSKeys.Targets())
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

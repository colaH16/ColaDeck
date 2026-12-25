import DeckCore
import Foundation
import Testing
@testable import ColaDeck

private struct NoVault: OBSCredentialStore {
    func read() async throws -> OBSLogin { throw OBSVaultError.notFound }
    func save(_ login: OBSLogin) async throws {}
    func remove() async throws {}
}

/// A clock that moves only when a test sets it.
@MainActor
private final class ManualTime {
    var now: TimeInterval = 1_000
    private(set) var pauses: [TimeInterval] = []

    func pause(_ delay: TimeInterval) async throws {
        pauses.append(delay)
        let due = now + delay
        repeat { try await Task.sleep(for: .milliseconds(1)) } while now < due - 1e-9
    }
}

/// Confirms every request. No socket, OBS or keychain.
@MainActor
private final class HoldWire: OBSWire {
    private(set) var controls: [OBSRequest] = []
    /// Reported by the next status check. Changing it sends no event.
    var recording = true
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
        case .recordStatus: data = .recording(active: recording, paused: false)
        default:
            controls.append(request)
            data = .none
        }
        emit(.response(id: id, request: request, code: 100, data: data))
        if request == .split { emit(.fileChanged) }
        if request == .stopRecord {
            recording = false
            emit(.recording(active: false, paused: false))
        }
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
private final class HoldHost {
    let time = ManualTime()
    let wire = HoldWire()
    var session = ConsoleSession.unlocked
    var settings = LongPressSettings(recognition: 70, cancellation: 200, cancellationEnabled: false)
    var feedback: [NeighborFeedback] = []
    private(set) lazy var client = OBSClient(
        wireFactory: { self.wire }, vault: NoVault(), session: { self.session }, retryDelay: .seconds(60),
        clock: { self.time.now }, pause: { try await self.time.pause($0) })

    func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    /// Long enough for a due timer and any command it would send.
    func settle() async throws { try await Task.sleep(for: .milliseconds(60)) }

    func connect() async throws {
        client.onFeedback = { [weak self] in if let value = $0 { self?.feedback.append(value) } }
        client.connect(port: 4455, password: "mock", remember: false)
        try await waitUntil { client.ready && client.state.recording != nil && client.state.buffer != nil }
    }

    func input(down: Set<Int>, held: Set<Int>, at stamp: TimeInterval? = nil) {
        var entry = Entry(tile: Tile(title: "OBS", symbol: "video", colorIndex: 0))
        entry.obs = .record
        client.input(down: down, held: held, entries: [entry, entry], screen: .unlocked, time: stamp ?? time.now,
                     commonTiming: true, settings: settings)
    }

    /// Presses key 0 and waits until its timer is running.
    func press() async throws {
        time.now += 1
        let count = time.pauses.count
        input(down: [0], held: [0])
        #expect(client.hasPress)
        try await waitUntil { time.pauses.count > count }
    }

    func release(at stamp: TimeInterval? = nil) { input(down: [], held: [], at: stamp) }
}

// The timer of the built-in OBS stop, on a manual clock. No real OBS or USB device.
@MainActor
struct OBSHoldTests {
    @Test func stopsOnceWhileHeldWithoutAnotherReport() async throws {
        let host = HoldHost()
        try await host.connect()
        defer { host.client.disconnect() }
        try await host.press()
        host.time.now += 0.69
        try await host.settle()
        #expect(host.client.hasPress && host.wire.controls.isEmpty)
        host.time.now += 0.02
        try await host.waitUntil { host.client.state.recording == .idle && !host.client.state.recordBusy }
        #expect(!host.client.hasPress)
        #expect(host.feedback == [NeighborFeedback(key: 0, phase: .stopRequested)])
        host.time.now += 1
        host.release()
        try await host.settle()
        #expect(host.wire.controls == [.stopRecord])
        let finite = host.time.pauses.allSatisfy { $0.isFinite }
        #expect(finite)
    }

    @Test func releaseBeforeTheTimerDecidesAlone() async throws {
        let cases: [(TimeInterval, OBSRequest)] = [(0.69, .split), (0.71, .stopRecord)]
        for (held, expected) in cases {
            let host = HoldHost()
            try await host.connect()
            defer { host.client.disconnect() }
            try await host.press()
            host.time.now += held
            host.release()
            try await host.waitUntil { !host.wire.controls.isEmpty && !host.client.state.recordBusy }
            host.time.now += 1
            try await host.settle()
            #expect(host.wire.controls == [expected])
        }
    }

    @Test func cancellableHoldOnlyWarnsAndExpires() async throws {
        let host = HoldHost()
        host.settings = LongPressSettings(recognition: 20, cancellation: 50)
        try await host.connect()
        defer { host.client.disconnect() }
        try await host.press()
        host.time.now += 0.21
        let warning = NeighborFeedback(key: 0, phase: .warning)
        try await host.waitUntil { host.feedback == [warning] }
        host.time.now += 0.3
        try await host.waitUntil { !host.client.hasPress }
        #expect(host.feedback == [warning, NeighborFeedback(key: 0, phase: .cancelled)])
        host.release()
        try await host.settle()
        #expect(host.wire.controls.isEmpty)
    }

    @Test func idleOutputIsNeitherStoppedNorStarted() async throws {
        let host = HoldHost()
        host.wire.recording = false
        try await host.connect()
        defer { host.client.disconnect() }
        try await host.press()
        host.time.now += 0.71
        try await host.waitUntil { !host.client.hasPress }
        host.release()
        try await host.settle()
        #expect(host.wire.controls.isEmpty)
    }

    enum Interruption: CaseIterable, Sendable {
        case layout, frame, locked, asleep, disconnected, chord, restarted
    }

    @Test(arguments: Interruption.allCases)
    func interruptedHoldNeverStops(_ interruption: Interruption) async throws {
        let host = HoldHost()
        try await host.connect()
        defer { host.client.disconnect() }
        try await host.press()
        switch interruption {
        case .layout: host.client.cancelInput()
        case .frame: host.client.resetFrame()
        case .locked: host.session = .locked
        case .asleep: host.client.sleep(true)
        case .disconnected: host.wire.close()
        case .chord: host.input(down: [1], held: [0, 1])
        case .restarted:
            // The same visible state, but a different recording.
            host.wire.emit(.recording(active: false, paused: false))
            host.wire.emit(.recording(active: true, paused: false))
        }
        if interruption != .locked { try await host.waitUntil { !host.client.hasPress } }
        host.time.now += 0.71
        try await host.waitUntil { !host.client.hasPress }
        host.session = .unlocked
        host.release()
        try await host.settle()
        #expect(host.wire.controls.isEmpty)
    }

    @Test func changeFoundByTheFinalCheckPreventsTheStop() async throws {
        let host = HoldHost()
        try await host.connect()
        defer { host.client.disconnect() }
        try await host.press()
        // OBS stopped, but its event has not arrived.
        host.wire.recording = false
        host.time.now += 0.71
        try await host.waitUntil { host.client.state.recording == .idle && !host.client.state.recordBusy }
        host.release()
        try await host.settle()
        #expect(host.wire.controls.isEmpty)
    }

    @Test func lateTimerLeavesTheDecisionToTheRelease() async throws {
        let host = HoldHost()
        try await host.connect()
        defer { host.client.disconnect() }
        try await host.press()
        host.time.now += 0.70 + PressTiming.maxTimerDelay + 0.1
        try await host.settle()
        #expect(host.client.hasPress && host.wire.controls.isEmpty)
        host.release()
        try await host.waitUntil { !host.wire.controls.isEmpty && !host.client.state.recordBusy }
        #expect(host.wire.controls == [.stopRecord])
    }

    @Test func eachPressUsesTheSettingsItStartedWith() async throws {
        let host = HoldHost()
        try await host.connect()
        defer { host.client.disconnect() }
        try await host.press()
        host.settings = LongPressSettings(recognition: 20, cancellation: 50)
        host.time.now += 0.6
        host.input(down: [], held: [0])
        #expect(host.client.hasPress && host.feedback.isEmpty)
        host.release()
        try await host.waitUntil { !host.wire.controls.isEmpty && !host.client.state.recordBusy }
        #expect(host.wire.controls == [.split])
    }
}

/// Stands in for the USB worker. A test answers after the reports that were read first.
@MainActor
private final class HoldGate {
    private(set) var keys: [Int] = []
    private(set) var started: [TimeInterval] = []
    private var answers: [@MainActor () -> Void] = []

    init(_ client: OBSClient) {
        client.confirmHold = { [weak self] key, time, confirmed in
            self?.keys.append(key)
            self?.started.append(time)
            self?.answers.append(confirmed)
        }
    }

    func confirm() { for answer in answers { answer() } }
}

// The timer asks the worker before it stops anything.
extension OBSHoldTests {
    /// Holds key 0 until its timer has asked. Returns the time of the key-down.
    private func holdUntilAsked(_ host: HoldHost, _ gate: HoldGate) async throws -> TimeInterval {
        try await host.press()
        let started = host.time.now
        host.time.now += 0.72
        try await host.waitUntil { !gate.keys.isEmpty }
        #expect(gate.keys == [0] && gate.started == [started])
        #expect(host.client.hasPress && host.wire.controls.isEmpty)
        return started
    }

    @Test func confirmedHoldStopsExactlyOnce() async throws {
        let host = HoldHost()
        try await host.connect()
        defer { host.client.disconnect() }
        let gate = HoldGate(host.client)
        _ = try await holdUntilAsked(host, gate)
        try await host.settle()
        #expect(host.client.hasPress && host.wire.controls.isEmpty)
        gate.confirm()
        gate.confirm()
        try await host.waitUntil { host.client.state.recording == .idle && !host.client.state.recordBusy }
        host.release()
        try await host.settle()
        #expect(host.wire.controls == [.stopRecord])
    }

    @Test func releaseReadBeforeTheConfirmationDecides() async throws {
        let cases: [(TimeInterval, OBSRequest)] = [(0.69, .split), (0.71, .stopRecord)]
        for (held, expected) in cases {
            let host = HoldHost()
            try await host.connect()
            defer { host.client.disconnect() }
            let gate = HoldGate(host.client)
            let started = try await holdUntilAsked(host, gate)
            host.release(at: started + held)
            gate.confirm()
            try await host.waitUntil { !host.wire.controls.isEmpty && !host.client.state.recordBusy }
            try await host.settle()
            #expect(host.wire.controls == [expected])
        }
    }

    @Test func lateConfirmationLeavesTheDecisionToTheRelease() async throws {
        let host = HoldHost()
        try await host.connect()
        defer { host.client.disconnect() }
        let gate = HoldGate(host.client)
        _ = try await holdUntilAsked(host, gate)
        host.time.now += PressTiming.maxTimerDelay
        gate.confirm()
        try await host.settle()
        #expect(host.client.hasPress && host.wire.controls.isEmpty)
        host.release()
        try await host.waitUntil { !host.wire.controls.isEmpty && !host.client.state.recordBusy }
        #expect(host.wire.controls == [.stopRecord])
    }

    @Test func confirmationOfAnotherPressOrSessionNeverStops() async throws {
        let host = HoldHost()
        try await host.connect()
        defer { host.client.disconnect() }
        let gate = HoldGate(host.client)
        _ = try await holdUntilAsked(host, gate)
        host.client.cancelInput()
        host.release()
        try await host.press()
        gate.confirm()
        #expect(host.client.hasPress)
        host.time.now += 0.72
        try await host.waitUntil { gate.keys.count == 2 }
        host.session = .locked
        gate.confirm()
        #expect(!host.client.hasPress)
        host.session = .unlocked
        try await host.settle()
        #expect(host.wire.controls.isEmpty)
    }

    private func hint(_ host: HoldHost) -> String? {
        host.client.face(Tile(title: "OBS", symbol: "video", colorIndex: 0), action: .record, locked: false).1
    }

    @Test func cancelledHintExpiresWithoutAKeyUp() async throws {
        let host = HoldHost()
        host.wire.recording = false
        try await host.connect()
        defer { host.client.disconnect() }
        try await host.press()
        host.time.now += 0.71
        try await host.waitUntil { !host.client.hasPress }
        #expect(hint(host) == "취소")
        try await host.waitUntil { host.time.pauses.last == OBSClient.hintDuration }
        host.time.now += OBSClient.hintDuration + 0.01
        try await host.waitUntil { self.hint(host) != "취소" }
        #expect(host.wire.controls.isEmpty)
    }

    // AC-024. The label expires on its own; the overlay around the held key is left alone.
    @Test func expiredLabelDoesNotClearTheCancelledFeedback() async throws {
        #expect(OBSClient.hintDuration <= 0.45)
        let host = HoldHost()
        host.wire.recording = false
        try await host.connect()
        defer { host.client.disconnect() }
        var events: [NeighborFeedback?] = []
        host.client.onFeedback = { events.append($0) }
        try await host.press()
        host.time.now += 0.71
        try await host.waitUntil { host.time.pauses.last == OBSClient.hintDuration }
        host.time.now += OBSClient.hintDuration + 0.01
        try await host.waitUntil { self.hint(host) != "취소" }
        host.time.now += 1
        host.release()
        try await host.settle()
        let cancelled: NeighborFeedback? = NeighborFeedback(key: 0, phase: .cancelled)
        #expect(events == [cancelled])
        #expect(host.wire.controls.isEmpty)
    }

    @Test func heldStopReportsTheOriginalKeyDown() async throws {
        let host = HoldHost()
        try await host.connect()
        defer { host.client.disconnect() }
        var keys: [Int] = [], times: [TimeInterval] = []
        host.client.onRequestSent = { keys.append($0); times.append($1) }
        try await host.press()
        let started = host.time.now
        host.time.now += 0.72
        try await host.waitUntil { host.client.state.recording == .idle && !host.client.state.recordBusy }
        host.release()
        try await host.settle()
        #expect(keys == [0] && times == [started])
        #expect(host.wire.controls == [.stopRecord])
    }

    @Test func warningOfAHeldKeyDoesNotExpire() async throws {
        let host = HoldHost()
        host.settings = LongPressSettings(recognition: 20, cancellation: 300)
        try await host.connect()
        defer { host.client.disconnect() }
        try await host.press()
        host.time.now += 0.21
        try await host.waitUntil { host.feedback == [NeighborFeedback(key: 0, phase: .warning)] }
        host.time.now += OBSClient.hintDuration + 1
        try await host.settle()
        #expect(host.client.hasPress && hint(host) == "떼면 종료")
    }
}

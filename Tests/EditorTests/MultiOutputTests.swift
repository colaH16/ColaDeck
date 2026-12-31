import DeckCore
import Foundation
import Testing
@testable import ColaDeck

private struct NoLogin: OBSCredentialStore {
    func read() async throws -> OBSLogin { throw OBSVaultError.notFound }
    func save(_ login: OBSLogin) async throws {}
    func remove() async throws {}
}

/// A scripted OBS. No socket, OBS or keychain.
@MainActor
private final class ListWire: OBSWire {
    /// With `broken`, the write itself fails although OBS may have received it.
    enum Reply { case normal, silent, responseOnly, eventOnly, rejected(Int), dropped, broken }

    var reply = Reply.normal
    var recording = OBSRecording.idle
    var buffer = false
    var bufferCode = 100
    var available = Set(OBSRequest.allCases.map(\.rawValue))
    /// Keeps the answers to status reads until `releaseReads`.
    var holdsReads = false
    private(set) var heldReads: [OBSMessage] = []
    private(set) var reads: [OBSRequest] = []
    private(set) var controls: [OBSRequest] = []
    private(set) var closed = false
    private var queued: [OBSMessage] = []
    private var reader: CheckedContinuation<OBSMessage, any Error>?

    func open(port: UInt16, password: String) async throws {}

    func send(_ request: OBSRequest, id: String) async throws {
        guard !closed else { throw OBSFailure.offline }
        switch request {
        case .version:
            emit(.response(id: id, request: request, code: 100, data: .available(available)))
        case .recordStatus:
            answer(.response(id: id, request: request, code: 100,
                             data: .recording(active: recording != .idle, paused: recording == .paused)), to: request)
        case .bufferStatus:
            let data: OBSData = bufferCode == 100 ? .buffer(buffer) : .none
            answer(.response(id: id, request: request, code: bufferCode, data: data), to: request)
        default:
            controls.append(request)
            control(request, id: id)
            if case .broken = reply { throw OBSFailure.offline }
        }
    }

    private func answer(_ message: OBSMessage, to request: OBSRequest) {
        reads.append(request)
        if holdsReads { heldReads.append(message) } else { emit(message) }
    }

    private func control(_ request: OBSRequest, id: String) {
        let response = OBSMessage.response(id: id, request: request, code: 100, data: .none)
        switch reply {
        case .silent: break
        case .dropped, .broken: close()
        case .rejected(let code): emit(.response(id: id, request: request, code: code, data: .none))
        case .responseOnly:
            _ = apply(request)
            emit(response)
        case .eventOnly: emit(apply(request))
        case .normal:
            let event = apply(request)
            emit(response)
            emit(event)
        }
    }

    private func apply(_ request: OBSRequest) -> OBSMessage {
        switch request {
        case .startRecord, .stopRecord:
            recording = request == .startRecord ? .recording : .idle
            return .recording(active: recording == .recording, paused: false)
        case .startBuffer, .stopBuffer:
            buffer = request == .startBuffer
            return .buffer(buffer)
        case .saveReplay: return .replaySaved
        default: return .fileChanged
        }
    }

    func releaseReads() {
        holdsReads = false
        let messages = heldReads
        heldReads = []
        for message in messages { emit(message) }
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
private final class ListHost {
    let wire = ListWire()
    let second = ListWire()
    private(set) var attempts = 0
    var now: TimeInterval = 1_000
    var session = ConsoleSession.unlocked
    var valid = true
    private var lost = false
    private(set) lazy var client = OBSClient(
        wireFactory: {
            self.attempts += 1
            return self.attempts == 1 ? self.wire : self.second
        }, vault: NoLogin(), session: { self.session }, retryDelay: .milliseconds(10), clock: { self.now })

    func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    /// Long enough for a message in flight and any command it would cause.
    func settle() async throws { try await Task.sleep(for: .milliseconds(60)) }

    func connect() async throws {
        client.connect(port: 4455, password: "mock", remember: false)
        try await waitUntil { client.multiReady }
    }

    func start(_ command: MultiOutput) -> Task<MultiResult, Never> {
        Task { await self.client.multiOutput(command, isValid: { self.valid }) }
    }

    func run(_ command: MultiOutput) async -> MultiResult { await start(command).value }

    /// Like a list, whose permission ends for good with the connection. Returns once the command was written.
    func startAndSend(_ command: MultiOutput) async throws -> Task<MultiResult, Never> {
        let task = Task {
            await self.client.multiOutput(command, isValid: {
                if !self.client.ready { self.lost = true }
                return self.valid && !self.lost
            })
        }
        try await waitUntil { !wire.controls.isEmpty }
        return task
    }
}

private enum Kind: Equatable { case done, requested, failed, blocked, unknown, skippedDependency }

private extension MultiResult {
    var kind: Kind {
        switch self {
        case .done: .done
        case .requested: .requested
        case .failed: .failed
        case .blocked: .blocked
        case .unknown: .unknown
        case .skippedDependency: .skippedDependency
        }
    }
}

@MainActor
struct MultiOutputTests {
    @Test func everyCommandIsSentOnceAndConfirmed() async throws {
        let host = ListHost()
        try await host.connect()
        defer { host.client.disconnect() }
        var reported = 0
        host.client.onRequestSent = { _, _ in reported += 1 }
        let commands: [MultiOutput] = [.startRecord, .splitRecord, .stopRecord, .startBuffer, .saveBuffer, .stopBuffer]
        for command in commands {
            let result = await host.run(command)
            #expect(result == .done)
        }
        #expect(host.wire.controls == [.startRecord, .split, .stopRecord, .startBuffer, .saveReplay, .stopBuffer])
        #expect(host.client.state.recording == .idle && host.client.state.buffer == false)
        // Lists belong to no key.
        #expect(reported == 0)
    }

    @Test(arguments: [MultiOutput.startRecord, .stopRecord, .startBuffer, .stopBuffer])
    func satisfiedStateIsDoneAfterAFreshReadOnly(_ command: MultiOutput) async throws {
        let host = ListHost()
        host.wire.recording = command == .startRecord ? .recording : .idle
        host.wire.buffer = command == .startBuffer
        try await host.connect()
        defer { host.client.disconnect() }
        let reads = host.wire.reads.count
        let result = await host.run(command)
        #expect(result == .done)
        #expect(host.wire.reads.count == reads + 1 && host.wire.controls.isEmpty)
    }

    // The cached state is stale because its event has not arrived.
    @Test func freshStateDecidesInsteadOfTheCachedOne() async throws {
        let host = ListHost()
        try await host.connect()
        defer { host.client.disconnect() }
        host.wire.recording = .recording
        let split = await host.run(.splitRecord)
        #expect(split == .done)
        host.wire.recording = .idle
        let stop = await host.run(.stopRecord)
        #expect(stop == .done)
        #expect(host.wire.controls == [.split])
    }

    @Test func impossibleCommandsFailWithoutSending() async throws {
        let cases: [(MultiOutput, OBSRecording)] = [
            (.splitRecord, .idle), (.splitRecord, .paused), (.startRecord, .paused), (.saveBuffer, .recording)
        ]
        for (command, recording) in cases {
            let host = ListHost()
            host.wire.recording = recording
            try await host.connect()
            defer { host.client.disconnect() }
            let result = await host.run(command)
            #expect(result.kind == .failed)
            #expect(host.wire.controls.isEmpty)
        }
    }

    @Test func pausedRecordingCanBeStopped() async throws {
        let host = ListHost()
        host.wire.recording = .paused
        try await host.connect()
        defer { host.client.disconnect() }
        let result = await host.run(.stopRecord)
        #expect(result == .done && host.wire.controls == [.stopRecord])
    }

    @Test func missingFeaturesFailWithAReason() async throws {
        let disabled = ListHost()
        disabled.wire.bufferCode = 504
        try await disabled.connect()
        defer { disabled.client.disconnect() }
        for _ in 0..<2 {
            let result = await disabled.run(.startBuffer)
            #expect(result == .failed("OBS 설정에서 리플레이 버퍼를 사용하도록 설정해 주세요."))
        }

        let old = ListHost()
        old.wire.recording = .recording
        old.wire.available.remove(OBSRequest.split.rawValue)
        try await old.connect()
        defer { old.client.disconnect() }
        let result = await old.run(.splitRecord)
        #expect(result.kind == .failed)
        #expect(disabled.wire.controls.isEmpty && old.wire.controls.isEmpty)
    }

    @Test func rejectionFailsAndTheNextCommandStillRuns() async throws {
        let host = ListHost()
        host.wire.recording = .recording
        host.wire.reply = .rejected(702)
        try await host.connect()
        defer { host.client.disconnect() }
        let rejected = await host.run(.splitRecord)
        #expect(rejected.kind == .failed)
        host.wire.reply = .normal
        let next = await host.run(.stopRecord)
        #expect(next == .done)
        #expect(host.wire.controls == [.split, .stopRecord])
    }

    @Test func responseAloneDoesNotProveASave() async throws {
        let host = ListHost()
        host.wire.buffer = true
        host.wire.reply = .responseOnly
        try await host.connect()
        defer { host.client.disconnect() }
        let task = host.start(.saveBuffer)
        try await host.waitUntil { !host.wire.controls.isEmpty }
        try await host.settle()
        #expect(host.client.state.bufferBusy)
        host.wire.emit(.replaySaved)
        let result = await task.value
        #expect(result == .done && host.wire.controls == [.saveReplay])
    }

    @Test func missingProofIsUnknownAfterTheDeadline() async throws {
        let cases: [(MultiOutput, ListWire.Reply, Kind)] = [
            (.startRecord, .silent, .unknown), (.startRecord, .eventOnly, .unknown), (.saveBuffer, .silent, .unknown),
            (.saveBuffer, .eventOnly, .unknown), (.saveBuffer, .responseOnly, .unknown),
            // Accepted by OBS, and the final read shows the result.
            (.startRecord, .responseOnly, .done)
        ]
        for (command, reply, expected) in cases {
            let host = ListHost()
            host.wire.buffer = true
            host.wire.reply = reply
            try await host.connect()
            defer { host.client.disconnect() }
            let task = host.start(command)
            try await host.waitUntil { !host.wire.controls.isEmpty }
            try await host.settle()
            host.now += 10.5
            let result = await task.value
            #expect(result.kind == expected)
            #expect(host.wire.controls.count == 1)
        }
    }

    @Test func unansweredStatusReadNeverSends() async throws {
        let host = ListHost()
        try await host.connect()
        defer { host.client.disconnect() }
        host.wire.holdsReads = true
        let task = host.start(.startRecord)
        try await host.waitUntil { !host.wire.heldReads.isEmpty }
        host.now += 5.5
        let result = await task.value
        #expect(result.kind == .unknown)
        host.wire.releaseReads()
        try await host.settle()
        #expect(host.wire.controls.isEmpty)
    }

    enum Interruption: CaseIterable, Sendable { case invalid, locked, cancelled, disconnected, changed }

    @Test(arguments: Interruption.allCases)
    func interruptionBeforeTheWriteSendsNothing(_ interruption: Interruption) async throws {
        let host = ListHost()
        try await host.connect()
        defer { host.client.disconnect() }
        host.wire.holdsReads = true
        let task = host.start(.startRecord)
        try await host.waitUntil { !host.wire.heldReads.isEmpty }
        switch interruption {
        case .invalid: host.valid = false
        case .locked: host.session = .locked
        case .cancelled: task.cancel()
        case .disconnected: host.client.disconnect()
        case .changed: host.wire.emit(.recording(active: false, paused: false))
        }
        // The answer that would allow the command arrives before anyone could react.
        host.wire.releaseReads()
        let result = await task.value
        #expect(result.kind == .blocked)
        host.valid = true
        host.session = .unlocked
        try await host.settle()
        #expect(host.wire.controls.isEmpty && !host.client.state.recordBusy)
    }

    // Opening a folder in the same list resets the input of the old frame.
    @Test func newFrameDoesNotCancelAList() async throws {
        let host = ListHost()
        try await host.connect()
        defer { host.client.disconnect() }
        host.wire.holdsReads = true
        let task = host.start(.startRecord)
        try await host.waitUntil { !host.wire.heldReads.isEmpty }
        host.client.resetFrame()
        host.client.cancelInput()
        for source in [DeckSource.mk2, .d200(0)] {
            host.client.resetFrame(from: source)
            host.client.cancelInput(from: source)
        }
        host.wire.releaseReads()
        let result = await task.value
        #expect(result == .done && host.wire.controls == [.startRecord])
    }

    @Test func cancelAfterTheWriteReturnsAndKeepsTheOutputBusy() async throws {
        let host = ListHost()
        host.wire.buffer = true
        host.wire.reply = .silent
        try await host.connect()
        defer { host.client.disconnect() }
        let task = host.start(.saveBuffer)
        try await host.waitUntil { !host.wire.controls.isEmpty }
        task.cancel()
        let result = await task.value
        #expect(result.kind == .blocked)
        // OBS may still save, so another command must wait for the end of this one.
        #expect(host.client.state.bufferBusy && host.wire.controls == [.saveReplay])
    }

    @Test func lostConnectionIsUnknownAndNotReplayed() async throws {
        for reply in [ListWire.Reply.dropped, .broken] {
            let host = ListHost()
            host.wire.reply = reply
            try await host.connect()
            defer { host.client.disconnect() }
            let task = try await host.startAndSend(.startRecord)
            let result = await task.value
            #expect(result.kind == .unknown)
            try await host.waitUntil { host.attempts == 2 && host.client.multiReady }
            try await host.settle()
            #expect(host.wire.controls == [.startRecord] && host.second.controls.isEmpty)
        }
    }

    enum Loss: CaseIterable, Sendable { case server, user, sleep }

    @Test(arguments: Loss.allCases, [true, false])
    func everyLossWhileWaitingIsUnknown(_ loss: Loss, isAccepted: Bool) async throws {
        let host = ListHost()
        host.wire.buffer = true
        // A response alone does not prove a save.
        host.wire.reply = isAccepted ? .responseOnly : .silent
        try await host.connect()
        defer { host.client.disconnect() }
        let task = try await host.startAndSend(.saveBuffer)
        try await host.settle()
        switch loss {
        case .server: host.wire.close()
        case .user: host.client.disconnect()
        case .sleep: host.client.sleep(true)
        }
        let result = await task.value
        #expect(result.kind == .unknown)
        #expect(host.wire.controls == [.saveReplay] && host.second.controls.isEmpty)
    }

    enum Stop: CaseIterable, Sendable { case cancelled, locked, invalid, cancelledAfterwards }

    @Test(arguments: Stop.allCases)
    func aCommandStoppedAroundTheLossStaysBlocked(_ stop: Stop) async throws {
        let host = ListHost()
        host.wire.reply = .silent
        try await host.connect()
        defer { host.client.disconnect() }
        let task = try await host.startAndSend(.startRecord)
        switch stop {
        case .cancelled: task.cancel()
        case .locked: host.session = .locked
        case .invalid: host.valid = false
        case .cancelledAfterwards: break
        }
        host.client.disconnect()
        if stop == .cancelledAfterwards { task.cancel() }
        let result = await task.value
        #expect(result.kind == .blocked)
        #expect(host.wire.controls == [.startRecord])
    }

    @Test func waitsForATransitionToEnd() async throws {
        let host = ListHost()
        try await host.connect()
        defer { host.client.disconnect() }
        host.wire.emit(.bufferTransition)
        try await host.waitUntil { host.client.state.buffer == nil }
        let reads = host.wire.reads.count
        let task = host.start(.saveBuffer)
        try await host.settle()
        #expect(host.wire.reads.count == reads && host.wire.controls.isEmpty)
        host.wire.buffer = true
        host.wire.emit(.buffer(true))
        let result = await task.value
        #expect(result == .done && host.wire.controls == [.saveReplay])
    }

    @Test func needsAReadyUnlockedConnectionAndAValidList() async throws {
        let host = ListHost()
        #expect(!host.client.multiReady)
        let offline = await host.run(.startRecord)
        #expect(offline.kind == .blocked)
        try await host.connect()
        defer { host.client.disconnect() }
        let reads = host.wire.reads.count
        host.session = .locked
        #expect(!host.client.multiReady)
        let locked = await host.run(.startRecord)
        host.session = .unlocked
        host.valid = false
        let invalid = await host.run(.startRecord)
        #expect(locked.kind == .blocked && invalid.kind == .blocked)
        #expect(host.wire.reads.count == reads && host.wire.controls.isEmpty)
    }
}

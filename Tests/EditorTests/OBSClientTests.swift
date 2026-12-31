import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// Only synthetic credentials, messages and key snapshots. No socket or keychain.
private actor ClientTestVault: OBSCredentialStore {
    private var login: OBSLogin?
    private(set) var saves = 0
    private(set) var removals = 0
    private let denySave: Bool
    private var holdsRemoval = false
    private var deniesRemoval = false

    init(denySave: Bool = false) { self.denySave = denySave }

    func read() throws -> OBSLogin {
        guard let login else { throw OBSVaultError.notFound }
        return login
    }

    func save(_ login: OBSLogin) throws {
        saves += 1
        if denySave { throw OBSVaultError.denied }
        self.login = login
    }

    func remove() async throws {
        removals += 1
        while holdsRemoval { try await Task.sleep(for: .milliseconds(3)) }
        if deniesRemoval { throw OBSVaultError.denied }
        login = nil
    }

    func holdRemoval(denied: Bool) {
        holdsRemoval = true
        deniesRemoval = denied
    }

    func finishRemoval() { holdsRemoval = false }

    var port: UInt16? { login?.port }
}

@MainActor
private final class ClientTestWire: OBSWire {
    var holdAuthentication = false
    var openFailure: OBSFailure?
    var opening = false
    var authenticated = false
    var closed = false
    var disconnectOnControl = false
    var failStopSend = false
    var deferredStatus: OBSRequest?
    var deferredResponse: OBSMessage?
    var recording = true
    var buffer = true
    var controls: [OBSRequest] = []
    var queries: [OBSRequest] = []
    private var queued: [OBSMessage] = []
    private var reader: CheckedContinuation<OBSMessage, any Error>?

    func open(port: UInt16, password: String) async throws {
        opening = true
        guard port == 4556, password == "mock-obs-login" else { throw OBSFailure.authentication }
        while holdAuthentication && !closed { try await Task.sleep(for: .milliseconds(3)) }
        guard !closed else { throw OBSFailure.offline }
        if let openFailure { throw openFailure }
        authenticated = true
    }

    func send(_ request: OBSRequest, id: String) async throws {
        guard !closed, authenticated else { throw OBSFailure.offline }
        let data: OBSData
        switch request {
        case .version: data = .available(Set(OBSRequest.allCases.map(\.rawValue)))
        case .bufferStatus: data = .buffer(buffer)
        case .recordStatus: data = .recording(active: recording, paused: false)
        default:
            if failStopSend && (request == .stopRecord || request == .stopBuffer) { throw OBSFailure.offline }
            controls.append(request)
            if disconnectOnControl {
                close()
                return
            }
            emit(.response(id: id, request: request, code: 100, data: .none))
            switch request {
            case .split: emit(.fileChanged)
            case .saveReplay: emit(.replaySaved)
            case .startRecord, .stopRecord:
                recording = request == .startRecord
                emit(.recording(active: recording, paused: false))
            case .startBuffer, .stopBuffer:
                buffer = request == .startBuffer
                emit(.buffer(buffer))
            default: break
            }
            return
        }
        queries.append(request)
        let response = OBSMessage.response(id: id, request: request, code: 100, data: data)
        if request == deferredStatus {
            deferredResponse = response
        } else {
            emit(response)
        }
    }

    func receive() async throws -> OBSMessage {
        guard !closed else { throw OBSFailure.offline }
        if !queued.isEmpty { return queued.removeFirst() }
        guard reader == nil else { throw OBSFailure.malformed }
        return try await withCheckedThrowingContinuation { reader = $0 }
    }

    func emit(_ event: OBSMessage) {
        if let reader {
            self.reader = nil
            reader.resume(returning: event)
        } else {
            queued.append(event)
        }
    }

    func close() {
        closed = true
        reader?.resume(throwing: OBSFailure.offline)
        reader = nil
    }
}

@MainActor
private final class ClientTestHost {
    let vault: ClientTestVault
    let first = ClientTestWire()
    let second = ClientTestWire()
    var session = ConsoleSession.unlocked
    var attempts = 0

    init(denySave: Bool = false) { vault = ClientTestVault(denySave: denySave) }

    func client() -> OBSClient {
        OBSClient(wireFactory: {
            self.attempts += 1
            return self.attempts == 1 ? self.first : self.second
        }, vault: vault, session: { self.session }, retryDelay: .milliseconds(20))
    }
}

@MainActor
struct OBSClientTests {
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(4))
        }
    }

    private func connect(_ client: OBSClient, remember: Bool = false) {
        client.connect(port: 4556, password: "mock-obs-login", remember: remember)
    }

    // Two replay keys, as on boards that had separate buffer and save keys before v4.
    private func input(_ client: OBSClient, key: Int? = nil, screen: ConsoleSession = .unlocked,
                       time: TimeInterval = HIDReport.now, continuing: Bool = false,
                       from source: DeckSource = .mk2) {
        let actions: [OBSAction] = [.record, .buffer, .buffer]
        let entries: [Entry?] = actions.map { action in
            var entry = Entry(tile: Tile(title: "OBS", symbol: "video", colorIndex: 0), visible: true)
            entry.obs = action
            return entry
        }
        let keys = Set([key].compactMap { $0 })
        client.input(down: continuing ? [] : keys, held: keys, entries: entries, screen: screen, time: time,
                     from: source)
    }

    private func waitForOutputs(_ client: OBSClient) async throws {
        try await waitUntil {
            client.ready && client.state.recording != nil && client.state.buffer != nil
        }
    }

    @Test(arguments: [0, 1, 2])
    func directConnectionRecoversWithFreshStateAndRequiresRelease(_ key: Int) async throws {
        let host = ClientTestHost()
        host.second.recording = false
        host.second.buffer = false
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        input(client)
        input(client, key: key)
        #expect(client.hasPress)
        host.first.close()
        try await waitUntil {
            host.attempts == 2 && client.ready && client.state.recording == .idle && client.state.buffer == false
        }
        let replayKey = key == 0 ? 2 : key
        input(client, key: replayKey)
        #expect(!client.hasPress && !client.state.bufferBusy)
        // The old release must not split, stop or start the newly observed output.
        input(client)
        #expect(!client.state.recordBusy && !client.state.bufferBusy)
        input(client, key: replayKey)
        #expect(client.hasPress && !client.state.bufferBusy)
        input(client)
        try await waitUntil { client.state.buffer == true && !client.state.bufferBusy }
        #expect(host.first.controls.isEmpty)
        #expect(host.second.controls == [.startBuffer])
        #expect(host.second.queries.filter { $0 == .bufferStatus }.count >= 2)
        let saves = await host.vault.saves
        #expect(saves == 0)
        client.disconnect()
        try await Task.sleep(for: .milliseconds(80))
        #expect(!client.active && host.attempts == 2)
    }

    @Test(arguments: [1, 2])
    func sentRequestIsNotReplayedOnRecovery(_ key: Int) async throws {
        let host = ClientTestHost()
        host.first.disconnectOnControl = true
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        input(client)
        input(client, key: key)
        #expect(client.hasPress && !client.state.bufferBusy)
        input(client)
        try await waitUntil { host.attempts == 2 && client.ready && client.state.buffer == true }
        #expect(host.first.controls == [.saveReplay])
        #expect(host.second.controls.isEmpty)
        #expect(!client.state.bufferBusy)
    }

    // AC-003. Clearing the previous hint must not replace the HID frame before
    // Discord has registered the new press and can protect its matching key-up.
    @Test func pausedHintClearsAfterTheNewDiscordPressIsDispatched() async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        host.first.emit(.recording(active: true, paused: true))
        try await waitUntil { client.state.recording == .paused }
        input(client, key: 0)
        input(client)
        let tile = Tile(title: "OBS", symbol: "video", colorIndex: 0)
        #expect(client.face(tile, action: .record, locked: false).1 == "분할 불가")
        var talk = Entry(tile: tile)
        talk.action = .discord(DiscordBinding(.talk))
        var rendered = false
        client.onDisplayChange = { rendered = true }
        client.input(down: [0], held: [0], entries: [talk], screen: .unlocked, time: HIDReport.now)
        #expect(!rendered)
        try await waitUntil { rendered }
        #expect(client.face(tile, action: .record, locked: false).1 == "일시정지")
        #expect(host.first.controls.isEmpty)
    }

    @Test(arguments: [1, 2])
    func queuedPressCannotReverseAnExternalChange(_ key: Int) async throws {
        let host = ClientTestHost()
        host.first.buffer = false
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        let timestamp = HIDReport.now
        host.first.buffer = true
        host.first.emit(.buffer(true))
        try await waitUntil { client.state.buffer == true }
        input(client, key: key, time: timestamp)
        #expect(!client.hasPress)
        input(client)
        #expect(!client.state.bufferBusy)
        #expect(host.first.controls.isEmpty)
    }

    @Test func startupNotReadyIsTransient() async throws {
        let host = ClientTestHost()
        host.first.openFailure = .rejected(207)
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        #expect(host.attempts == 2)
        #expect(host.second.controls.isEmpty)
    }

    @Test(arguments: [OBSFailure.authentication, .insecure])
    func offlineStartupRetriesButAuthenticationRejectionStops(_ failure: OBSFailure) async throws {
        let host = ClientTestHost()
        host.first.openFailure = .offline
        host.second.openFailure = failure
        let client = host.client()
        defer { client.disconnect() }
        connect(client, remember: true)
        try await waitUntil { host.second.opening && !client.active }
        try await Task.sleep(for: .milliseconds(80))
        #expect(host.attempts == 2)
        #expect(!client.ready)
        let saves = await host.vault.saves
        #expect(saves == 0)
        #expect(host.second.queries.isEmpty && host.second.controls.isEmpty)
    }

    @Test func credentialsAreSavedOnlyAfterAuthenticationAndCanBeRestoredAndRemoved() async throws {
        let host = ClientTestHost()
        host.first.holdAuthentication = true
        let client = host.client()
        defer { client.disconnect() }
        connect(client, remember: true)
        try await waitUntil { host.first.opening }
        let attemptsBeforeAuth = await host.vault.saves
        #expect(attemptsBeforeAuth == 0)
        input(client, key: 0)
        host.first.holdAuthentication = false
        try await waitForOutputs(client)
        input(client)
        try await waitUntil { !client.vaultBusy }
        let port = await host.vault.port
        #expect(port == 4556)
        #expect(host.first.controls.isEmpty)
        client.disconnect()
        client.restore()
        try await waitForOutputs(client)
        #expect(host.second.authenticated)
        let saves = await host.vault.saves
        #expect(saves == 1)
        client.disconnect()
        client.forget()
        try await waitUntil { !client.vaultBusy }
        let removals = await host.vault.removals
        let removedPort = await host.vault.port
        #expect(removals == 1)
        #expect(removedPort == nil)
    }

    @Test func failedSaveIsReportedWithoutLosingLiveConnection() async throws {
        let host = ClientTestHost(denySave: true)
        let client = host.client()
        defer { client.disconnect() }
        connect(client, remember: true)
        try await waitForOutputs(client)
        try await waitUntil { !client.vaultBusy && !client.vaultNotice.isEmpty }
        let saves = await host.vault.saves
        let port = await host.vault.port
        #expect(saves == 1)
        #expect(port == nil)
        #expect(!client.vaultNotice.contains("mock-obs-login"))
        #expect(client.ready && host.attempts == 1)
    }

    enum DeletionEnd: CaseIterable, Sendable { case failed, succeeded, locked, disconnected, reconnected }

    // Authentication succeeds while the deletion of the older login is still running.
    @Test(arguments: DeletionEnd.allCases)
    func requestedSaveWaitsForARunningDeletion(_ end: DeletionEnd) async throws {
        let host = ClientTestHost()
        try await host.vault.save(OBSLogin(port: 4000, password: "mock-old-login"))
        await host.vault.holdRemoval(denied: end != .succeeded)
        host.first.holdAuthentication = true
        let client = host.client()
        defer { client.disconnect() }
        connect(client, remember: true)
        try await waitUntil { host.first.opening }
        client.forget()
        host.first.holdAuthentication = false
        try await waitForOutputs(client)
        let savesDuringDeletion = await host.vault.saves
        #expect(client.vaultBusy && savesDuringDeletion == 1)

        if end == .locked { host.session = .locked }
        if end == .disconnected || end == .reconnected { client.disconnect() }
        await host.vault.finishRemoval()
        switch end {
        case .failed, .locked:
            try await waitUntil { !client.vaultBusy && client.vaultNotice.contains("새 로그인") }
            // A save that was refused while locked must not follow after the unlock.
            host.session = .unlocked
        case .succeeded, .disconnected:
            try await waitUntil { !client.vaultBusy && !client.active }
        case .reconnected:
            try await waitUntil { !client.vaultBusy }
            connect(client)
            try await waitForOutputs(client)
        }
        try await Task.sleep(for: .milliseconds(60))

        let saves = await host.vault.saves
        let port = await host.vault.port
        let removals = await host.vault.removals
        #expect(saves == (end == .failed ? 2 : 1) && removals == 1)
        switch end {
        case .failed: #expect(port == 4556)
        case .succeeded: #expect(port == nil)
        case .locked, .disconnected, .reconnected: #expect(port == 4000)
        }
        #expect(client.active == (end != .succeeded && end != .disconnected))
        #expect(host.attempts == (end == .reconnected ? 2 : 1))
        #expect(!client.vaultBusy)
        if end == .failed || end == .locked {
            #expect(client.vaultNotice.contains("삭제하지 못했습니다"))
            #expect(client.vaultNotice.contains(end == .failed ? "저장했습니다" : "저장하지 않았습니다"))
        }
    }

    @Test func blockedInputAndCancelledHoldCannotSend() async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        input(client)
        for screen in [ConsoleSession.locked, .unknown] {
            input(client, key: 2, screen: screen)
            input(client)
            host.session = screen
            input(client, key: 1)
            input(client)
            host.session = .unlocked
        }
        input(client, key: 0)
        client.cancelInput()
        input(client)
        input(client, key: 1)
        input(client)
        try await waitUntil { host.first.controls.contains(.saveReplay) && !client.state.bufferBusy }
        #expect(host.first.controls == [.saveReplay])
    }

    // Exercise both replay keys through the full client, including the
    // status recheck. Synthetic key-up timestamps avoid racing the hold timer.
    @Test(arguments: [1, 2], [false, true])
    func replayActsOnlyOnRelease(key: Int, active: Bool) async throws {
        let cases: [((TimeInterval) -> TimeInterval, OBSRequest?)] = [
            ({ ($0 + 1.5).nextDown }, active ? .saveReplay : .startBuffer),
            ({ $0 + 1.5 }, active ? .stopBuffer : nil),
            ({ ($0 + 4).nextDown }, active ? .stopBuffer : nil),
            ({ $0 + 4 }, nil)
        ]
        for (endTime, expected) in cases {
            let host = ClientTestHost()
            host.first.buffer = active
            let client = host.client()
            defer { client.disconnect() }
            connect(client)
            try await waitForOutputs(client)
            var feedback: [NeighborFeedback] = []
            client.onFeedback = { if let event = $0 { feedback.append(event) } }
            let baseline = host.first.queries.count
            let start = HIDReport.now
            input(client, key: key, time: start)
            #expect(client.hasPress && !client.state.bufferBusy)
            let end = endTime(start)
            input(client, time: end)
            #expect(!client.hasPress)
            if let expected {
                try await waitUntil { !host.first.controls.isEmpty && !client.state.bufferBusy }
                #expect(host.first.controls == [expected])
                #expect(host.first.queries.dropFirst(baseline).first == .bufferStatus)
                #expect(client.state.buffer == (expected != .stopBuffer))
            } else {
                #expect(!client.state.bufferBusy && host.first.controls.isEmpty)
                #expect(host.first.queries.count == baseline)
            }
            if end == start + 4 {
                #expect(feedback == [NeighborFeedback(key: key, phase: .cancelled)])
            } else if expected == .stopBuffer {
                #expect(feedback == [NeighborFeedback(key: key, phase: .stopRequested)])
            } else {
                #expect(feedback.isEmpty)
            }
        }
    }

    @Test(arguments: [0, 1, 2])
    func unrelatedOutputChangePreservesWarningAndStop(_ key: Int) async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        var feedback: [NeighborFeedback?] = []
        client.onFeedback = { feedback.append($0) }
        let start = HIDReport.now
        input(client, key: key, time: start)
        input(client, key: key, time: start + 1.5, continuing: true)
        let warning = NeighborFeedback(key: key, phase: .warning)
        #expect(feedback.last == .some(warning))
        if key == 0 {
            host.first.buffer = false
            host.first.emit(.buffer(false))
            try await waitUntil { client.state.buffer == false }
        } else {
            host.first.recording = false
            host.first.emit(.recording(active: false, paused: false))
            try await waitUntil { client.state.recording == .idle }
        }
        #expect(client.hasPress && host.first.controls.isEmpty)
        #expect(feedback.last == .some(warning))
        let tile = Tile(title: "OBS", symbol: "video", colorIndex: 0)
        for action in [OBSAction.record, .buffer] {
            let isTarget = (key == 0) == (action == .record)
            let label = client.face(tile, action: action, locked: false).1
            #expect((label == "떼면 종료") == isTarget)
        }
        input(client, time: start + 2)
        try await waitUntil { !host.first.controls.isEmpty && !client.state.recordBusy && !client.state.bufferBusy }
        let expected: OBSRequest = key == 0 ? .stopRecord : .stopBuffer
        #expect(host.first.controls == [expected])
        #expect(feedback.compactMap { $0 } == [warning, NeighborFeedback(key: key, phase: .stopRequested)])
    }

    // AC-024. A delayed stop must not hide the warning for a different live hold.
    @Test(arguments: [0, 1, 2])
    func earlierStopCannotCoverAnotherWarning(_ key: Int) async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        var feedback: [NeighborFeedback?] = []
        client.onFeedback = { feedback.append($0) }
        host.first.deferredStatus = key == 0 ? .recordStatus : .bufferStatus
        let start = HIDReport.now
        input(client, key: key, time: start)
        input(client, time: start + 1.5)
        try await waitUntil { host.first.deferredResponse != nil }
        let reply = try #require(host.first.deferredResponse)

        let next = key == 0 ? 1 : 0
        input(client, key: next, time: start + 2)
        input(client, key: next, time: start + 3.5, continuing: true)
        let warning = NeighborFeedback(key: next, phase: .warning)
        #expect(feedback.last == .some(warning))
        host.first.emit(reply)
        try await waitUntil { !host.first.controls.isEmpty && !client.state.recordBusy && !client.state.bufferBusy }
        #expect(client.hasPress && feedback.last == .some(warning))
        input(client, time: start + 6)
        #expect(feedback.last == .some(NeighborFeedback(key: next, phase: .cancelled)))
        #expect(host.first.controls == [key == 0 ? OBSRequest.stopRecord : .stopBuffer])
    }

    @Test func overlappingStopChecksKeepTheirOwnFeedbackOrigins() async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        var feedback: [NeighborFeedback] = []
        client.onFeedback = { if let event = $0 { feedback.append(event) } }
        host.first.deferredStatus = .bufferStatus
        let start = HIDReport.now
        input(client, key: 1, time: start)
        input(client, time: start + 1.5)
        try await waitUntil { host.first.deferredResponse != nil }
        let reply = try #require(host.first.deferredResponse)
        #expect(feedback.isEmpty && host.first.controls.isEmpty)

        input(client, key: 0, time: start + 2)
        input(client, time: start + 3.5)
        try await waitUntil { client.state.recording == .idle }
        let record = NeighborFeedback(key: 0, phase: .stopRequested)
        #expect(feedback == [record] && client.state.bufferBusy)
        host.first.emit(reply)
        try await waitUntil { client.state.buffer == false }
        #expect(host.first.controls == [.stopRecord, .stopBuffer])
        #expect(feedback == [record, NeighborFeedback(key: 1, phase: .stopRequested)])
    }

    enum Interruption: CaseIterable, Sendable { case none, locked, usb, sendFailure }

    @Test(arguments: [0, 1, 2], Interruption.allCases)
    func recheckBeforeStopHonorsLateCancellation(key: Int, interruption: Interruption) async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        input(client)
        let record = key == 0
        host.first.deferredStatus = record ? .recordStatus : .bufferStatus
        let warning = NeighborFeedback(key: key, phase: .warning)
        let stop = NeighborFeedback(key: key, phase: .stopRequested)
        var feedback: [NeighborFeedback] = []
        client.onFeedback = { if let event = $0 { feedback.append(event) } }
        input(client, key: key)
        try await waitUntil { feedback.contains(warning) }
        #expect(feedback == [warning])
        #expect(client.hasPress && !client.state.recordBusy && !client.state.bufferBusy)
        #expect(host.first.controls.isEmpty && host.first.deferredResponse == nil)
        input(client)
        try await waitUntil { host.first.deferredResponse != nil }
        #expect(feedback == [warning])
        #expect(host.first.controls.isEmpty)
        let reply = try #require(host.first.deferredResponse)
        switch interruption {
        case .none: break
        case .locked: host.session = .locked
        case .usb: client.cancelInput()
        case .sendFailure: host.first.failStopSend = true
        }
        host.first.emit(reply)
        // A lock or failed send can close the wire before the next event.
        host.first.emit(record ? .buffer(false) : .recording(active: false, paused: false))
        try await waitUntil {
            let otherUpdated = record ? client.state.buffer == false : client.state.recording == .idle
            return ((interruption == .locked || interruption == .sendFailure) && host.first.closed) ||
                (otherUpdated && !client.state.recordBusy && !client.state.bufferBusy)
        }
        if interruption == .none {
            let expected: OBSRequest = record ? .stopRecord : .stopBuffer
            #expect(host.first.controls == [expected])
            if record { #expect(client.state.recording == .idle) }
            else { #expect(client.state.buffer == false) }
            #expect(feedback == [warning, stop])
        } else {
            #expect(host.first.controls.isEmpty)
            #expect(host.first.recording && host.first.buffer)
            #expect(!feedback.contains(stop))
            if interruption == .sendFailure { #expect(host.first.closed) }
        }
    }

    // Deliver one continuous hold without yielding to the wall-clock timer.
    @Test(arguments: [0, 1, 2])
    func heldReportsUseTheExistingFeedbackBoundaries(_ key: Int) async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        var feedback: [NeighborFeedback] = []
        client.onFeedback = { if let event = $0 { feedback.append(event) } }
        let start = HIDReport.now
        func held(_ time: TimeInterval) {
            input(client, key: key, time: time, continuing: time != start)
        }
        held(start)
        held((start + 1.5).nextDown)
        #expect(feedback.isEmpty)
        held(start + 1.5)
        let warning = NeighborFeedback(key: key, phase: .warning)
        #expect(feedback == [warning])
        held((start + 4).nextDown)
        #expect(feedback == [warning] && client.hasPress)
        held(start + 4)
        #expect(feedback == [warning, NeighborFeedback(key: key, phase: .cancelled)])
        #expect(!client.hasPress && !client.state.recordBusy && !client.state.bufferBusy)
        input(client, time: start + 4.1)
        #expect(!client.state.recordBusy && !client.state.bufferBusy && host.first.controls.isEmpty)
    }

    // MARK: Request feedback

    private struct Sent: Equatable {
        let key: Int
        let started: TimeInterval
    }

    @Test(arguments: [0, 1], [false, true])
    func sentCommandReportsItsKeyDown(key: Int, active: Bool) async throws {
        try await checkReport(key: key, active: active, held: 0.1)
        try await checkReport(key: key, active: active, held: 1.6)
    }

    private func checkReport(key: Int, active: Bool, held: TimeInterval) async throws {
        let host = ClientTestHost()
        host.first.recording = active
        host.first.buffer = active
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        var sent: [Sent] = []
        client.onRequestSent = { sent.append(Sent(key: $0, started: $1)) }
        host.first.deferredStatus = key == 0 ? .recordStatus : .bufferStatus
        let start = HIDReport.now
        input(client, key: key, time: start)
        input(client, time: start + held)
        guard active || held < 1.5 else {
            // A long press on an idle output has no command.
            try await Task.sleep(for: .milliseconds(40))
            #expect(sent.isEmpty && host.first.controls.isEmpty)
            return
        }
        try await waitUntil { host.first.deferredResponse != nil }
        #expect(sent.isEmpty && host.first.controls.isEmpty)
        let reply = try #require(host.first.deferredResponse)
        host.first.emit(reply)
        try await waitUntil { !sent.isEmpty && !client.state.recordBusy && !client.state.bufferBusy }
        let expected: OBSRequest
        if !active { expected = key == 0 ? .startRecord : .startBuffer }
        else if held < 1.5 { expected = key == 0 ? .split : .saveReplay }
        else { expected = key == 0 ? .stopRecord : .stopBuffer }
        #expect(host.first.controls == [expected])
        #expect(sent == [Sent(key: key, started: start)])
    }

    @Test func lateCommandKeepsItsOwnPress() async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        var sent: [Sent] = []
        client.onRequestSent = { sent.append(Sent(key: $0, started: $1)) }
        host.first.deferredStatus = .bufferStatus
        let start = HIDReport.now
        input(client, key: 1, time: start)
        input(client, time: start + 0.1)
        try await waitUntil { host.first.deferredResponse != nil }
        let reply = try #require(host.first.deferredResponse)
        input(client, key: 0, time: start + 0.2)
        input(client, time: start + 0.3)
        let second = Sent(key: 0, started: start + 0.2)
        try await waitUntil { !sent.isEmpty }
        #expect(sent == [second])
        host.first.emit(reply)
        try await waitUntil { sent.count == 2 && !client.state.bufferBusy }
        #expect(sent == [second, Sent(key: 1, started: start)])
        #expect(host.first.controls == [.split, .saveReplay])
    }

    enum Unsent: CaseIterable, Sendable { case cancelled, changed, locked, disconnected, sendFailure }

    @Test(arguments: Unsent.allCases)
    func commandThatWasNotSentIsNotReported(_ reason: Unsent) async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        var sent: [Sent] = []
        client.onRequestSent = { sent.append(Sent(key: $0, started: $1)) }
        host.first.deferredStatus = .bufferStatus
        let start = HIDReport.now
        input(client, key: 1, time: start)
        input(client, time: start + 1.6)
        try await waitUntil { host.first.deferredResponse != nil }
        let reply = try #require(host.first.deferredResponse)
        switch reason {
        case .cancelled: client.cancelInput()
        case .changed:
            host.first.buffer = false
            host.first.emit(.buffer(false))
            try await waitUntil { client.state.buffer == false }
        case .locked: host.session = .locked
        case .disconnected: client.disconnect()
        case .sendFailure: host.first.failStopSend = true
        }
        host.first.emit(reply)
        try await Task.sleep(for: .milliseconds(60))
        #expect(sent.isEmpty && host.first.controls.isEmpty && host.second.controls.isEmpty)
    }

    @Test func customShortCommandReportsOnlyItsOwnPress() async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        var sent: [Sent] = []
        client.onRequestSent = { sent.append(Sent(key: $0, started: $1)) }
        let pressed = HIDReport.now
        let targets = client.targets(at: pressed, screen: .unlocked)
        let target = try #require(targets.record)

        // A cancelled press must not lend its key to a later command without one.
        host.first.deferredStatus = .recordStatus
        let first = client.runShort(.record, expecting: target, screen: .unlocked, key: 4, started: pressed)
        #expect(first)
        try await waitUntil { host.first.deferredResponse != nil }
        let reply = try #require(host.first.deferredResponse)
        client.cancelInput()
        host.first.deferredStatus = nil
        host.first.emit(reply)
        try await Task.sleep(for: .milliseconds(40))
        #expect(sent.isEmpty && host.first.controls.isEmpty)
        let second = client.runShort(.record, expecting: target, screen: .unlocked)
        #expect(second)
        try await waitUntil { host.first.controls == [.split] && !client.state.recordBusy }
        #expect(sent.isEmpty)

        let third = client.runShort(.record, expecting: target, screen: .unlocked, key: 4, started: pressed)
        #expect(third)
        try await waitUntil { host.first.controls.count == 2 && !client.state.recordBusy }
        #expect(sent == [Sent(key: 4, started: pressed)])
    }

    // MARK: Two decks

    /// Holds back the answer to the status check of the command that `start` asks for, and returns it.
    private func pend(_ status: OBSRequest, on host: ClientTestHost, _ start: () -> Void) async throws -> OBSMessage {
        host.first.deferredResponse = nil
        host.first.deferredStatus = status
        start()
        try await waitUntil { host.first.deferredResponse != nil }
        host.first.deferredStatus = nil
        return try #require(host.first.deferredResponse)
    }

    // The MK.2 waits for the recording and the D200, which was used last, for the replay buffer.
    @Test(arguments: [false, true], [false, true])
    func cancellingOneDeckKeepsTheCommandOfTheOther(cancelsLast: Bool, resettingFrame: Bool) async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        var sent: [Sent] = []
        client.onRequestSent = { sent.append(Sent(key: $0, started: $1)) }
        let start = HIDReport.now
        let record = try await pend(.recordStatus, on: host) {
            input(client, key: 0, time: start)
            input(client, time: start + 0.1)
        }
        let buffer = try await pend(.bufferStatus, on: host) {
            input(client, key: 1, time: start + 0.2, from: .d200(0))
            input(client, time: start + 0.3, from: .d200(0))
        }
        #expect(client.state.recordBusy && client.state.bufferBusy)

        let source: DeckSource = cancelsLast ? .d200(0) : .mk2
        if resettingFrame { client.resetFrame(from: source) } else { client.cancelInput(from: source) }
        #expect(client.state.recordBusy == cancelsLast && client.state.bufferBusy == !cancelsLast)

        host.first.emit(record)
        host.first.emit(buffer)
        try await waitUntil { !sent.isEmpty && !client.state.recordBusy && !client.state.bufferBusy }
        try await Task.sleep(for: .milliseconds(40))
        #expect(host.first.controls == [cancelsLast ? .split : .saveReplay])
        #expect(sent == [cancelsLast ? Sent(key: 0, started: start) : Sent(key: 1, started: start + 0.2)])
    }

    @Test func cancellingADeckEndsAllItsPendingCommands() async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        let targets = client.targets(at: HIDReport.now, screen: .unlocked)
        let recordTarget = try #require(targets.record), bufferTarget = try #require(targets.buffer)
        let record = try await pend(.recordStatus, on: host) {
            _ = client.runShort(.record, expecting: recordTarget, screen: .unlocked, from: .d200(1))
        }
        let buffer = try await pend(.bufferStatus, on: host) {
            _ = client.runShort(.buffer, expecting: bufferTarget, screen: .unlocked, from: .d200(1))
        }
        // Neither the other D200 nor the MK.2 has started anything.
        client.cancelInput(from: .d200(0))
        client.cancelInput(from: .mk2)
        #expect(client.state.recordBusy && client.state.bufferBusy)
        client.cancelInput(from: .d200(1))
        #expect(!client.state.recordBusy && !client.state.bufferBusy)
        host.first.emit(record)
        host.first.emit(buffer)
        try await Task.sleep(for: .milliseconds(60))
        #expect(host.first.controls.isEmpty)
    }

    @Test(arguments: [false, true])
    func pendingCommandAndHeldKeyOfTwoDecksEndSeparately(cancelsPress: Bool) async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        let start = HIDReport.now
        let buffer = try await pend(.bufferStatus, on: host) {
            input(client, key: 1, time: start)
            input(client, time: start + 0.1)
        }
        input(client, key: 0, time: start + 0.2, from: .d200(0))
        #expect(client.hasPress && client.state.bufferBusy)

        client.resetFrame(from: cancelsPress ? .d200(0) : .mk2)
        #expect(client.hasPress == !cancelsPress && client.state.bufferBusy == cancelsPress)
        host.first.emit(buffer)
        input(client, time: start + 0.3, from: .d200(0))
        try await waitUntil {
            !host.first.controls.isEmpty && !client.state.recordBusy && !client.state.bufferBusy
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(host.first.controls == [cancelsPress ? .saveReplay : .split])
    }

    // One deck can still show its locked frame after the console was unlocked.
    @Test func lockedFrameOfOneDeckKeepsTheCommandOfTheOther() async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        let start = HIDReport.now
        let buffer = try await pend(.bufferStatus, on: host) {
            input(client, key: 1, time: start, from: .d200(0))
            input(client, time: start + 0.1, from: .d200(0))
        }
        input(client, key: 0, screen: .locked, time: start + 0.2)
        input(client, screen: .locked, time: start + 0.3)
        #expect(!client.hasPress && client.state.bufferBusy)
        host.first.emit(buffer)
        try await waitUntil { !host.first.controls.isEmpty && !client.state.bufferBusy }
        #expect(host.first.controls == [.saveReplay])
    }

    enum HoldEnd: CaseIterable, Sendable { case timeout, cancelled, externalChange }

    @Test(arguments: [OBSAction.record, .buffer], HoldEnd.allCases)
    func feedbackTracksTheHeldKeyAndClearsOnInterruption(action: OBSAction, end: HoldEnd) async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        input(client)

        let key = 7
        var entry = Entry(tile: Tile(title: "OBS", symbol: "video", colorIndex: 0))
        entry.obs = action
        var entries = [Entry?](repeating: nil, count: 15)
        entries[key] = entry
        let warning = NeighborFeedback(key: key, phase: .warning)
        let cancelled = NeighborFeedback(key: key, phase: .cancelled)
        var feedback: [NeighborFeedback?] = []
        client.onFeedback = { feedback.append($0) }
        client.input(down: [key], held: [key], entries: entries, screen: .unlocked, time: HIDReport.now)
        #expect(feedback.compactMap { $0 }.isEmpty)
        try await waitUntil { feedback.contains(warning) }
        #expect(client.hasPress && host.first.controls.isEmpty)

        switch end {
        case .timeout:
            try await waitUntil { feedback.contains(cancelled) }
            #expect(feedback.compactMap { $0 } == [warning, cancelled])
        case .cancelled:
            client.cancelInput()
        case .externalChange:
            if action == .record {
                host.first.recording = false
                host.first.emit(.recording(active: false, paused: false))
                try await waitUntil { client.state.recording == .idle }
            } else {
                let revision = client.state.bufferRevision
                host.first.emit(.buffer(false))
                host.first.emit(.buffer(true))
                try await waitUntil { client.state.bufferRevision != revision && client.state.buffer == true }
            }
        }
        if end != .timeout {
            try await waitUntil { feedback.last == .some(nil) }
            #expect(feedback.compactMap { $0 } == [warning])
        }
        #expect(!client.hasPress)
        client.input(down: [], held: [], entries: entries, screen: .unlocked, time: HIDReport.now)
        #expect(!client.state.recordBusy && !client.state.bufferBusy && host.first.controls.isEmpty)
        #expect(!feedback.contains(NeighborFeedback(key: key, phase: .stopRequested)))
    }
}

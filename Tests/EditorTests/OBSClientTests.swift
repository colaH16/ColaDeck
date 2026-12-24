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

    func remove() {
        removals += 1
        login = nil
    }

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
    var deferRecordStatus = false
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
            if request == .stopRecord && failStopSend { throw OBSFailure.offline }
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
        if request == .recordStatus && deferRecordStatus {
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

    private func input(_ client: OBSClient, key: Int? = nil, screen: ConsoleSession = .unlocked) {
        let actions: [OBSAction] = [.record, .saveReplay, .buffer]
        let entries: [Entry?] = actions.map { action in
            var entry = Entry(tile: Tile(title: "OBS", symbol: "video", colorIndex: 0), visible: true)
            entry.obs = action
            return entry
        }
        let keys = Set([key].compactMap { $0 })
        client.input(down: keys, held: keys, entries: entries, screen: screen, time: HIDReport.now)
    }

    private func waitForOutputs(_ client: OBSClient) async throws {
        try await waitUntil {
            client.ready && client.state.recording != nil && client.state.buffer != nil
        }
    }

    @Test func directConnectionRecoversWithFreshStateAndRequiresRelease() async throws {
        let host = ClientTestHost()
        host.second.recording = false
        host.second.buffer = false
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        input(client)
        input(client, key: 0)
        host.first.close()
        try await waitUntil {
            host.attempts == 2 && client.ready && client.state.recording == .idle && client.state.buffer == false
        }
        input(client, key: 2)
        #expect(!client.state.bufferBusy)
        // The old release must not split, stop or start the newly observed output.
        input(client)
        input(client, key: 2)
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

    @Test func sentRequestIsNotReplayedOnRecovery() async throws {
        let host = ClientTestHost()
        host.first.disconnectOnControl = true
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        input(client)
        input(client, key: 1)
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

    @Test func queuedPressCannotReverseAnExternalChange() async throws {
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
        var key = Entry(tile: Tile(title: "OBS", symbol: "video", colorIndex: 0))
        key.obs = .buffer
        client.input(down: [0], held: [0], entries: [key], screen: .unlocked, time: timestamp)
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

    enum Interruption: CaseIterable, Sendable { case none, locked, usb, sendFailure }

    @Test(arguments: Interruption.allCases)
    func recheckBeforeStopHonorsLateCancellation(_ interruption: Interruption) async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        input(client)
        host.first.deferRecordStatus = true
        let warning = NeighborFeedback(key: 0, phase: .warning)
        let stop = NeighborFeedback(key: 0, phase: .stopRequested)
        var feedback: [NeighborFeedback] = []
        client.onFeedback = { if let event = $0 { feedback.append(event) } }
        input(client, key: 0)
        try await waitUntil { feedback.contains(warning) }
        #expect(feedback == [warning])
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
        host.first.emit(.buffer(false))
        try await waitUntil {
            ((interruption == .locked || interruption == .sendFailure) && host.first.closed) ||
            (client.state.buffer == false && !client.state.recordBusy)
        }
        if interruption == .none {
            #expect(host.first.controls == [.stopRecord])
            #expect(client.state.recording == .idle)
            #expect(feedback == [warning, stop])
        } else {
            #expect(host.first.controls.isEmpty)
            #expect(host.first.recording)
            #expect(!feedback.contains(stop))
            if interruption == .sendFailure { #expect(host.first.closed) }
        }
    }

    // Deliver one continuous hold without yielding to the wall-clock timer.
    @Test func heldReportsUseTheExistingFeedbackBoundaries() async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        var entry = Entry(tile: Tile(title: "OBS", symbol: "video", colorIndex: 0))
        entry.obs = .record
        var feedback: [NeighborFeedback] = []
        client.onFeedback = { if let event = $0 { feedback.append(event) } }
        let start = HIDReport.now
        func held(_ time: TimeInterval) {
            client.input(down: time == start ? [0] : [], held: [0], entries: [entry],
                         screen: .unlocked, time: time)
        }
        held(start)
        held((start + 1.5).nextDown)
        #expect(feedback.isEmpty)
        held(start + 1.5)
        let warning = NeighborFeedback(key: 0, phase: .warning)
        #expect(feedback == [warning])
        held((start + 4).nextDown)
        #expect(feedback == [warning] && client.hasPress)
        held(start + 4)
        #expect(feedback == [warning, NeighborFeedback(key: 0, phase: .cancelled)])
        #expect(!client.hasPress && !client.state.recordBusy && host.first.controls.isEmpty)
    }

    enum HoldEnd: CaseIterable, Sendable { case timeout, cancelled, externalChange }

    @Test(arguments: HoldEnd.allCases)
    func recordingFeedbackTracksTheHeldKeyAndClearsOnInterruption(_ end: HoldEnd) async throws {
        let host = ClientTestHost()
        let client = host.client()
        defer { client.disconnect() }
        connect(client)
        try await waitForOutputs(client)
        input(client)

        let key = 7
        var entry = Entry(tile: Tile(title: "OBS", symbol: "video", colorIndex: 0))
        entry.obs = .record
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
            host.first.recording = false
            host.first.emit(.recording(active: false, paused: false))
            try await waitUntil { client.state.recording == .idle }
        }
        if end != .timeout {
            try await waitUntil { feedback.last == .some(nil) }
            #expect(feedback.compactMap { $0 } == [warning])
        }
        #expect(!client.hasPress)
        client.input(down: [], held: [], entries: entries, screen: .unlocked, time: HIDReport.now)
        #expect(!client.state.recordBusy && host.first.controls.isEmpty)
        #expect(!feedback.contains(NeighborFeedback(key: key, phase: .stopRequested)))
    }
}

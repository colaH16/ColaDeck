import Combine
import DeckCore
import Foundation
import os

extension OBSRequest {
    init(_ command: MultiOutput) {
        switch command {
        case .startRecord: self = .startRecord
        case .splitRecord: self = .split
        case .stopRecord: self = .stopRecord
        case .startBuffer: self = .startBuffer
        case .saveBuffer: self = .saveReplay
        case .stopBuffer: self = .stopBuffer
        }
    }
}

/// Owns one authenticated connection. No user action is queued across connections.
@MainActor
final class OBSClient: ObservableObject {
    @Published private(set) var status = "연결 안 됨"
    @Published private(set) var active = false
    @Published private(set) var vaultBusy = false
    @Published private(set) var vaultNotice = ""
    private(set) var state = OBSState()
    private var keys = OBSKeys()
    var ready: Bool { state.ready }
    var hasPress: Bool { keys.hasPress }
    var onFeedback: ((NeighborFeedback?) -> Void)?
    /// Asks the USB worker whether the press of this key at this time is still held, and calls back
    /// only if it is. Without it, the timer decides alone.
    var confirmHold: ((Int, TimeInterval, @escaping @MainActor () -> Void) -> Void)?
    /// Limits only the label under a cancelled key. The owner of `onFeedback` keeps its own overlay,
    /// which this expiry never clears.
    static let hintDuration: TimeInterval = 0.45
    private var pendingStops: [OBSRequest: Int] = [:]

    /// The key that asked for a command and the HID time at which it went down.
    private struct Origin {
        let key: Int
        let started: TimeInterval
    }
    /// Presses whose command still waits for its status check. An output has one action at a time.
    private var origins: [OBSRequest: Origin] = [:]
    /// The deck whose key asked for the pending command of an output. Two decks can wait at the same time.
    private var pendingSources: [OBSAction: DeckSource] = [:]
    /// The deck of the current press, or of the last one, which any hint left belongs to.
    private var inputSource: DeckSource?
    /// Called once per press after its command was written to the socket, never for a status read.
    /// Two outputs may report out of order, so compare the time with the current press.
    var onRequestSent: ((Int, TimeInterval) -> Void)?
    var onDisplayChange: (() -> Void)?

    /// A list command that waits for its result.
    private struct ListCommand {
        /// Whether it may still be sent.
        let isValid: @MainActor () -> Bool
        var isSent = false
        /// What was known when the connection ended after the command had been sent.
        var interrupted: MultiResult?
    }
    /// The running list commands by their ticket.
    private var lists: [UUID: ListCommand] = [:]
    /// Limits a list command as a whole, including the wait for a busy output. The state has shorter
    /// limits for each response.
    static let listLimit: TimeInterval = 30

    private let wireFactory: () -> any OBSWire
    private let vault: any OBSCredentialStore
    private let session: () -> ConsoleSession
    private let retryDelay: Duration
    private var connection: (any OBSWire)?
    private var loop: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var hold: Task<Void, Never>?
    private var noticeTimer: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var sleeping = false
    private var physicalDown = false
    private var waitForRelease = false
    private var showBadges = false
    private var displayScheduled = false
    private var latestRecordChange: TimeInterval = 0
    private var latestBufferChange: TimeInterval = 0
    private let clock: @MainActor () -> TimeInterval
    /// Waits before the next step of a hold.
    private let pause: @MainActor (TimeInterval) async throws -> Void
    private var now: TimeInterval { clock() }
    private var unlocked: Bool { !sleeping && session() == .unlocked }

    init(wireFactory: @escaping () -> any OBSWire = { OBSWebSocket() },
         vault: any OBSCredentialStore = OBSVault(),
         session: @escaping () -> ConsoleSession = ConsoleSession.current,
         retryDelay: Duration = .seconds(2),
         clock: @escaping @MainActor () -> TimeInterval = { HIDReport.now },
         pause: @escaping @MainActor (TimeInterval) async throws -> Void = {
             try await Task.sleep(for: .seconds($0))
         }) {
        self.clock = clock
        self.pause = pause
        self.wireFactory = wireFactory
        self.vault = vault
        self.session = session
        self.retryDelay = retryDelay
    }

    /// Do not invalidate the USB frame in the middle of dispatching a report to other services.
    private func scheduleDisplay() {
        guard !displayScheduled else { return }
        displayScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            displayScheduled = false
            // Hints and badges change without any published property.
            objectWillChange.send()
            onDisplayChange?()
        }
    }

    func connect(port: UInt16, password: String, remember: Bool) {
        guard !active, !vaultBusy, unlocked, port > 0, !password.isEmpty else { return }
        begin(OBSLogin(port: port, password: password), remember: remember)
    }

    func restore() {
        guard !active, !vaultBusy else { return }
        begin(nil, remember: false)
    }

    /// Only a confirmed deletion ends the connection and calls `onDeleted`.
    func forget(onDeleted: @escaping @MainActor () -> Void = {}) {
        guard !vaultBusy, unlocked else { return }
        vaultBusy = true
        Task {
            defer { vaultBusy = false }
            do { try await vault.remove() } catch {
                vaultNotice = "저장된 로그인을 삭제하지 못했습니다. 연결과 시작 설정은 그대로입니다."
                return
            }
            disconnect()
            onDeleted()
            vaultNotice = "저장된 로그인을 삭제하고 연결을 끊었습니다."
        }
    }

    private func begin(_ credentials: OBSLogin?, remember: Bool) {
        generation &+= 1
        let token = generation
        active = true
        vaultNotice = ""
        status = "연결 준비 중"
        loop = Task {
            do {
                try await waitForUnlock()
                let login: OBSLogin
                if let credentials { login = credentials }
                else {
                    // A deletion that is already running ends this attempt if it succeeds.
                    while vaultBusy { try await Task.sleep(for: .milliseconds(20)) }
                    try Task.checkCancellation()
                    vaultBusy = true
                    defer { vaultBusy = false }
                    login = try await vault.read()
                }
                guard generation == token else { return }
                await run(login, remember: remember, token: token)
            } catch where token == generation {
                active = false
                status = "키체인 로그인을 확인하세요."
                vaultNotice = (error as? OBSVaultError)?.errorDescription ?? "저장된 로그인을 읽지 못했습니다."
            } catch {}
        }
    }

    private func waitForUnlock() async throws {
        while !unlocked {
            if status != "잠금 해제 대기" { status = "잠금 해제 대기" }
            try await Task.sleep(for: .seconds(1))
        }
        try Task.checkCancellation()
    }

    private func run(_ login: OBSLogin, remember: Bool, token: UInt64) async {
        var saveAfterAuth = remember
        while token == generation, !Task.isCancelled {
            do {
                try await waitForUnlock()
                let wire = wireFactory()
                if let webSocket = wire as? OBSWebSocket {
                    webSocket.mayAuthenticate = { [weak self] in self?.unlocked == true }
                }
                connection = wire
                status = "OBS 연결 중"
                try await wire.open(port: login.port, password: login.password)
                guard connection === wire, token == generation else { throw OBSFailure.offline }
                guard unlocked else { throw OBSFailure.offline }
                if saveAfterAuth {
                    saveAfterAuth = false
                    saveLogin(login, token: token)
                }
                startTimer(wire)
                try await send(state.start(now: now), through: wire)
                while !Task.isCancelled {
                    let message = try await wire.receive()
                    guard connection === wire, token == generation else { throw OBSFailure.offline }
                    let previous = state
                    if (state.recordBusy || state.bufferBusy) && !unlocked { cancelInput() }
                    let requests = try state.receive(message, now: now)
                    refresh(previous)
                    try await send(requests, through: wire)
                }
            } catch {
                guard token == generation else { return }
                closeConnection()
                switch error as? OBSFailure {
                case .authentication: status = "인증 실패 · 포트와 비밀번호를 확인하세요."
                case .insecure: status = "OBS 서버 인증을 켜고 다시 연결하세요."
                case .malformed: status = "OBS WebSocket 5.x 응답을 확인하세요."
                case .rejected(let code) where code != 207: status = "OBS 요청 거부 (코드 \(code))"
                default:
                    status = "OBS와 연결 안 됨 · 서버와 포트를 확인하세요. 재연결 대기 중"
                    scheduleDisplay()
                    do { try await Task.sleep(for: retryDelay) } catch { return }
                    continue
                }
                active = false
                scheduleDisplay()
                return
            }
        }
    }

    /// Waits for a running deletion, whose success ends this connection, so it cannot write the login
    /// back. A failed deletion does not lose the save.
    private func saveLogin(_ login: OBSLogin, token: UInt64) {
        let afterDeletion = vaultBusy
        if !afterDeletion { vaultBusy = true }
        Task {
            if afterDeletion {
                while vaultBusy, token == generation {
                    do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                }
                guard token == generation else { return }
                vaultBusy = true
            }
            defer { vaultBusy = false }
            // The result must not hide that the deletion failed.
            let prefix = afterDeletion ? "이전 로그인을 삭제하지 못했습니다. 새 로그인은 " : ""
            guard unlocked, active else { vaultNotice = prefix + "저장하지 않았습니다."; return }
            do {
                try await vault.save(login)
                vaultNotice = prefix + "키체인에 저장했습니다."
            } catch { vaultNotice = prefix + "키체인에 저장하지 못했습니다." }
        }
    }

    private func startTimer(_ wire: any OBSWire) {
        timer = Task {
            while !Task.isCancelled, connection === wire {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                    guard connection === wire else { return }
                    let previous = state
                    let requests = try state.tick(now: now)
                    refresh(previous)
                    try await send(requests, through: wire)
                } catch {
                    if !Task.isCancelled, connection === wire { wire.close() }
                    return
                }
            }
        }
    }

    private func send(_ requests: [(OBSRequest, String)], through wire: any OBSWire) async throws {
        for (request, id) in requests {
            guard connection === wire, !Task.isCancelled else { throw OBSFailure.offline }
            switch request {
            case .version, .recordStatus, .bufferStatus: break
            default:
                // The last check before the write. Nothing suspends between them.
                let ticket = state.listTicket(for: request)
                if let ticket, !unlocked || lists[ticket]?.isValid() != true {
                    let previous = state
                    state.refuseList(ticket)
                    refresh(previous, duringInput: true)
                    continue
                }
                guard unlocked else { throw OBSFailure.offline }
                // Set before the write, because even a failed one may have reached OBS.
                if let ticket { lists[ticket]?.isSent = true }
            }
            let stopKey = pendingStops[request]
            // Taken before the wait, so a later press cannot be mistaken for this one.
            let origin = origins.removeValue(forKey: request)
            try await wire.send(request, id: id)
            if let stopKey, pendingStops[request] == stopKey, connection === wire, unlocked {
                pendingStops[request] = nil
                // A delayed recheck must not replace the other output's live warning.
                if keys.indication != .warning && keys.indication != .cancelled {
                    onFeedback?(NeighborFeedback(key: stopKey, phase: .stopRequested))
                }
            }
            if let origin, connection === wire, unlocked { onRequestSent?(origin.key, origin.started) }
        }
    }

    func disconnect() {
        generation &+= 1
        loop?.cancel()
        loop = nil
        closeConnection()
        active = false
        status = "연결 안 됨"
        scheduleDisplay()
    }

    func sleep(_ suspended: Bool) {
        sleeping = suspended
        if suspended {
            closeConnection()
            scheduleDisplay()
        }
    }

    private func closeConnection() {
        interruptLists()
        timer?.cancel()
        timer = nil
        noticeTimer?.cancel()
        showBadges = false
        cancelInput()
        connection?.close()
        connection = nil
        waitForRelease = physicalDown
        state.stop(now: now)
    }

    // A new worker frame suppresses keys already held through a transition.
    func resetFrame() {
        physicalDown = false
        waitForRelease = false
        cancelInput()
    }

    /// Like `resetFrame`, but only for this deck. A key held on another one keeps its press.
    func resetFrame(from source: DeckSource) {
        if !hasPress || inputSource == source {
            physicalDown = false
            waitForRelease = false
        }
        cancelInput(from: source)
    }

    func cancelInput() { cancel(record: true, buffer: true, press: true) }

    /// Like `cancelInput`, but only for what this deck has started.
    func cancelInput(from source: DeckSource) {
        let isIdle = !hasPress && !state.recordBusy && !state.bufferBusy
        cancel(record: pendingSources[.record] == source, buffer: pendingSources[.buffer] == source,
               press: isIdle || inputSource == nil || inputSource == source)
    }

    private func cancel(record: Bool, buffer: Bool, press: Bool) {
        let pending = (record && state.recordBusy) || (buffer && state.bufferBusy)
            || (press && (keys.hasPress || keys.hint != nil))
        if record { forgetPending(.record) }
        if buffer { forgetPending(.buffer) }
        if press {
            hold?.cancel()
            hold = nil
            keys.cancel()
            onFeedback?(nil)
        }
        state.cancelPendingActions(record: record, buffer: buffer)
        if pending { scheduleDisplay() }
    }

    private static func requests(of output: OBSAction) -> [OBSRequest] {
        switch output {
        case .launch: []
        case .record: [.startRecord, .stopRecord, .split]
        case .buffer: [.startBuffer, .stopBuffer, .saveReplay]
        }
    }

    /// Drops what is known about the key behind the command of this output.
    private func forgetPending(_ output: OBSAction) {
        pendingSources[output] = nil
        for request in Self.requests(of: output) {
            pendingStops[request] = nil
            origins[request] = nil
        }
    }

    /// `commonTiming` and `settings` belong to the board and apply to a press that starts here.
    /// While a press is held, only reports of its own deck may arrive here.
    func input(down: Set<Int>, held: Set<Int>, entries: [Entry?], screen: ConsoleSession, time: TimeInterval,
               wasClear: Bool = false, commonTiming: Bool = false,
               settings: LongPressSettings = LongPressSettings(), from source: DeckSource = .mk2) {
        physicalDown = !held.isEmpty
        // A key-up may have arrived during a frame repaint and been consumed by the worker.
        if !physicalDown || wasClear { waitForRelease = false }
        guard screen == .unlocked, ready, let wire = connection, !waitForRelease, unlocked else {
            waitForRelease = physicalDown
            // The frame of one deck can lag behind the console, which says nothing about the others.
            if ready, unlocked { cancelInput(from: source) } else { cancelInput() }
            return
        }
        // The HID event may already have been queued when an external output changed.
        if !hasPress, let index = down.first, entries.indices.contains(index),
           let action = entries[index]?.integratedOBS,
           time < latestChange(of: action) { return }
        let origin = pressOrigin
        let wasHeld = hasPress
        let previousHint = keys.hint
        let request = keys.input(down: down, held: held, entries: entries, state: state,
                                 commonTiming: commonTiming, settings: settings, now: time)
        if !wasHeld, let timing = keys.pressTiming {
            inputSource = source
            scheduleHold(time, timing: timing, through: wire)
        }
        if let origin, previousHint != keys.hint || !hasPress {
            updateFeedback(origin.key)
        }
        if wasHeld && !hasPress { hold?.cancel(); hold = nil; expireHint() }
        if let request { perform(request, origin: origin, through: wire) }
        if previousHint != keys.hint || (wasHeld && !hasPress) { scheduleDisplay() }
    }

    private var pressOrigin: Origin? {
        guard let key = keys.pressedKey, let started = keys.pressStarted else { return nil }
        return Origin(key: key, started: started)
    }

    private func perform(_ request: OBSRequest, origin: Origin?, through wire: any OBSWire) {
        let previous = state
        let queries = state.perform(request, now: now)
        // Without a query the request was refused here and nothing will be sent.
        if !queries.isEmpty {
            // The deck may lose `inputSource` to another one before the status check ends.
            pendingSources[Self.requests(of: .record).contains(request) ? .record : .buffer] = inputSource
            origins[request] = origin
            if request == .stopRecord || request == .stopBuffer { pendingStops[request] = origin?.key }
        }
        refresh(previous, duringInput: true)
        read(queries, through: wire)
    }

    /// Only a read may be scheduled here. The matching response decides whether to write.
    private func read(_ queries: [(OBSRequest, String)], through wire: any OBSWire) {
        Task {
            do { try await send(queries, through: wire) }
            catch { if connection === wire { wire.close() } }
        }
    }

    // MARK: Multi actions

    /// An authenticated connection has reported both outputs, and the console is unlocked.
    var multiReady: Bool { connection != nil && ready && unlocked }

    /// Runs one explicit command and waits until OBS has confirmed its result. A state that already
    /// holds counts as done. Nothing is sent once `isValid` is false or the task is cancelled, and
    /// nothing is ever sent twice.
    func multiOutput(_ command: MultiOutput, isValid: @escaping @MainActor () -> Bool) async -> MultiResult {
        // Set at once by a cancellation, which the main actor may notice only after the next message.
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await runList(OBSRequest(command)) { cancelled.withLock { $0 } ? false : isValid() }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private func runList(_ request: OBSRequest, isValid: @escaping @MainActor () -> Bool) async -> MultiResult {
        let stopped = MultiResult.blocked("실행 조건이 바뀌어 OBS 동작을 중단했습니다.")
        guard isValid(), unlocked else { return stopped }
        guard multiReady, let wire = connection else { return .blocked("OBS가 연결되어 있지 않습니다.") }
        let ticket = UUID()
        let limit = now + Self.listLimit
        defer { endList(ticket) }
        while true {
            // The loss itself may have ended the permission, so `interruptLists` checked it just before.
            if !Task.isCancelled, let result = lists[ticket]?.interrupted { return result }
            guard isValid(), unlocked else {
                if lists[ticket]?.isSent == true {
                    return .blocked("OBS 요청은 이미 보냈습니다. 다시 누르기 전에 결과를 확인하세요.")
                }
                return stopped
            }
            if let result = state.listResult(ticket) { return result }
            guard connection === wire else { return .blocked("OBS 연결이 끊겨 중단했습니다.") }
            guard now < limit else { return .unknown("OBS 응답을 제시간에 확인하지 못했습니다.") }
            if lists[ticket] == nil, state.acceptsList(request) {
                lists[ticket] = ListCommand(isValid: isValid)
                let previous = state
                let queries = state.performList(request, ticket: ticket, now: now)
                refresh(previous, duringInput: true)
                if !queries.isEmpty { read(queries, through: wire) }
                continue
            }
            // A cancelled sleep returns at once, and then `isValid` is false.
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Runs before the connection ends, while a permission that depends on it still holds. Commands that
    /// were not sent or are no longer wanted are left to `runList`, which reports them as blocked.
    private func interruptLists() {
        for (ticket, list) in lists where list.isSent && session() == .unlocked && list.isValid() {
            lists[ticket]?.interrupted = state.listResult(ticket) ?? .unknown("결과 확인 전에 OBS 연결이 끊겼습니다.")
        }
    }

    private func endList(_ ticket: UUID) {
        lists[ticket] = nil
        let previous = state
        state.abandonList(ticket)
        refresh(previous, duringInput: true)
    }

    // MARK: Custom keys

    private func latestChange(of action: OBSAction) -> TimeInterval {
        action == .record ? latestRecordChange : latestBufferChange
    }

    /// What a key pressed at `time` may control. Taken at key-down and required by `runShort`.
    /// `screen` is the session of the pressed frame. It can lag behind the console after an unlock,
    /// so both must be unlocked.
    func targets(at time: TimeInterval, screen: ConsoleSession) -> OBSKeys.Targets {
        guard screen == .unlocked, connection != nil, unlocked else { return OBSKeys.Targets() }
        func target(_ action: OBSAction) -> OBSKeys.Target? {
            guard ready, time >= latestChange(of: action) else { return nil }
            return OBSKeys.target(of: action, in: OBSKeys.Snapshot(state))
        }
        return OBSKeys.Targets(record: target(.record), buffer: target(.buffer))
    }

    /// Runs only the short command, and only if the output has not changed since key-down.
    /// True means accepted for the status check. `onRequestSent` reports the actual send, and only
    /// if both `key` and its key-down time `started` are given.
    /// Refused unless both the frame's session `screen` and the console are unlocked.
    @discardableResult
    func runShort(_ action: OBSAction, expecting target: OBSKeys.Target, screen: ConsoleSession,
                  key: Int? = nil, started: TimeInterval? = nil, from source: DeckSource = .mk2) -> Bool {
        guard screen == .unlocked, ready, unlocked, !hasPress, let wire = connection,
              OBSKeys.target(of: action, in: OBSKeys.Snapshot(state)) == target else { return false }
        inputSource = source
        guard let request = target.output.shortRequest else {
            keys.showPaused()
            scheduleDisplay()
            return false
        }
        var origin: Origin?
        if let key, let started { origin = Origin(key: key, started: started) }
        perform(request, origin: origin, through: wire)
        return true
    }

    private func updateFeedback(_ origin: Int) {
        switch keys.expiredOnRelease ? .cancelled : keys.indication {
        case .warning: onFeedback?(NeighborFeedback(key: origin, phase: .warning))
        case .cancelled: onFeedback?(NeighborFeedback(key: origin, phase: .cancelled))
        default: onFeedback?(nil)
        }
    }

    private func scheduleHold(_ time: TimeInterval, timing: PressTiming, through wire: any OBSWire) {
        hold?.cancel()
        hold = Task { [self] in
            for delay in timing.steps {
                let due = time + delay
                // A sleep can end slightly early on the HID clock.
                while now < due {
                    do { try await pause(due - now) } catch { return }
                }
                // Every path that ends the press also cancels this task.
                guard !Task.isCancelled, let origin = keys.pressedKey else { return }
                if timing.actsWhileHeld, let confirmHold {
                    guard now - due < PressTiming.maxTimerDelay else { return }
                    // Without an answer the press stays, and its release decides.
                    confirmHold(origin, time) { [weak self] in
                        guard let self, self.keys.pressedKey == origin, self.keys.pressStarted == time else { return }
                        self.advanceHold(origin, due: due, timing: timing, through: wire)
                        self.scheduleDisplay()
                    }
                    return
                }
                advanceHold(origin, due: due, timing: timing, through: wire)
                scheduleDisplay()
            }
        }
    }

    /// The key-up that clears the hint can be lost while the worker paints a new frame.
    private func expireHint() {
        guard keys.hasLeftoverHint else { return }
        // A new press or any cancellation also cancels this task.
        hold = Task {
            do { try await pause(Self.hintDuration) } catch { return }
            guard !Task.isCancelled, keys.hasLeftoverHint else { return }
            keys.clearLeftoverHint()
            scheduleDisplay()
        }
    }

    private func advanceHold(_ origin: Int, due: TimeInterval, timing: PressTiming, through wire: any OBSWire) {
        guard unlocked, connection === wire else {
            cancelInput()
            return
        }
        if timing.actsWhileHeld && now - due >= PressTiming.maxTimerDelay { return }
        let previous = keys.indication
        let press = pressOrigin
        let request = keys.elapsed(now: now, snapshot: OBSKeys.Snapshot(state))
        if previous != keys.indication { updateFeedback(origin) }
        if let request { perform(request, origin: press, through: wire) }
        expireHint()
    }

    private func refresh(_ previous: OBSState, duringInput: Bool = false) {
        if !previous.ready && ready {
            status = "OBS 연결됨"
            latestRecordChange = now
            latestBufferChange = now
        }
        let recordChanged = previous.recordRevision != state.recordRevision
        let bufferChanged = previous.bufferRevision != state.bufferRevision
        if recordChanged { latestRecordChange = now }
        if bufferChanged { latestBufferChange = now }
        if let action = keys.feedbackAction, action == .record ? recordChanged : bufferChanged {
            hold?.cancel()
            if keys.hasPress { onFeedback?(nil) }
            keys.cancel()
        }
        if !state.recordBusy { forgetPending(.record) }
        if !state.bufferBusy { forgetPending(.buffer) }
        let badgeChanged = previous.recordBadge != state.recordBadge || previous.bufferBadge != state.bufferBadge
        guard badgeChanged || previous.ready != ready || recordChanged || bufferChanged ||
              previous.recordNotice != state.recordNotice ||
              previous.bufferNotice != state.bufferNotice || previous.recordBusy != state.recordBusy ||
              previous.bufferBusy != state.bufferBusy else { return }
        if badgeChanged {
            noticeTimer?.cancel()
            showBadges = true
            noticeTimer = Task {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                showBadges = false
                scheduleDisplay()
            }
        }
        objectWillChange.send()
        // External events must invalidate the old revision before yielding to another HID report.
        if duringInput { scheduleDisplay() } else { onDisplayChange?() }
    }

    func face(_ tile: Tile, action: OBSAction, locked: Bool) -> (Tile, String?) {
        guard !locked, let face = serviceFace(of: action) else { return (tile, nil) }
        let drawn = face.automatic(on: tile)
        return (drawn.tile, drawn.state)
    }

    /// The badges that confirm a request. All others are warnings.
    private static let confirmations: Set<String> = ["저장 감지", "분할 감지"]

    /// The state of an output, or nil for a launch key. Hints tell what a held key is about to do, so
    /// a key that only shows the output leaves them out. The caller checks what may be shown while locked.
    func serviceFace(of action: OBSAction, withHints: Bool = true) -> ServiceFace? {
        guard action != .launch else { return nil }
        guard ready else {
            return ServiceFace(active ? "연결 중" : "미연결", priority: .offline, look: .warning, automatic: .unchanged)
        }
        let record = action == .record
        let live = record ? ServiceFace.recording(state.recording) : .replay(state.buffer)
        if withHints, keys.feedbackAction == action, let hint = keys.hint {
            var face = live.replacing(hint, priority: .hold)
            if keys.indication == .warning {
                face.instruction = "유지 시 취소"
                face.look.colorIndex = 4
                face.automaticLook.colorIndex = 4
            }
            return face
        }
        if record ? state.recordBusy : state.bufferBusy { return live.replacing("확인 중", priority: .progress) }
        let badge = record ? state.recordBadge : state.bufferBadge
        if !badge.isEmpty && (showBadges || badge == "미지원") {
            // Keep the state that determines the next press visible underneath temporary feedback.
            return live.replacing(badge, priority: Self.confirmations.contains(badge) ? .progress : .failed,
                                  withHeading: true)
        }
        return live
    }
}

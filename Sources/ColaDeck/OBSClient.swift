import Combine
import DeckCore
import Foundation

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
    private var pendingStops: [OBSRequest: Int] = [:]
    var onDisplayChange: (() -> Void)?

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
    private var now: TimeInterval { HIDReport.now }
    private var unlocked: Bool { !sleeping && session() == .unlocked }

    init(wireFactory: @escaping () -> any OBSWire = { OBSWebSocket() },
         vault: any OBSCredentialStore = OBSVault(),
         session: @escaping () -> ConsoleSession = ConsoleSession.current,
         retryDelay: Duration = .seconds(2)) {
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

    func forget() {
        guard !active, !vaultBusy, unlocked else { return }
        vaultBusy = true
        Task {
            defer { vaultBusy = false }
            do {
                try await vault.remove()
                vaultNotice = "저장된 로그인을 삭제했습니다."
            } catch { vaultNotice = "저장된 로그인을 삭제하지 못했습니다." }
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
                    saveLogin(login)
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

    private func saveLogin(_ login: OBSLogin) {
        vaultBusy = true
        Task {
            defer { vaultBusy = false }
            guard unlocked, active else { vaultNotice = "저장하지 않았습니다."; return }
            do {
                try await vault.save(login)
                vaultNotice = "키체인에 저장했습니다."
            } catch { vaultNotice = "키체인에 저장하지 못했습니다." }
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
                guard unlocked else { throw OBSFailure.offline }
            }
            let stopKey = pendingStops[request]
            try await wire.send(request, id: id)
            if let stopKey, pendingStops[request] == stopKey, connection === wire, unlocked {
                pendingStops[request] = nil
                // A delayed recheck must not replace the other output's live warning.
                if keys.indication != .warning && keys.indication != .cancelled {
                    onFeedback?(NeighborFeedback(key: stopKey, phase: .stopRequested))
                }
            }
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

    func cancelInput() {
        let pending = state.recordBusy || state.bufferBusy || keys.hasPress || keys.hint != nil
        hold?.cancel()
        hold = nil
        pendingStops.removeAll()
        keys.cancel()
        onFeedback?(nil)
        state.cancelPendingActions()
        if pending { scheduleDisplay() }
    }

    func input(down: Set<Int>, held: Set<Int>, entries: [Entry?], screen: ConsoleSession, time: TimeInterval,
               wasClear: Bool = false) {
        physicalDown = !held.isEmpty
        // A key-up may have arrived during a frame repaint and been consumed by the worker.
        if !physicalDown || wasClear { waitForRelease = false }
        guard screen == .unlocked, ready, let wire = connection, !waitForRelease, unlocked else {
            waitForRelease = physicalDown
            cancelInput()
            return
        }
        // The HID event may already have been queued when an external output changed.
        if !hasPress, let index = down.first, entries.indices.contains(index),
           let action = entries[index]?.integratedOBS,
           time < latestChange(of: action) { return }
        let origin = keys.pressedKey
        let wasHeld = hasPress
        let previousHint = keys.hint
        let request = keys.input(down: down, held: held, entries: entries, state: state, now: time)
        if !wasHeld && hasPress { scheduleHold(time) }
        if let origin, previousHint != keys.hint || !hasPress {
            updateFeedback(origin)
        }
        if wasHeld && !hasPress { hold?.cancel(); hold = nil }
        if let request { perform(request, origin: origin, through: wire) }
        if previousHint != keys.hint || (wasHeld && !hasPress) { scheduleDisplay() }
    }

    private func perform(_ request: OBSRequest, origin: Int?, through wire: any OBSWire) {
        let previous = state
        let queries = state.perform(request, now: now)
        if (request == .stopRecord || request == .stopBuffer) && !queries.isEmpty {
            pendingStops[request] = origin
        }
        refresh(previous, duringInput: true)
        // Only a read may be scheduled here. The matching response decides whether to write.
        Task {
            do { try await send(queries, through: wire) }
            catch { if connection === wire { wire.close() } }
        }
    }

    // MARK: Custom keys

    private func latestChange(of action: OBSAction) -> TimeInterval {
        action == .record ? latestRecordChange : latestBufferChange
    }

    func use(_ timing: PressTiming) {
        guard keys.timing != timing else { return }
        cancelInput()
        keys.timing = timing
    }

    /// What a key pressed at `time` may control. Taken at key-down and required by `runShort`.
    func targets(at time: TimeInterval) -> OBSKeys.Targets {
        guard connection != nil, unlocked else { return OBSKeys.Targets() }
        func target(_ action: OBSAction) -> OBSKeys.Target? {
            guard ready, time >= latestChange(of: action) else { return nil }
            return OBSKeys.target(of: action, in: OBSKeys.Snapshot(state))
        }
        return OBSKeys.Targets(record: target(.record), buffer: target(.buffer))
    }

    /// Runs only the short command, and only if the output has not changed since key-down.
    @discardableResult
    func runShort(_ action: OBSAction, expecting target: OBSKeys.Target) -> Bool {
        guard ready, unlocked, !hasPress, let wire = connection,
              OBSKeys.target(of: action, in: OBSKeys.Snapshot(state)) == target else { return false }
        guard let request = target.output.shortRequest else {
            keys.showPaused()
            scheduleDisplay()
            return false
        }
        perform(request, origin: nil, through: wire)
        return true
    }

    private func updateFeedback(_ origin: Int) {
        switch keys.expiredOnRelease ? .cancelled : keys.indication {
        case .warning: onFeedback?(NeighborFeedback(key: origin, phase: .warning))
        case .cancelled: onFeedback?(NeighborFeedback(key: origin, phase: .cancelled))
        default: onFeedback?(nil)
        }
    }

    private func scheduleHold(_ time: TimeInterval) {
        hold?.cancel()
        hold = Task {
            for delay in [keys.timing.long, keys.timing.cancel] {
                do { try await Task.sleep(for: .seconds(max(0, time + delay - now))) }
                catch { return }
                guard !Task.isCancelled, keys.hasPress else { return }
                if unlocked, let origin = keys.pressedKey {
                    let previous = keys.indication
                    keys.elapsed(now: now)
                    if previous != keys.indication { updateFeedback(origin) }
                } else { cancelInput() }
                scheduleDisplay()
            }
        }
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
        if !state.recordBusy { pendingStops[.stopRecord] = nil }
        if !state.bufferBusy { pendingStops[.stopBuffer] = nil }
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
        guard !locked, action != .launch else { return (tile, nil) }
        guard ready else { return (tile, active ? "연결 중" : "미연결") }
        var face = tile
        let record = action == .record
        let badge = record ? state.recordBadge : state.bufferBadge
        if keys.feedbackAction == action, let hint = keys.hint {
            if keys.indication == .warning { face.title = "유지 시 취소"; face.colorIndex = 4 }
            return (face, hint)
        }
        if record ? state.recordBusy : state.bufferBusy { return (face, "확인 중") }
        if !badge.isEmpty && (showBadges || badge == "미지원") {
            // Keep the state that determines the next press visible underneath temporary feedback.
            if record {
                switch state.recording {
                case .idle: face.title = "녹화 대기"
                case .paused: face.title = "일시정지"
                case .recording: face.title = "녹화 중"
                case nil: break
                }
            } else if let enabled = state.buffer {
                face.title = enabled ? "버퍼 켜짐" : "버퍼 꺼짐"
            }
            return (face, badge)
        }
        if record {
            switch state.recording {
            case .idle: return (face, "대기")
            case .paused: face.colorIndex = 2; return (face, "일시정지")
            case .recording: face.colorIndex = 4; return (face, "녹화 중")
            case nil: return (face, "확인 중")
            }
        }
        guard let enabled = state.buffer else { return (face, "확인 중") }
        face.colorIndex = enabled ? 1 : 0
        return (face, enabled ? "켜짐" : "꺼짐")
    }
}

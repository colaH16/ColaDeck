import Foundation
import Combine
import DeckCore

@MainActor
final class HomeAssistant: ObservableObject {
    private enum Phase: Equatable {
        case offline, challenge, auth, subscribe, snapshot(Int), online, retry
    }
    private struct Pending {
        let request: Int
        let action: HAInvocation
        let started: TimeInterval
    }
    /// A multi action step that waits for the outcome of its request.
    private struct PowerWaiter {
        /// Request IDs start over with each connection; this never repeats.
        let token: UUID
        let request: Int
        let action: HAInvocation
        let started: TimeInterval
        let isValid: @MainActor () -> Bool
        let continuation: CheckedContinuation<MultiResult, Never>
        var isAcknowledged = false
    }

    // Keep an ID-ordered catalog for the picker. A state report usually
    // touches one slot only, even in a home with thousands of sensors.
    private(set) var entities: [HAEntity] = []
    private(set) var catalogRevision: UInt64 = 0
    private var offsets: [String: Int] = [:]
    private var displayUpdate: Task<Void, Never>?

    func entity(_ id: String) -> HAEntity? { ready ? index.rows[id] : nil }

    @Published private(set) var serverID: UUID?
    @Published private(set) var ready = false
    @Published private(set) var status = "연결 안 됨"
    @Published private(set) var notice = ""
    var onDisplayChange: (() -> Void)?
    var usingLocalHTTP: Bool { credentials?.isLocalHTTP == true }
    private var credentials: HACredentials?
    /// Display only the origin of the active connection. Never fetch a saved login for backup or sharing.
    var restoreDestination: RestoreDestination? {
        guard ready, let credentials, serverID == credentials.id,
              var url = URLComponents(url: credentials.endpoint, resolvingAgainstBaseURL: false) else { return nil }
        url.scheme = credentials.isLocalHTTP ? "http" : "https"
        url.path = ""
        guard let address = url.string,
              HACredentials.profileSecurityURL(address: address, allowLocalHTTP: true) != nil else { return nil }
        return RestoreDestination(id: credentials.id, generation: generation, address: address)
    }
    private let vault: any HACredentialStore
    private let makeSocket: (URL) -> any HASocket
    private let console: () -> ConsoleSession
    private let now: () -> TimeInterval
    private let automaticTimer: Bool
    private var timer: Task<Void, Never>?
    private var socket: (any HASocket)?
    private var phase: Phase = .offline
    private var index = HAIndex()
    private var nextID = 0
    private(set) var generation: UInt64 = 0
    private var deadline: TimeInterval = 0
    private var retryDelay: TimeInterval = 1
    private var ping: Int?
    /// No event says that an unchanged state was reported again, so the report dates are read this
    /// often. Far below the day after which a value counts as stale, so that some reads may fail.
    static let refreshInterval: TimeInterval = 60 * 60
    static let refreshTimeout: TimeInterval = 30
    /// The background read in progress. Takes the place of a ping, so never both at once.
    private var refresh: Int?
    private var refreshDue: TimeInterval = 0
    /// The last `get_config`, answered or not. Asked at most once per refresh interval.
    private var unitRequest: Int?
    private var pending: [String: Pending] = [:]
    var hasPendingAction: Bool { !pending.isEmpty }
    private var cooldown: [String: TimeInterval] = [:]
    /// How long a device request may stay without an answer or a confirming state.
    static let responseTimeout: TimeInterval = 8
    /// Steps in progress by entity. Their requests are in `pending` like those of any key.
    private var powerWaiters: [String: PowerWaiter] = [:]
    /// Called after a quota record, the server or its readiness changed. Repeated reports are not changes.
    var onQuotaChange: (() -> Void)?
    /// An account read this recently is not read again. Until then, the events keep it current.
    static let quotaCooldown: TimeInterval = 2
    private var quota = HAQuotaMirror()
    private var quotaRead: HAQuotaRead?
    /// When the last explicit read of each quota sensor was answered.
    private var quotaAnswered: [String: TimeInterval] = [:]
    private var announcedQuota = HAQuotaState()
    @Published private(set) var vaultBusy = false

    init(makeSocket: @escaping (URL) -> any HASocket = { LiveSocket(endpoint: $0) },
         console: @escaping () -> ConsoleSession = ConsoleSession.current,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         automaticTimer: Bool = true,
         vault: any HACredentialStore = HAVault()) {
        self.vault = vault
        self.makeSocket = makeSocket
        self.console = console
        self.now = now
        self.automaticTimer = automaticTimer
    }

    func connect(_ value: HACredentials) {
        disconnect()
        credentials = value
        serverID = value.id
        retryDelay = 1
        start()
        if automaticTimer {
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { return }
                    self.tick()
                }
            }
        }
    }

    private func start() {
        guard let credentials else { return }
        generation &+= 1
        let current = generation
        let transport = makeSocket(credentials.endpoint)
        socket = transport
        status = "인증 대기 중"
        phase = .challenge
        deadline = now() + 12
        transport.start { [weak self] message in
            guard let self, self.generation == current else { return }
            guard let message else { self.retry(); return }
            self.receive(message)
            self.settlePower(after: message)
        }
        // The generation changed, so a press held since the retry wait must lose its feedback now.
        onDisplayChange?()
        announceQuota()
    }

    private func invalidate() {
        // Asked first, because a step's permission can depend on the generation. Every waiting request was sent.
        let interrupted = powerWaiters.mapValues { permitsPower($0.isValid) ? Self.powerLost : Self.powerStopped }
        generation &+= 1
        socket?.cancel()
        socket = nil
        ping = nil
        refresh = nil
        unitRequest = nil
        pending.removeAll()
        cooldown.removeAll()
        for (target, result) in interrupted { finishPower(target, result) }
        quota = HAQuotaMirror()
        quotaRead = nil
        quotaAnswered.removeAll()
        nextID = 0
        index = HAIndex()
        ready = false
        displayUpdate?.cancel()
        displayUpdate = nil
        offsets.removeAll()
        entities = []
        onDisplayChange?()
        announceQuota()
    }

    func disconnect() {
        credentials = nil
        serverID = nil
        timer?.cancel()
        timer = nil
        phase = .offline
        status = "연결 안 됨"
        notice = ""
        invalidate()
    }

    private func retry() {
        invalidate()
        guard credentials != nil else { return }
        phase = .retry
        status = "연결 끊김 · 재연결 대기"
        deadline = now() + retryDelay
        retryDelay = min(60, retryDelay * 2)
    }

    func systemWillSleep() {
        if credentials != nil { retry() }
    }

    func systemDidWake() { retryNow() }

    var isWaitingToRetry: Bool { phase == .retry }

    /// Skips the rest of the wait, which can last a minute. Uses only the login already in memory.
    func retryNow() {
        if phase == .retry { start() }
    }

    private func send(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { retry(); return }
        socket?.send(text)
    }

    private func allocate() -> Int {
        nextID += 1
        return nextID
    }

    private func sync() {
        let id = allocate()
        ping = nil
        refresh = nil
        quotaRead = nil // This newer read covers it.
        index.beginSnapshot()
        ready = false
        status = "상태 확인 중"
        phase = .snapshot(id)
        deadline = now() + 12
        onDisplayChange?()
        send(["id": id, "type": "get_states"])
        announceQuota()
    }

    // MARK: - Quota

    /// The latest record of an account. Nil if the server is not ready or does not offer one, and for `.all`.
    func quotaRecord(for target: QuotaTarget) -> HAQuotaRecord? {
        ready && serverID != nil ? quota.records[target] : nil
    }

    /// Reads the stored records again, next to events and device requests and without disturbing either.
    /// Never makes the server measure. The caller checks which accounts the session permits.
    /// Returns whether the accounts are being read or were read just now.
    @discardableResult
    func requestQuota(_ targets: Set<QuotaTarget>) -> Bool {
        let sensors = HAQuotaMirror.sensors(for: targets)
        guard !sensors.isEmpty, ready, phase == .online, socket != nil, console() != .unknown else { return false }
        let t = now()
        let due = sensors.filter { id in quotaAnswered[id].map { t >= $0 + Self.quotaCooldown } ?? true }
        guard !due.isEmpty else { return true }
        if quotaRead != nil {
            quotaRead?.sensors.formUnion(due)
            return true
        }
        let id = allocate()
        let expires = t + Self.refreshTimeout
        quotaRead = HAQuotaRead(request: id, sensors: due, expires: expires)
        // A long answer would hold back a pong, so the next ping waits for it.
        if ping == nil && refresh == nil { deadline = max(deadline, expires) }
        send(["id": id, "type": "get_states"])
        return ready
    }

    /// `rows` is nil if the server refused. Rows that are missing are left to the events, like removals.
    private func finishQuotaRead(_ rows: [HAEntity]?) {
        guard let read = quotaRead else { return }
        quotaRead = nil
        if ping == nil && refresh == nil { deadline = now() + 15 }
        guard let rows else { return }
        for id in read.sensors { quotaAnswered[id] = now() }
        // The index turns down rows that are older than an event or that were removed meanwhile.
        for row in rows where read.sensors.contains(row.id) && index.update(row.id, entity: row) {
            updateCatalog(row.id)
            observeQuota(row.id)
        }
        announceQuota()
    }

    private func observeQuota(_ id: String) {
        guard let target = HAQuotaMirror.target(of: id) else { return }
        quota.observe(target, index.rows[id])
    }

    private func announceQuota() {
        let state = HAQuotaState(serverID: serverID, ready: ready, records: ready ? quota.records : [:])
        guard state != announcedQuota else { return }
        announcedQuota = state
        onQuotaChange?()
    }

    /// Asks for the unit in the server's settings. Without an answer, the temperature stays unavailable.
    private func requestUnit() {
        guard unitRequest == nil else { return }
        let id = allocate()
        unitRequest = id
        send(["id": id, "type": "get_config"])
    }

    private func rebuildCatalog() {
        catalogRevision &+= 1
        entities = index.rows.values.sorted { $0.id < $1.id }
        offsets = Dictionary(uniqueKeysWithValues: entities.enumerated().map { ($1.id, $0) })
        status = "연결됨 · 대상 \(entities.count)개"
    }

    private func updateCatalog(_ id: String) {
        if let position = offsets[id], let row = index.rows[id] {
            let old = entities[position]
            entities[position] = row
            // Only what decides whether a picker lists the entity, never its plain values.
            if old.name != row.name || old.unit != row.unit || old.deviceClass != row.deviceClass
                || old.temperatureUnit != row.temperatureUnit
                || old.serverTemperatureUnit != row.serverTemperatureUnit
                || (old.currentTemperature == nil) != (row.currentTemperature == nil)
                || (old.currentHumidity == nil) != (row.currentHumidity == nil) { catalogRevision &+= 1 }
            if old.hasSameContent(as: row) { return }
        } else {
            rebuildCatalog()
        }
        scheduleDisplayUpdate()
    }

    private func scheduleDisplayUpdate() {
        // The command path reads index immediately. Coalesce only the UI/USB work.
        guard displayUpdate == nil else { return }
        displayUpdate = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            self.displayUpdate = nil
            self.objectWillChange.send()
            self.onDisplayChange?()
        }
    }

    private func receive(_ message: HAIncoming) {
        switch message {
        case .challenge where phase == .challenge:
            guard let credentials else { return }
            phase = .auth
            send(["type": "auth", "access_token": credentials.token])
        case .authorized where phase == .auth:
            phase = .subscribe
            send(["id": allocate(), "type": "subscribe_events", "event_type": "state_changed"])
        case .denied:
            disconnect()
            status = "인증 거부 · 토큰을 확인하세요"
        case .result(1, let ok) where phase == .subscribe:
            guard ok else { disconnect(); status = "상태 구독 거부"; return }
            sync()
        case .snapshot(let id, let rows) where phase == .snapshot(id):
            index.finishSnapshot(rows)
            for id in HAQuotaMirror.sensors.values { observeQuota(id) }
            pending = pending.filter { key, value in
                guard let row = index.rows[key] else { return false }
                return !value.action.confirmed(by: row)
            }
            phase = .online
            retryDelay = 1
            deadline = now() + 15
            refreshDue = now() + Self.refreshInterval
            ready = true
            if index.rows.values.contains(where: \.lacksTemperatureUnit) { requestUnit() }
            rebuildCatalog()
            onDisplayChange?()
            announceQuota()
        case .snapshot(let id, let rows) where quotaRead?.request == id:
            finishQuotaRead(rows)
        case .result(let id, _) where quotaRead?.request == id:
            finishQuotaRead(nil)
        case .snapshot(let id, let rows) where refresh == id:
            refresh = nil
            deadline = max(now() + 15, quotaRead?.expires ?? 0)
            // A row with a request in progress is left to the event that confirms it.
            let refreshed = index.refreshDates(rows.filter { pending[$0.id] == nil })
            for id in refreshed {
                if let position = offsets[id], let row = index.rows[id] { entities[position] = row }
            }
            if !refreshed.isEmpty { scheduleDisplayUpdate() }
        case .result(let id, _) where refresh == id:
            // Refused. The values expire on their own if no later read succeeds.
            refresh = nil
            deadline = max(now() + 15, quotaRead?.expires ?? 0)
        case .temperatureUnit(let id, let unit) where unitRequest == id:
            // While the states are being read again, the snapshot publishes the change.
            guard index.setTemperatureUnit(unit), ready else { return }
            rebuildCatalog()
            scheduleDisplayUpdate()
        case .changed(1, let id, let entity):
            guard index.update(id, entity: entity) else {
                if ready && entity != nil && index.rows[id] == nil { sync() }
                return
            }
            if let active = pending[id], let entity, active.action.confirmed(by: entity) {
                pending[id] = nil
                notice = "기기 상태 확인됨"
            }
            if entity?.lacksTemperatureUnit == true { requestUnit() }
            updateCatalog(id)
            observeQuota(id)
            announceQuota()
        case .result(let id, let success) where pending.values.contains(where: { $0.request == id }):
            guard let pair = pending.first(where: { $0.value.request == id }) else { return }
            if !success {
                pending[pair.key] = nil
                if powerWaiters[pair.key]?.request == id {
                    // The next step may need the connection at once. The events keep the state current.
                    notice = "요청 실패"
                    onDisplayChange?()
                    return
                }
                notice = "요청 실패 · 상태 재확인"
                if ready { sync() }
            } else if pair.value.action.expectedOn == nil {
                pending[pair.key] = nil
                notice = "프리셋 호출 접수 · 가전 상태는 별도 확인"
                onDisplayChange?()
            }
        case .pong(let id) where ping == id:
            ping = nil
            deadline = max(now() + 15, quotaRead?.expires ?? 0)
        case .result(let id, _) where phase == .snapshot(id):
            disconnect()
            status = "상태 조회 실패"
        default: break
        }
    }

    func tick() {
        let t = now()
        if let read = quotaRead, t >= read.expires { quotaRead = nil }
        expirePower(at: t)
        if ready && pending.values.contains(where: { t - $0.started >= Self.responseTimeout }) {
            pending = pending.filter { t - $0.value.started < Self.responseTimeout }
            notice = "응답 시간 초과 · 상태 재확인"
            sync()
            return
        }
        guard t >= deadline else { return }
        switch phase {
        case .offline: return
        case .retry: start()
        case .online where ping == nil && refresh == nil && t >= refreshDue && pending.isEmpty:
            let id = allocate()
            refresh = id
            refreshDue = t + Self.refreshInterval
            deadline = t + Self.refreshTimeout
            send(["id": id, "type": "get_states"])
            // The unit may have been refused or changed since.
            unitRequest = nil
            if index.rows.values.contains(where: \.lacksTemperatureUnit) { requestUnit() }
        case .online where ping == nil:
            // An unanswered refresh is only dropped. This ping tells whether the connection is lost.
            refresh = nil
            let id = allocate()
            ping = id
            deadline = t + 10
            send(["id": id, "type": "ping"])
        default: retry()
        }
    }

    @discardableResult
    func invoke(_ binding: HABinding, visible: Bool, preset: Int?, session: ConsoleSession) -> Bool {
        guard ready, socket != nil, binding.serverID == serverID,
              session != .unknown, let target = binding.target(preset: preset,
                  locked: session == .locked, visible: visible),
              pending[target] == nil, powerWaiters[target] == nil, let entity = index.rows[target],
              // The direction is about the device itself. Presets only ever run.
              let action = HAInvocation(entity: entity, power: preset == nil ? binding.power : .toggle),
              now() >= (cooldown[target] ?? 0), console() == session else { return false }
        dispatch(action, request: allocate())
        return true
    }

    private func dispatch(_ action: HAInvocation, request id: Int) {
        let target = action.entityID
        pending[target] = Pending(request: id, action: action, started: now())
        cooldown[target] = now() + 0.75
        send(["id": id, "type": "call_service", "domain": action.domain,
              "service": action.service, "target": ["entity_id": target]])
        notice = "요청 중"
        onDisplayChange?()
    }

    // MARK: - Multi action

    /// Runs one step of a multi action, only while the Mac is unlocked. Sends at most one request, never again.
    /// Power is `done` once the server accepted the request and the device reports the wanted state.
    /// Scenes and scripts are only `requested`, because their effect cannot be confirmed.
    func multiPower(_ command: MultiPower, serverID: UUID, entityID: String,
                    isValid: @escaping @MainActor () -> Bool) async -> MultiResult {
        let token = UUID()
        let result: MultiResult = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<MultiResult, Never>) in
                if let result = beginPower(command, serverID: serverID, entityID: entityID, token: token,
                                           isValid: isValid, continuation: continuation) {
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelPower(token) }
        }
        guard !Task.isCancelled else { return Self.powerStopped }
        // The loss itself may have ended the permission, so `invalidate` checked it just before.
        return result == Self.powerLost || permitsPower(isValid) ? result : Self.powerStopped
    }

    private static let powerStopped = MultiResult.blocked("실행 조건이 바뀌어 중지했습니다.")
    /// The request was sent, so the device may still have followed it.
    private static let powerLost = MultiResult.unknown("결과 확인 전에 Home Assistant 연결이 끊겼습니다.")

    private func permitsPower(_ isValid: @MainActor () -> Bool) -> Bool {
        console() == .unlocked && isValid()
    }

    /// Returns the result if there is nothing to wait for. Otherwise the waiter owns the continuation.
    /// Never suspends, so that nothing can change between the checks and the request.
    private func beginPower(_ command: MultiPower, serverID: UUID, entityID: String, token: UUID,
                            isValid: @escaping @MainActor () -> Bool,
                            continuation: CheckedContinuation<MultiResult, Never>) -> MultiResult? {
        guard !Task.isCancelled, permitsPower(isValid) else { return Self.powerStopped }
        guard ready, socket != nil else { return .blocked("Home Assistant에 연결되어 있지 않습니다.") }
        guard serverID == self.serverID else { return .blocked("연결된 Home Assistant가 다릅니다.") }
        guard let entity = index.rows[entityID] else { return .failed("기기를 찾을 수 없습니다.") }
        guard command == .run ? entity.canRunAsPreset : entity.canTogglePower else {
            return .blocked("지원하지 않는 기기 동작입니다.")
        }
        // Until that request is settled, the known state is about to change.
        guard pending[entityID] == nil, powerWaiters[entityID] == nil else {
            return .failed("기기가 다른 요청을 처리 중입니다.")
        }
        guard let action = HAInvocation(entity: entity) else { return .failed("기기를 지금 사용할 수 없습니다.") }
        switch command {
        case .on where action.expectedOn != true, .off where action.expectedOn != false: return .done
        case .on, .off, .toggle, .run: break
        }
        // The cooldown only guards against bouncing keys. Steps follow each other on purpose.
        let id = allocate()
        powerWaiters[entityID] = PowerWaiter(token: token, request: id, action: action, started: now(),
                                             isValid: isValid, continuation: continuation)
        dispatch(action, request: id)
        return nil
    }

    private func finishPower(_ target: String, _ result: MultiResult) {
        powerWaiters.removeValue(forKey: target)?.continuation.resume(returning: result)
    }

    /// The request itself stays in `pending`, which keeps the device from being controlled twice.
    private func cancelPower(_ token: UUID) {
        guard let target = powerWaiters.first(where: { $0.value.token == token })?.key else { return }
        finishPower(target, Self.powerStopped)
    }

    /// Runs after `receive`, so it sees the state that the message led to.
    private func settlePower(after message: HAIncoming) {
        guard !powerWaiters.isEmpty else { return }
        if case .result(let id, let success) = message,
           let target = powerWaiters.first(where: { $0.value.request == id })?.key {
            guard success else {
                finishPower(target, .failed("Home Assistant가 요청을 거부했습니다."))
                return
            }
            powerWaiters[target]?.isAcknowledged = true
        }
        for (target, waiter) in powerWaiters {
            if waiter.action.expectedOn == nil {
                if waiter.isAcknowledged { finishPower(target, .requested) }
            } else if ready {
                // While the states are being read again, the rows may be outdated.
                guard let row = index.rows[target] else {
                    finishPower(target, .unknown("기기 상태를 확인할 수 없습니다."))
                    continue
                }
                if waiter.isAcknowledged && waiter.action.confirmed(by: row) { finishPower(target, .done) }
            }
        }
    }

    private func expirePower(at time: TimeInterval) {
        for (target, waiter) in powerWaiters {
            if !permitsPower(waiter.isValid) {
                finishPower(target, Self.powerStopped)
            } else if time - waiter.started >= Self.responseTimeout {
                finishPower(target, .unknown("제시간에 결과를 확인하지 못했습니다."))
            }
        }
    }

    func label(_ id: String, server: UUID, preset: Bool = false) -> String {
        guard ready, server == serverID, let entity = index.rows[id] else { return "미연결" }
        if pending[id] != nil { return "대기" }
        if preset {
            return entity.state == "unavailable" ? "불가" : ""
        }
        guard entity.canTogglePower else { return entity.displayState }
        guard let action = HAInvocation(entity: entity) else { return "불명" }
        return action.expectedOn == true ? "꺼짐" : "켜짐"
    }

    // Explicit, unlocked settings actions only. Automatic reconnect uses memory.
    func restore() async {
        guard !vaultBusy, console() == .unlocked else { return }
        vaultBusy = true
        defer { vaultBusy = false }
        let original = generation
        do {
            let saved = try await vault.read()
            if original == generation && console() == .unlocked { connect(saved) }
        } catch { notice = "저장된 연결을 읽을 수 없습니다." }
    }

    func save() async {
        guard !vaultBusy, ready, let credentials, console() == .unlocked else { return }
        vaultBusy = true
        defer { vaultBusy = false }
        do {
            try await vault.save(credentials)
            notice = "연결을 키체인에 저장했습니다."
        } catch { notice = "키체인 저장 실패" }
    }

    /// Only a confirmed deletion ends the connection and calls `onDeleted`.
    func forget(onDeleted: @escaping @MainActor () -> Void = {}) {
        guard !vaultBusy, console() == .unlocked else { return }
        vaultBusy = true
        Task {
            defer { vaultBusy = false }
            do { try await vault.remove() } catch {
                notice = "저장된 로그인을 삭제하지 못했습니다. 연결과 시작 설정은 그대로입니다."
                return
            }
            disconnect()
            onDeleted()
            notice = "저장된 로그인을 삭제하고 연결을 끊었습니다."
        }
    }
}

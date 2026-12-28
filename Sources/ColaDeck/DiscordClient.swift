import Combine
import DeckCore
import Foundation

@MainActor
final class DiscordClient: ObservableObject {
    @Published private(set) var status = "Discord PTB 연결 안 됨"
    @Published private(set) var active = false
    @Published private(set) var warning = false {
        didSet {
            // Only an explicit successful recheck clears warning. Keep an uncertain
            // release visible even after the press is discarded or the user retries.
            if !warning { uncertainHold = false }
            else if keys.press?.action.temporary == true || pttDown { uncertainHold = true }
        }
    }
    private(set) var uncertainHold = false
    @Published private(set) var voice: DiscordVoice?
    @Published private(set) var vaultBusy = false
    @Published private(set) var vaultNotice = ""
    var hasPress: Bool { keys.busy }
    var needsShutdown: Bool { writing || keys.sent }
    var ready: Bool { voice != nil && !warning }
    /// The connection can take a voice step. A key or another step may still be using it.
    var multiReady: Bool { ready && !checking && !stopping && !sleeping && session() == .unlocked }
    /// The longest wait for one voice step.
    var multiLimit: Duration = .seconds(6)
    var onDisplayChange: (() -> Void)?
    /// Called at most once per press with its key and key-down time, after the first voice command
    /// of that press was sent. Reads, releases and cleanup never call it. A refusal by Discord may follow.
    var onRequestSent: ((Int, TimeInterval) -> Void)?

    private struct Origin {
        let key: Int
        let started: TimeInterval
    }
    /// The current press, until its first command.
    private var origin: Origin?
    /// The press whose command is being sent right now.
    private var sending: Origin?
    private var job: Task<Void, Never>?
    private var keys = DiscordKeys()
    /// Never set together with a press in `keys`.
    private var multi: DiscordMulti?
    private var checking = false
    private var connectedAt = Double.infinity
    private var sleeping = false
    private var refusal = false
    /// Published because the voice settings do not change with it.
    @Published private var pttDown = false
    private var writing = false
    private var stopping = false
    private let session: () -> ConsoleSession
    private let open: () async throws -> DiscordRPC
    private let load: @Sendable () throws -> DiscordGrant

    private let renew: @Sendable (DiscordGrant) async throws -> DiscordGrant
    private let saveGrant: @Sendable (DiscordGrant) throws -> Void
    private let deleteGrant: @Sendable () throws -> Void

    init(session: @escaping () -> ConsoleSession = ConsoleSession.current,
         open: @escaping () async throws -> DiscordRPC = DiscordRPC.open,
         load: @escaping @Sendable () throws -> DiscordGrant = DiscordVault.load,
         renew: @escaping @Sendable (DiscordGrant) async throws -> DiscordGrant = DiscordAuth.renew,
         saveGrant: @escaping @Sendable (DiscordGrant) throws -> Void = DiscordVault.save,
         deleteGrant: @escaping @Sendable () throws -> Void = DiscordVault.delete) {
        self.renew = renew
        self.saveGrant = saveGrant
        self.deleteGrant = deleteGrant
        self.session = session
        self.open = open
        self.load = load
    }

    func connect(appID: String, save: Bool) {
        guard (16...20).contains(appID.utf8.count), appID.utf8.allSatisfy({ (48...57).contains($0) }) else { return }
        start(appID: appID, save: save)
    }

    func restore() { start(appID: nil, save: true) }

    private func start(appID: String?, save: Bool) {
        guard !active, !vaultBusy, !sleeping, session() == .unlocked else { return }
        stopping = false
        active = true
        vaultNotice = ""
        status = "Discord 연결 준비 중"
        job = Task {
            defer {
                loseConnection()
                active = false
                job = nil
                if stopping { status = warning ? "마이크 상태 미확인 · 연결 해제" : "연결 해제됨" }
                stopping = false
                onDisplayChange?()
            }
            do {
                try Task.checkCancellation()
                var grant: DiscordGrant?
                if appID == nil {
                    try await waitForVault()
                    guard session() == .unlocked else { return }
                    grant = try await useVault(load)
                }
                guard let id = appID ?? grant?.appID else { return }
                var retry = 1
                var dirty = false
                var prompted = false
                while !stopping {
                    try Task.checkCancellation()
                    if sleeping || session() != .unlocked {
                        status = "잠금 해제 대기 중"
                        try await Task.sleep(for: .seconds(1))
                        continue
                    }
                    do {
                        status = "Discord PTB 연결 중"
                        let rpc = try await open()
                        try Task.checkCancellation()
                        try await rpc.handshake(id)
                        guard session() == .unlocked, !sleeping else { continue }
                        if grant == nil {
                            guard !prompted else { throw DiscordAuthError.rejected }
                            prompted = true
                            status = "Discord PTB에서 승인을 확인하세요."
                            let pkce = try DiscordPKCE()
                            let code = try await rpc.authorize(id, challenge: pkce.challenge)
                            try requireUnlocked()
                            grant = try await DiscordAuth.exchange(appID: id, code: code, verifier: pkce.verifier)
                            dirty = true
                        }
                        guard var current = grant else { throw DiscordAuthError.rejected }
                        if current.expires.timeIntervalSinceNow < 30 {
                            try requireUnlocked()
                            current = try await renew(current)
                            grant = current
                            dirty = true
                        }
                        guard !sleeping, session() == .unlocked else { continue }
                        try await rpc.authenticate(current)
                        if dirty && save {
                            try await waitForVault()
                            guard !sleeping, session() == .unlocked else { continue }
                            let stored = current
                            try await useVault { [saveGrant] in try saveGrant(stored) }
                            dirty = false
                        }
                        try Task.checkCancellation()
                        retry = 1
                        try await control(rpc, until: current.expires)
                    } catch DiscordAuthError.storage {
                        throw DiscordAuthError.storage
                    } catch DiscordAuthError.rejected {
                        throw DiscordAuthError.rejected
                    } catch DiscordRPC.Failure.denied {
                        throw DiscordAuthError.rejected
                    } catch {
                        try Task.checkCancellation()
                        if prompted && grant == nil { throw DiscordAuthError.rejected }
                        loseConnection()
                        status = warning ? "마이크 상태 미확인 · 재연결 대기" :
                            (error as? DiscordSocketError == .untrustedPeer
                             ? "PTB 서명 확인 실패 · 다시 시도 중" : "Discord PTB 실행 및 로그인 대기 중")
                        if stopping { break }
                        try await Task.sleep(for: .seconds(retry))
                        retry = min(8, retry * 2)
                    }
                }
            } catch DiscordAuthError.storage {
                status = "키체인 읽기 또는 저장 실패 · 저장된 로그인을 확인하세요."
            } catch {
                status = "연결 중단 · 앱 ID와 권한 확인 후 다시 승인하세요."
            }
        }
    }

    private func requireUnlocked() throws {
        try Task.checkCancellation()
        guard !sleeping, session() == .unlocked else { throw DiscordAuthError.rejected }
    }

    /// A successful deletion cancels the job that waits here, so it cannot write the login back.
    private func waitForVault() async throws {
        while vaultBusy { try await Task.sleep(for: .milliseconds(20)) }
        try Task.checkCancellation()
    }

    /// Call directly after `waitForVault`.
    private func useVault<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        vaultBusy = true
        defer { vaultBusy = false }
        return try await DiscordRPC.background(work)
    }

    /// Only a confirmed deletion ends the connection and calls `onDeleted`.
    func forget(onDeleted: @escaping @MainActor () -> Void = {}) {
        guard !vaultBusy, !sleeping, session() == .unlocked else { return }
        vaultBusy = true
        Task {
            defer { vaultBusy = false }
            do { try await DiscordRPC.background(deleteGrant) } catch {
                vaultNotice = "저장된 로그인을 삭제하지 못했습니다. 연결과 시작 설정은 그대로입니다."
                return
            }
            disconnect()
            onDeleted()
            vaultNotice = "저장된 로그인을 삭제하고 연결을 끊었습니다."
        }
    }

    func disconnect() {
        guard active else { return }
        stopping = true
        cancelInput()
        if !keys.sent && !writing { job?.cancel() }
        status = "연결 해제 중"
    }

    // A temporary voice change may still be restoring after cancelInput().
    var inputBusy: Bool { keys.busy || pttDown || writing || multi != nil }

    func cancelInput() { keys.cancel() }
    func sleep(_ value: Bool) {
        sleeping = value
        if value { cancelInput() }
    }
    func recheck() {
        guard active, session() == .unlocked, !keys.busy else { return }
        checking = true
    }

    private func loseConnection() {
        if writing || (keys.sent && keys.press?.action.temporary == true) { warning = true }
        keys = DiscordKeys()
        multi?.loseConnection()
        multi = nil
        origin = nil
        sending = nil
        writing = false
        checking = false
        voice = nil
        connectedAt = .infinity
        onDisplayChange?()
    }

    func input(down: Set<Int>, held: Set<Int>, entries: [Entry?], screen: ConsoleSession, time: Double) {
        if keys.busy {
            keys.updateHeld(held)
            return
        }
        guard multi == nil, !checking, !warning, !stopping, !sleeping, let voice, time > connectedAt,
              down.count == 1, held == down, let index = down.first, entries.indices.contains(index),
              let entry = entries[index], entry.kind == .regular, let binding = entry.discord,
              entry.longAction == nil, screen != .unknown, screen == session() else { return }
        keys.begin(binding, key: index, visible: entry.visible, session: screen, voice: voice, time: time)
        origin = keys.busy ? Origin(key: index, started: time) : nil
    }

    /// Runs the chosen action of a key that also has a long press. Any voice change or
    /// reconnection since the key went down at `pressed` discards it.
    @discardableResult
    func run(_ binding: DiscordBinding, key: Int, visible: Bool, screen: ConsoleSession,
             pressed: Double, time: Double) -> Bool {
        guard !keys.busy, multi == nil, !binding.action.temporary, !checking, !warning, !stopping, !sleeping,
              let voice, pressed > connectedAt, screen != .unknown, screen == session() else { return false }
        keys.begin(binding, key: key, visible: visible, session: screen, voice: voice, time: time)
        // `time` limits how old the command may be. Feedback belongs to the key-down.
        origin = keys.busy ? Origin(key: key, started: pressed) : nil
        return keys.busy
    }

    /// Brings the voice state to exactly what one step of a multi action names, on the current
    /// connection only. `cancelInput` does not end it, because redrawing keys calls that too.
    func multiVoice(_ command: MultiVoice, isValid: @escaping @MainActor () -> Bool) async -> MultiResult {
        guard !Task.isCancelled, isValid(), !sleeping, session() == .unlocked else {
            return .blocked(DiscordMulti.stopped)
        }
        guard !warning else { return .blocked(DiscordMulti.unconfirmed) }
        guard multiReady, let voice else { return .blocked(DiscordMulti.offline) }
        guard !keys.busy, multi == nil else { return .blocked(DiscordMulti.busy) }
        let request = DiscordMulti(command, before: voice, isValid: isValid)
        multi = request
        let deadline = ContinuousClock.now + multiLimit
        return await withTaskCancellationHandler {
            while true {
                if let result = request.result { return result }
                if !request.isWanted {
                    request.abandon()
                } else if ContinuousClock.now >= deadline {
                    request.finish(.unknown(DiscordMulti.unconfirmed))
                } else {
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
        } onCancel: {
            request.cancel()
        }
    }

    private func end(_ request: DiscordMulti, _ result: MultiResult) {
        request.finish(result)
        if multi === request { multi = nil }
    }

    private func mayRun(_ request: DiscordMulti) -> Bool {
        !stopping && !sleeping && !warning && session() == .unlocked && request.isWanted
    }

    /// Reads, sends at most one explicit change and reads again. A connection failure is thrown
    /// with the request still pending, and `loseConnection` ends it.
    private func process(_ request: DiscordMulti, _ rpc: DiscordRPC) async throws {
        guard mayRun(request) else { return end(request, .blocked(DiscordMulti.stopped)) }
        do {
            let fresh = try await rpc.settings()
            guard mayRun(request) else {
                show(fresh)
                return end(request, .blocked(DiscordMulti.stopped))
            }
            let changes: [DiscordChange]
            switch DiscordMultiPlan(request.command, before: request.before, now: fresh) {
            case .finish(let result):
                show(fresh)
                return end(request, result)
            case .send(let list): changes = list
            }

            // From here a lost connection leaves the microphone uncertain, as for any other write.
            writing = true
            request.markSent(changes)
            var refused = false
            do { try await rpc.change(changes) } catch DiscordRPC.Failure.refused { refused = true }
            var confirmed = try await rpc.settings()
            if request.keepsMuted && !confirmed.mute {
                // Runs even if the step is no longer wanted: its own undeafen opened the microphone.
                try await rpc.change(.mute(true))
                confirmed = try await rpc.settings()
            }
            writing = false
            if request.keepsMuted && !confirmed.mute {
                warning = true
                show(confirmed)
                return end(request, .unknown(DiscordMulti.unconfirmed))
            }
            show(confirmed)
            if refused {
                end(request, .failed(DiscordMulti.refused))
            } else {
                end(request, request.command.isSatisfied(by: confirmed) ? .done : .blocked(DiscordMulti.changed))
            }
        } catch DiscordRPC.Failure.refused {
            writing = false
            if request.sent { warning = true }
            if let voice { show(voice) }
            end(request, request.sent ? .unknown(DiscordMulti.unconfirmed) : .failed(DiscordMulti.refused))
        }
    }

    /// Call directly before a voice command. Only the first command of a press has an origin.
    private func markSending() {
        sending = origin
        origin = nil
    }

    /// The RPC layer polls only after a command was written, and before it handles the reply.
    private func reportSent() {
        guard let sent = sending else { return }
        sending = nil
        // Drawing must not delay a push-to-talk release that is decided in this same turn.
        Task { [weak self] in
            guard let self, self.voice != nil else { return }
            self.onRequestSent?(sent.key, sent.started)
        }
    }

    private func control(_ rpc: DiscordRPC, until expiry: Date) async throws {
        defer { emergencyStop(rpc) }
        rpc.shouldReleasePTT = { [weak self] in
            guard let self else { return false }
            self.reportSent()
            guard self.pttDown else { return false }
            if self.sleeping || self.stopping || self.session() != .unlocked { self.keys.cancel() }
            return self.keys.finishing
        }
        rpc.onVoiceChange = { [weak self] data in self?.keys.observe(DiscordVoice(data)) }
        try await sync(rpc)
        connectedAt = HIDReport.now
        var next = HIDReport.now + 2
        while true {
            try Task.checkCancellation()
            if keys.busy {
                if sleeping || stopping || session() != keys.press?.session { keys.cancel() }
                if !keys.sent || keys.finishing {
                    try await process(rpc)
                    continue
                }
            } else if stopping || sleeping || expiry.timeIntervalSinceNow <= 5 {
                throw DiscordSocketError.closed
            } else if let multi {
                try await process(multi, rpc)
                continue
            }
            if checking || rpc.needsSync || HIDReport.now >= next {
                try await sync(rpc)
                next = HIDReport.now + 2
            } else {
                try await rpc.packet(timeout: 0.035)
            }
        }
    }

    private func sync(_ rpc: DiscordRPC) async throws {
        let explicit = checking
        checking = false
        rpc.needsSync = false
        let fresh = try await rpc.settings()
        keys.observe(fresh)
        if explicit && session() == .unlocked {
            warning = false
            refusal = false
            connectedAt = HIDReport.now
        }
        show(fresh)
    }

    private func show(_ fresh: DiscordVoice) {
        if voice != fresh {
            voice = fresh
            connectedAt = HIDReport.now
        }
        let mode = fresh.mode == DiscordVoice.ptt ? "눌러서 말하기" :
            (fresh.mode == DiscordVoice.activity ? "음성 감지" : "입력 모드 미확인")
        let issue = refusal ? "Discord 음성 명령 실패 · 입력 모드와 마이크를 확인하세요" : "마이크 상태 미확인"
        let label = warning ? issue :
            "연결됨 · \(mode) · \(fresh.mute ? "음소거" : "마이크 켜짐") · \(fresh.deaf ? "듣기 차단" : "듣기 켜짐")"
        if status != label { status = label }
        onDisplayChange?()
    }

    private func process(_ rpc: DiscordRPC) async throws {
        guard let press = keys.press else { return }
        do {
            if keys.sent {
                // A press that needed no command must not be reported for its cleanup.
                origin = nil
                // Release first, before waiting for a settings read. Never repeat a down.
                if pttDown {
                    try await rpc.pushToTalk(false)
                    pttDown = false
                }
                let fresh = try await rpc.settings()
                keys.observe(fresh)
                var final = fresh
                switch keys.end(voice: fresh, session: session()) {
                case .none: break
                case .uncertain: warning = true
                case .restore(let change):
                    final = try await write(change, from: fresh, rpc: rpc)
                }
                keys = DiscordKeys()
                show(final)
                return
            }

            let fresh = try await rpc.settings()
            keys.observe(fresh)
            guard let change = keys.startWrite(voice: fresh, session: session(), now: HIDReport.now) else {
                keys = DiscordKeys()
                show(fresh)
                return
            }
            if !press.action.temporary {
                let confirmed = try await write(change, from: fresh, rpc: rpc)
                keys = DiscordKeys()
                show(confirmed)
                return
            }

            var current = fresh
            if press.action == .talk {
                if current.mode != DiscordVoice.ptt {
                    current = try await select(DiscordVoice.ptt, from: current, rpc: rpc)
                }
                if mayOpen(press) {
                    pttDown = true
                    markSending()
                    try await rpc.pushToTalk(true)
                    if current.mute && mayOpen(press) {
                        current = try await rpc.settings()
                        keys.observe(current)
                        if mayOpen(press) {
                            current = try await write(.mute(false), from: current, rpc: rpc)
                        }
                    }
                }
            } else {
                // A PTT -> VAD change with a live mic could leak audio before mute.
                if !current.mute {
                    current = try await write(.mute(true), from: current, rpc: rpc)
                }
                if !keys.cancelled && !keys.external && session() == .unlocked &&
                    current.mute && current.mode != DiscordVoice.activity {
                    current = try await select(DiscordVoice.activity, from: current, rpc: rpc)
                }
            }
            show(current)
        } catch DiscordRPC.Failure.refused {
            emergencyStop(rpc)
            refusal = true
            warning = true
            writing = false
            keys = DiscordKeys()
            show(try await rpc.settings())
        }
    }

    private func mayOpen(_ press: DiscordKeys.Press) -> Bool {
        guard !keys.finishing, !sleeping, !stopping, session() == .unlocked,
              HIDReport.now - press.time < 0.5 else {
            keys.cancel()
            return false
        }
        return true
    }

    private func select(_ mode: String, from voice: DiscordVoice, rpc: DiscordRPC) async throws -> DiscordVoice {
        writing = true
        keys.expect(voice.changingMode(to: mode))
        markSending()
        try await rpc.setMode(mode)
        let confirmed = try await rpc.settings()
        keys.observe(confirmed)
        writing = false
        guard confirmed == keys.expected else { throw DiscordRPC.Failure.refused }
        return confirmed
    }

    private func write(_ change: DiscordChange, from voice: DiscordVoice, rpc: DiscordRPC) async throws -> DiscordVoice {
        writing = true
        if case .mute(let mute) = change { keys.expect(voice.changingMute(to: mute)) }
        markSending()
        try await rpc.change(change)
        let confirmed = try await rpc.settings()
        keys.observe(confirmed)
        writing = false
        guard change.matches(confirmed) else { throw DiscordRPC.Failure.refused }
        return confirmed
    }

    private func emergencyStop(_ rpc: DiscordRPC) {
        let talking = keys.sent && keys.press?.action == .talk && !keys.external
        let mute = (talking || multi?.keepsMuted == true) && session() != .unknown
        rpc.emergencyStop(releasePTT: pttDown, mute: mute)
        if pttDown { pttDown = false }
    }

    /// The state for a key with this action. The caller checks what may be shown while locked.
    func serviceFace(of action: DiscordAction) -> ServiceFace {
        serviceFace(deafen: action == .deafen, temporary: action.temporary)
    }

    /// The microphone or hearing state alone, for keys that need not control either.
    func serviceFace(deafen: Bool, temporary: Bool = false) -> ServiceFace {
        .discord(voice, warning: warning, talking: pttDown, deafen: deafen, temporary: temporary)
    }
}

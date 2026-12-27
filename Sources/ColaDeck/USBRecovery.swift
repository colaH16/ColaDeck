import Foundation

// AC-050: brings the same device back after an accidental removal.

/// Tells whether the Mac has stayed in one session since `begin`.
struct SessionWatch {
    private var session: ConsoleSession = .unknown
    private(set) var isUnbroken = false

    mutating func begin(_ session: ConsoleSession) {
        self.session = session
        isUnbroken = session != .unknown
    }

    /// Takes notices and checks alike. A late notice of the change that led here is no interruption.
    mutating func observe(_ seen: ConsoleSession) {
        if seen != session { isUnbroken = false }
    }
}

/// Waits for a removed device and has it opened again. Knows neither the board nor the worker:
/// the owner reports what became of each open. One task does everything, and cancelling it makes
/// any probe still on its way worthless.
@MainActor
final class USBRecovery {
    enum Progress: Equatable {
        case waiting
        /// The session is unknown or the Mac sleeps, so nothing touches USB and no time is counted.
        case paused
        case opening
        /// Open and painted, but the keys have not been confirmed as released.
        case settling

        var text: String {
            switch self {
            case .waiting: "USB 분리됨 · 다시 꽂으면 자동으로 연결합니다."
            case .paused: "재연결 일시 중지 · Mac 세션 확인 대기"
            case .opening: "MK.2 다시 연결 중…"
            case .settling: "아무 키나 한 번 눌렀다가 모두 떼세요. 이 누름은 실행되지 않습니다."
            }
        }
    }

    enum Reason: Equatable {
        case user, disabled, officialApp, quitting, protected, timedOut, tooManyOpens
        case failed(USBError)

        /// For the history. Fixed texts only, so nothing can identify a device, board or account.
        var text: String {
            switch self {
            case .user: "사용자가 중지함"
            case .disabled: "자동 복구 꺼짐"
            case .officialApp: "Elgato 앱 실행"
            case .quitting: "ColaDeck 종료"
            case .protected: "배치 보호 중"
            case .timedOut: "제한 시간 안에 연결하지 못함"
            case .tooManyOpens: "연결 시도 횟수를 모두 사용함"
            case .failed(let error): error.message
            }
        }

        /// For the status once USB is returned.
        var notice: String {
            switch self {
            case .user: "재연결을 중지했습니다."
            case .disabled: "자동 복구를 껐습니다."
            case .officialApp: StartupPolicy.elgatoNotice
            case .protected: "배치 파일을 확인하세요."
            case .timedOut, .tooManyOpens: "\(text) · ‘MK.2 연결’을 누르세요."
            case .quitting, .failed: text
            }
        }
    }

    struct Environment {
        /// Does not advance while the Mac sleeps.
        var now: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        var date: @MainActor () -> Date = { Date() }
        var console: @MainActor () -> ConsoleSession
        var obstacle: @MainActor () -> Reason?
        /// Returns nil if exactly the expected device is there. Never opens it.
        var probe: @MainActor (DeckIdentity) async -> USBError? = { identity in
            await Task.detached { () -> USBError? in
                do {
                    try USBTransport.probe(matching: identity)
                    return nil
                } catch {
                    return error as? USBError ?? .connection
                }
            }.value
        }
        var pause: @MainActor (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0), tolerance: .milliseconds(100))
        }
        /// Starts the only worker, which reports back through `ready` and `ended`.
        var open: @MainActor (DeckIdentity) -> Void
    }

    /// Time spent on a recovery, without pauses.
    private struct ActiveClock {
        private var spent: TimeInterval = 0
        private var since: TimeInterval?

        mutating func run(at now: TimeInterval) { since = since ?? now }
        mutating func pause(at now: TimeInterval) {
            spent = elapsed(at: now)
            since = nil
        }
        func elapsed(at now: TimeInterval) -> TimeInterval { spent + (since.map { now - $0 } ?? 0) }
    }

    nonisolated static let enabledKey = "reconnectUSBAfterRemoval"
    static let limit: TimeInterval = 60
    static let maxOpens = 5
    static let interval: TimeInterval = 0.5
    /// How long a returned device has to stay before it is opened.
    static let stability: TimeInterval = 0.8
    /// A removal sooner than this after a recovery continues its limits, so a loose cable cannot go on forever.
    static let stableUse: TimeInterval = 60
    static let historyLimit = 10

    /// Called for a new `progress` and for a new line in `history`.
    var onChange: (() -> Void)?
    /// Called when a recovery ends without a device. An open one still has to be returned.
    var onStop: ((Reason) -> Void)?
    private(set) var progress: Progress? {
        didSet { if progress != oldValue { onChange?() } }
    }
    /// The latest line comes first. Kept in memory only.
    private(set) var history: [String] = []
    private let environment: Environment
    private var task: Task<Void, Never>?
    private var identity: DeckIdentity?
    private var opens = 0
    private var clock = ActiveClock()
    private var seenAt: TimeInterval?
    private var notBefore: TimeInterval = 0
    private var lastReady: TimeInterval?
    private var asleep = false

    init(environment: Environment) { self.environment = environment }

    var isActive: Bool { progress != nil }

    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    static func obstacle(quitting: Bool, enabled: Bool, isProtected: Bool, officialApp: Bool) -> Reason? {
        if quitting { return .quitting }
        if !enabled { return .disabled }
        if isProtected { return .protected }
        return officialApp ? .officialApp : nil
    }

    // MARK: Reports of the owner

    /// Starts only for a device that was in use, whose removal macOS confirmed and which was closed for certain.
    /// Returns false if the end of the connection is final.
    func begin(after error: USBError?, identity: DeckIdentity?, didConnect: Bool, removed: Bool) -> Bool {
        guard !isActive else { return false }
        let now = environment.now()
        let isRepeated = lastReady.map { now - $0 < Self.stableUse } ?? false
        lastReady = nil
        guard let error, didConnect else { return false }
        if !isRepeated {
            opens = 0
            clock = ActiveClock()
        }

        let refusal: String?
        if error == .close {
            refusal = error.message
        } else if !removed {
            refusal = "macOS에서 분리를 확인하지 못함 · 원인 알 수 없음"
        } else if identity == nil {
            refusal = "기기를 식별할 수 없음"
        } else if let obstacle = environment.obstacle() {
            refusal = obstacle.text
        } else {
            refusal = opens < Self.maxOpens ? nil : Reason.tooManyOpens.text
        }
        let kind = removed ? "USB 분리" : "연결 오류"
        if let refusal {
            log(kind, "재연결 안 함", refusal)
            return false
        }

        self.identity = identity
        seenAt = nil
        notBefore = now
        log(kind, "재연결 대기", "분리 원인 알 수 없음")
        progress = .waiting
        task = Task { [weak self] in await self?.run() }
        return true
    }

    /// The worker has painted the keys. False while it waits for all of them to be released.
    func ready(_ isReady: Bool) {
        guard progress == .opening || progress == .settling else { return }
        // Waiting for the user is not part of the time limit.
        clock.pause(at: environment.now())
        guard isReady else {
            progress = .settling
            return
        }
        end()
        lastReady = environment.now()
        log("USB 분리", "재연결됨", "분리 원인 알 수 없음")
    }

    /// The worker has ended and closed the device, unless `error` says otherwise.
    func ended(_ error: USBError?, removed: Bool) {
        guard progress == .opening || progress == .settling else { return }
        let mayRetry = switch error {
        case .missing?, .interrupted?: true
        case .disconnected?, .connection?, .output?: removed
        default: false
        }
        guard mayRetry else { return stop(.failed(error ?? .disconnected)) }
        guard opens < Self.maxOpens else { return stop(.tooManyOpens) }
        seenAt = nil
        // 1, 2, 4 and 8 seconds.
        if error == .missing { notBefore = environment.now() + pow(2, Double(opens - 1)) }
        progress = .waiting
    }

    func sleep(_ value: Bool) {
        asleep = value
        if value, isActive { hold() }
    }

    /// Also makes the next removal start with new limits.
    func stop(_ reason: Reason) {
        lastReady = nil
        guard isActive else { return }
        end()
        log("USB 분리", "중단", reason.text)
        onStop?(reason)
    }

    // MARK: Waiting

    private func run() async {
        while !Task.isCancelled {
            if mayGoOn(), progress == .waiting, environment.now() >= notBefore { await look() }
            guard !Task.isCancelled else { return }
            do { try await environment.pause(progress == .paused ? 2 : Self.interval) } catch { return }
        }
    }

    private func look() async {
        guard let identity else { return }
        let error = await environment.probe(identity)
        // Anything may have happened during the probe.
        guard !Task.isCancelled, mayGoOn(), progress == .waiting else { return }
        switch error {
        case .missing?:
            seenAt = nil
        case let error?:
            stop(.failed(error))
        case nil:
            let now = environment.now()
            guard let seenAt else {
                self.seenAt = now
                return
            }
            guard now - seenAt >= Self.stability else { return }
            self.seenAt = nil
            opens += 1
            progress = .opening
            environment.open(identity)
        }
    }

    /// Checked in every phase, so an open that takes too long or lost its permission is given up as well.
    private func mayGoOn() -> Bool {
        if let reason = environment.obstacle() {
            stop(reason)
            return false
        }
        guard !asleep, environment.console() != .unknown else {
            hold()
            return false
        }
        if progress == .paused { progress = .waiting }
        guard progress != .settling else { return true }
        let now = environment.now()
        clock.run(at: now)
        guard clock.elapsed(at: now) < Self.limit else {
            stop(.timedOut)
            return false
        }
        return true
    }

    private func hold() {
        clock.pause(at: environment.now())
        seenAt = nil
        if progress == .waiting { progress = .paused }
    }

    private func end() {
        task?.cancel()
        task = nil
        identity = nil
        seenAt = nil
        progress = nil
    }

    private func log(_ kind: String, _ result: String, _ reason: String) {
        let style = Date.FormatStyle(locale: Locale(identifier: "ko_KR")).month().day().hour().minute().second()
        history.insert("\(environment.date().formatted(style)) · \(kind) · 시도 \(opens)회 · \(result) · \(reason)", at: 0)
        if history.count > Self.historyLimit { history.removeLast() }
        onChange?()
    }
}

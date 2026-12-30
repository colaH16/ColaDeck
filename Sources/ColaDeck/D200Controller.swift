import AppKit
import Combine
import DeckCore
import DeckGuardShared
import Foundation
import ServiceManagement

/// Coordinates the helper's guard, the USB transport and the page shown on a D200.
/// This verification release only shows which key was pressed. It never runs an action.
///
/// All state lives on the main actor and belongs to one `Connection`. Anything that arrives late is
/// compared with the current connection first, so an old callback can never affect a newer one.
@MainActor
final class D200Controller: ObservableObject {
    nonisolated static let keyCount = 14

    // MARK: Dependencies

    /// What discovery found. The raw serial is dropped at once.
    struct Found: Sendable {
        let parentID: UInt64
        let consumerID: UInt64
        let identity: DeckIdentity?
    }

    struct Lease {
        let acquire: @MainActor (UInt64) async throws -> Void
        let renew: @MainActor () async throws -> Void
        let release: @MainActor () async throws -> Void
    }

    struct Link {
        let start: @MainActor () -> Void
        let submit: @MainActor (Data) -> Void
        let stop: @MainActor () -> Void
        let authorize: @MainActor (TimeInterval) -> Void
        var discardPending: @MainActor () -> Bool = { false }
    }

    enum Notice { case locked, unlocked, leaving, sleeping, waking }

    /// Tests replace all of it, so that no real service or device is touched.
    struct Environment {
        var now: @MainActor () -> TimeInterval
        var session: @MainActor () -> ConsoleSession
        var officialApp: @MainActor () -> Bool
        var access: D200Monitoring
        var serviceStatus: @MainActor () -> SMAppService.Status
        var register: @MainActor () async throws -> Void
        var unregister: @MainActor () async throws -> Void
        var discover: @Sendable () throws -> Found
        var makeLease: @MainActor (_ onLoss: @escaping @MainActor () -> Void) -> Lease
        var makeLink: @MainActor (UInt64, @escaping @Sendable (D200Transport.Event) -> Void) -> Link
        var render: @MainActor ([DeviceFace?]) -> [Data]?
        var archive: @Sendable ([Data]) -> Data?
        var pause: @MainActor (TimeInterval) async throws -> Void
        /// Returns what ends the observation.
        var observe: @MainActor (@escaping @MainActor (Notice) -> Void) -> @MainActor () -> Void
    }

    // MARK: Limits, in seconds

    /// The transport accepts at most 4 seconds from now.
    static let authorization: TimeInterval = 3.5
    static let renewal: TimeInterval = 1
    static let polling: TimeInterval = 0.5
    static let acquireLimit: TimeInterval = 6
    static let openLimit: TimeInterval = 10
    static let frameLimit: TimeInterval = 10
    static let closeLimit: TimeInterval = 6
    static let releaseLimit: TimeInterval = 2
    static let recoveryLimit: TimeInterval = 60
    static let recoveryOpens = 3
    static let stableUse: TimeInterval = 60

    // MARK: State

    /// Why a connection ended or was refused.
    enum End: Int, Equatable {
        case user, quitting, unready, board, locked, session, sleep, officialApp
        case serviceMissing, serviceApproval, helperRefused, helperLost
        case notFound, replaced, unplugged, usb, timeout, screen, unclosed
        // Raw values are written to the diagnostics. Add new cases only at the end.
        /// macOS refused to open the keyboard. This does not tell who lacks which permission.
        case helperDenied
        case monitoringRequired, monitoringUnavailable, keyboardBusy

        var text: String {
            switch self {
            case .user, .quitting: "D200 연결 안 됨"
            case .unready: "D200 편집기를 준비하지 못했습니다."
            case .board: "D200 배치 파일을 확인하세요."
            case .locked: "Mac 잠금을 푼 뒤 연결하세요."
            case .session: "Mac 세션을 확인할 수 없어 D200 연결을 종료했습니다."
            case .sleep: "Mac 잠자기로 D200 연결을 종료했습니다."
            case .officialApp: "Ulanzi Studio를 종료한 뒤 다시 연결하세요."
            case .serviceMissing: "D200 도우미를 먼저 등록하세요."
            case .serviceApproval: "시스템 설정 > 일반 > 로그인 항목에서 D200 도우미를 허용하세요."
            case .helperRefused: "D200 도우미가 기기를 보호하지 못했습니다. 다시 시도하세요."
            case .helperLost: "D200 도우미 연결이 끊겼습니다. 기본 매크로가 동작할 수 있습니다."
            case .notFound: "D200을 찾을 수 없습니다. 한 대만 연결했는지 확인하세요."
            case .replaced: "연결 중 기기가 바뀌었습니다. 직접 다시 연결하세요."
            case .unplugged: "D200 USB 연결이 분리되었습니다."
            case .usb: "D200 USB 통신 오류로 연결을 종료했습니다."
            case .timeout: "D200이 제한 시간 안에 응답하지 않았습니다."
            case .screen: "D200 화면을 만들지 못했습니다."
            case .unclosed: "USB 반납을 확인하지 못했습니다. 기기를 분리하고 ColaDeck을 다시 실행하세요."
            case .monitoringRequired: "Guard의 입력 모니터링 허용을 확인하지 못했습니다."
            case .monitoringUnavailable: "Guard의 입력 모니터링 상태를 조회할 수 없습니다. 도우미 등록과 버전을 확인하세요."
            case .keyboardBusy: "다른 프로그램이 D200 키보드를 사용하고 있습니다."
            case .helperDenied: "macOS가 D200 키보드 열기를 거부했습니다. 입력 모니터링 설정을 확인하세요."
            }
        }

        /// A removal often shows up as one of these first.
        fileprivate var mayBeRemoval: Bool { [.helperLost, .usb, .timeout].contains(self) }
    }

    /// Turns raw key reports into whole presses. Reports are tracked even while they do not count,
    /// so a key held across a lock needs a release and a new press.
    struct KeyPairs {
        private var held = Set<Int>()
        private var counted = Set<Int>()
        private(set) var isArmed = false

        mutating func arm() { isArmed = true }
        mutating func disarm() {
            isArmed = false
            counted.removeAll()
        }

        /// Whether the report counts. A release counts only after its own press did.
        mutating func accept(_ key: Int, down: Bool) -> Bool {
            guard (0..<D200Controller.keyCount).contains(key) else { return false }
            guard down else {
                held.remove(key)
                return counted.remove(key) != nil
            }
            guard held.insert(key).inserted, isArmed else { return false }
            counted.insert(key)
            return true
        }
    }

    private enum Content: Equatable {
        case black
        case page([DeviceFace?])
    }

    private struct Frame {
        let content: Content
        let images: [Data]?
        let epoch: Int
    }

    private enum Phase { case preparing, opening, running, closing, finished }

    @MainActor
    private final class Connection {
        weak var owner: D200Controller?
        /// Set only for a recovery, which must not open any other device.
        let expected: DeckIdentity?
        var identity: DeckIdentity?
        var phase = Phase.preparing
        var end = End.user
        var lockedDuringPreparation = false
        var isClean = true

        var lease: Lease?
        var mayHoldGuard = false
        var expiry: TimeInterval = 0
        var link: Link?

        var locked = false
        /// Changes with every lock and unlock. A frame from an earlier epoch proves nothing.
        var epoch = 0
        var black = Data()
        var wanted: [DeviceFace?]?
        var rejected: [DeviceFace?]?
        var shown: Content?
        var shownImages: [Data]?
        var sending: Frame?
        var activity: TimeInterval = 0
        /// When the first page was shown.
        var usedSince: TimeInterval?

        var pairs = KeyPairs()
        var lastPress: Int?
        var lastRelease: Int?
        var guardUnconfirmed = false
        var ticks = 0
        var requests = 0

        var renewing: Task<Void, Never>?
        var monitoring: Task<Void, Never>?
        var encoding: Task<Void, Never>?
        var closing: Task<Void, Never>?

        init(owner: D200Controller, expected: DeckIdentity?) {
            self.owner = owner
            self.expected = expected
        }
    }

    private enum Outcome: Equatable {
        case done, failed, timedOut, helper(DeckGuardError)
        var code: Int {
            switch self {
            case .done: 0
            case .failed: -1
            case .timedOut: -2
            case .helper(let error): error.rawValue
            }
        }
    }

    @MainActor
    private final class Once {
        private var continuation: CheckedContinuation<Outcome, Never>?
        init(_ continuation: CheckedContinuation<Outcome, Never>) { self.continuation = continuation }
        func finish(_ outcome: Outcome) {
            continuation?.resume(returning: outcome)
            continuation = nil
        }
    }

    var onHidden: (() -> Void)?
    /// Called at most once per `connect()`, after the cleanup, if macOS refused to open the keyboard.
    /// Never called for a recovery or an attempt that something else ended.
    var onPermissionDenied: (() -> Void)?
    let diagnostics: D200Diagnostics
    @Published private(set) var status = End.user.text
    @Published private(set) var connected = false
    @Published private(set) var busy = false
    @Published private(set) var serviceStatus: SMAppService.Status = .notRegistered
    /// Off at every launch. Switching it off also ends a recovery that is waiting.
    @Published var autoRecover = false {
        didSet {
            guard oldValue, !autoRecover else { return }
            cancelRecovery(showing: "D200 자동 복구를 껐습니다.")
            if let target = connection, target.expected != nil, target.usedSince == nil { stop(target, .user) }
        }
    }

    private let environment: Environment
    private var editor: EditorModel?
    private var faces: (@MainActor () -> [DeviceFace?])?
    private var connection: Connection?
    /// Its close was never confirmed. Nothing may open the device again until it is.
    private var unclosed: Connection?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var attempt = 0
    private var changingService = false
    private var quitting = false
    private var asleep = false
    /// The registry can still say "unlocked" for a moment after the lock notice.
    private var lockedUntil: TimeInterval?
    private var recovering: Task<Void, Never>?
    private var recoveryOpened = 0
    private var stopObserving: (@MainActor () -> Void)?

    convenience init() { self.init(environment: .live()) }

    init(environment: Environment, diagnostics: D200Diagnostics = D200Diagnostics()) {
        self.environment = environment
        self.diagnostics = diagnostics
    }

    // MARK: Commands

    func configure(editor: EditorModel, faces: @escaping @MainActor () -> [DeviceFace?]) {
        self.editor = editor
        self.faces = faces
        if stopObserving == nil, !quitting {
            stopObserving = environment.observe { [weak self] in self?.receive($0) }
        }
        refreshService()
    }

    func connect() {
        guard connection == nil, !changingService, !quitting else { return }
        cancelRecovery()
        // The user is at the Mac, even if the wake notice went missing.
        asleep = false
        recoveryOpened = 0
        begin(expected: nil)
    }

    /// Also cancels an attempt or a recovery that is still on its way.
    func disconnect() {
        cancelRecovery(showing: End.user.text)
        if let connection { stop(connection, .user) }
    }

    func registerHelper() {
        guard !changingService, !quitting, connection == nil else { return }
        cancelRecovery()
        changeService("D200 도우미 등록 중…") { [environment] in
            var failed = false
            do { try await environment.register() } catch { failed = true }
            // macOS can report an error although only the approval is missing.
            switch environment.serviceStatus() {
            case .enabled: return "D200 도우미를 사용할 수 있습니다."
            case .requiresApproval: return End.serviceApproval.text
            default: return failed ? "D200 도우미를 등록하지 못했습니다." : End.serviceMissing.text
            }
        }
    }

    /// Ends the connection first and unregisters only after USB was returned.
    func removeHelper() {
        guard !changingService, !quitting else { return }
        cancelRecovery()
        changeService("D200 도우미 제거 중…") { [weak self, environment] in
            guard let self else { return "" }
            if let connection { stop(connection, .user) }
            await idle()
            guard unclosed == nil else { return End.unclosed.text }
            do { try await environment.unregister() } catch { return "D200 도우미를 제거하지 못했습니다." }
            return "D200 도우미를 제거했습니다."
        }
    }

    func refreshService() {
        let latest = environment.serviceStatus()
        if latest != serviceStatus {
            serviceStatus = latest
            diagnostics.record(.service, latest.rawValue)
        }
        if latest != .enabled, let connection { stop(connection, .helperLost) }
    }

    /// Returns once USB and the guard were given back, or their time limits have passed.
    func shutdown() async {
        quitting = true
        cancelRecovery()
        if let connection { stop(connection, .quitting) }
        await idle()
        stopObserving?()
        stopObserving = nil
    }

    private func changeService(_ text: String, _ work: @escaping @MainActor () async -> String) {
        changingService = true
        status = text
        refreshFlags()
        Task {
            // Lets the UI show the state before a call that may block.
            await Task.yield()
            let result = await work()
            changingService = false
            refreshService()
            status = result
            refreshFlags()
        }
    }

    private func idle() async {
        guard connection != nil else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    // MARK: Conditions

    private func console() -> ConsoleSession {
        let current = environment.session()
        if current == .unlocked, let lockedUntil, environment.now() < lockedUntil { return .locked }
        return current
    }

    private var boardIsUsable: Bool {
        guard let editor else { return false }
        return editor.diagnostic == nil && !editor.isProtected
    }

    /// Why no device may be opened now.
    private func obstacle() -> End? {
        if quitting { return .quitting }
        if unclosed != nil { return .unclosed }
        guard let editor, faces != nil, editor.grid == .d200 else { return .unready }
        if asleep { return .sleep }
        switch console() {
        case .unlocked: break
        case .locked: return .locked
        case .unknown: return .session
        }
        guard boardIsUsable else { return .board }
        if environment.officialApp() { return .officialApp }
        serviceStatus = environment.serviceStatus()
        switch serviceStatus {
        case .enabled: return nil
        case .requiresApproval: return .serviceApproval
        default: return .serviceMissing
        }
    }

    var canDisconnect: Bool {
        recovering != nil || connection.map { $0.phase != .closing && $0.phase != .finished } == true
    }

    private func refreshFlags() {
        let isConnected = connection?.phase == .running
        let isBusy = changingService || recovering != nil
            || connection.map { $0.phase != .running || $0.usedSince == nil } ?? false
        if connected != isConnected { connected = isConnected }
        if busy != isBusy { busy = isBusy }
    }

    // MARK: Opening

    private func begin(expected: DeckIdentity?) {
        if let reason = obstacle() {
            diagnostics.record(.rejected)
            status = reason.text
            refreshFlags()
            return
        }
        attempt += 1
        diagnostics.record(.attempt, attempt)
        diagnostics.record(.service, serviceStatus.rawValue)
        let next = Connection(owner: self, expected: expected)
        connection = next
        status = expected == nil ? "D200 연결 준비 중…" : "D200 다시 연결 중…"
        refreshFlags()
        Task {
            if let failure = await open(next), next.phase == .preparing { next.end = failure }
            // A stop during the preparation leaves the cleanup to this task.
            if next.link == nil { await finish(next) }
        }
    }

    /// Returns why no link was made. `stop` may have ended the connection during any wait.
    private func open(_ target: Connection) async -> End? {
        let archive = environment.archive
        guard let images = environment.render(Array(repeating: nil, count: Self.keyCount)),
              let black = await Task.detached(operation: { archive(images) }).value else { return .screen }
        target.black = black
        guard target.phase == .preparing else { return nil }

        guard let before = await discover() else { return .notFound }
        guard target.phase == .preparing else { return nil }
        if let expected = target.expected, before.identity != expected { return .replaced }
        target.identity = before.identity

        // An open may trigger a system consent check. Query Guard before attempting a lease.
        // The app's own permission is not evidence for or against the daemon's access.
        let access = await environment.access.guardStatus()
        guard target.phase == .preparing else { return nil }
        if let reason = obstacle() { return reason }
        diagnostics.record(.appAccess, environment.access.appStatus().rawValue)
        diagnostics.record(.guardAccess, access.rawValue)
        switch access {
        case .unavailable: return .monitoringUnavailable
        case .unknown, .denied: return .monitoringRequired
        case .granted: break
        }

        let lease = environment.makeLease { [weak target] in
            guard let target else { return }
            target.owner?.lose(target)
        }
        target.lease = lease
        // Even an attempt that seems to fail may have taken the guard.
        target.mayHoldGuard = true
        let acquired = await limited(Self.acquireLimit, { try await lease.acquire(before.parentID) })
        diagnostics.record(.lease, acquired.code)
        if acquired == .done { diagnostics.record(.keyboardOpen, 0) }
        guard acquired == .done else {
            // A definitive refusal leaves no lease to release. Timeouts, an invalid reply
            // or a failed close still require the normal cleanup and warning path.
            if case .helper(let error) = acquired {
                switch error {
                case .versionMismatch, .wrongSession, .busy, .notOwner, .deviceNotFound,
                     .deviceAmbiguous, .deviceMismatch, .deviceChanged, .registryFailed,
                     .notPermitted, .notPrivileged, .monitoringRequired, .exclusiveAccess, .openFailed, .deviceGone, .untrustedSignature, .notEnabled:
                    target.mayHoldGuard = false
                default: break
                }
            }
            switch acquired {
            case .helper(.notPermitted), .helper(.notPrivileged): return .helperDenied
            case .helper(.exclusiveAccess): return .keyboardBusy
            case .helper(.monitoringRequired): return .monitoringRequired
            default: return .helperRefused
            }
        }
        guard target.phase == .preparing else { return nil }

        guard let after = await discover() else { return .unplugged }
        guard target.phase == .preparing else { return nil }
        guard after.parentID == before.parentID, after.identity == before.identity else { return .replaced }

        // Acquiring may have taken a while. Only a renewal tells how long the guard lasts from here.
        let asked = environment.now()
        guard await limited(Self.releaseLimit, { try await lease.renew() }) == .done else { return .helperLost }
        guard target.phase == .preparing else { return nil }
        if let reason = obstacle() { return reason }

        let link = environment.makeLink(after.consumerID) { event in
            let queuedAt = ProcessInfo.processInfo.systemUptime
            // The main queue keeps the order of the events; separate tasks would not promise that.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let owner = target.owner else { return }
                    if target === owner.connection {
                        let ms = Int((ProcessInfo.processInfo.systemUptime - queuedAt) * 1000)
                        switch event {
                        case .key: break // never timestamp individual keys
                        default: if ms >= 10 { owner.diagnostics.record(.queue, ms) }
                        }
                    }
                    owner.receive(event, from: target)
                }
            }
        }
        target.link = link
        target.phase = .opening
        target.activity = environment.now()
        authorize(target, since: asked)
        link.start()
        target.renewing = Task { [weak self] in await self?.keepGuard(target) }
        target.monitoring = Task { [weak self] in await self?.monitor(target) }
        return nil
    }

    private func discover() async -> Found? {
        let discover = environment.discover
        return await Task.detached { try? discover() }.value
    }

    /// Never waits longer than the limit, even for work that ignores cancellation.
    private func limited(_ seconds: TimeInterval, _ work: @escaping @MainActor () async throws -> Void) async -> Outcome {
        let pause = environment.pause
        return await withCheckedContinuation { continuation in
            let once = Once(continuation)
            let operation = Task { @MainActor in
                do {
                    try await work()
                    once.finish(.done)
                } catch let failure as D200OpenFailure {
                    if !Task.isCancelled {
                        self.diagnostics.record(.keyboardOpen, Int(failure.status))
                    }
                    once.finish(.helper(failure.reason))
                } catch let error as DeckGuardError {
                    once.finish(.helper(error))
                } catch {
                    once.finish(.failed)
                }
            }
            let timer = Task { @MainActor in
                do { try await pause(seconds) } catch { return }
                operation.cancel()
                once.finish(.timedOut)
            }
            Task { @MainActor in
                await operation.value
                timer.cancel()
            }
        }
    }

    // MARK: Guard

    private func authorize(_ target: Connection, since asked: TimeInterval) {
        target.expiry = asked + Self.authorization
        target.link?.authorize(target.expiry)
    }

    /// Goes on while closing, so the guard outlasts the consumer. The link gets no more time then.
    private func keepGuard(_ target: Connection) async {
        while !Task.isCancelled {
            do { try await environment.pause(Self.renewal) } catch { return }
            guard target.phase != .finished, let lease = target.lease else { return }
            let asked = environment.now()
            do {
                try await lease.renew()
            } catch {
                if !Task.isCancelled { lose(target) }
                return
            }
            guard !Task.isCancelled else { return }
            if target.phase == .opening || target.phase == .running {
                guard environment.now() < target.expiry else { return lose(target) }
                authorize(target, since: asked)
            }
        }
    }

    private func lose(_ target: Connection) {
        guard target === connection, target.phase != .closing, target.phase != .finished else { return }
        stop(target, .helperLost)
    }

    // MARK: Watching

    private func monitor(_ target: Connection) async {
        while !Task.isCancelled {
            do { try await environment.pause(Self.polling) } catch { return }
            inspect(target)
            guard target.phase == .opening || target.phase == .running else { return }
            sample(target)
        }
    }

    private func inspect(_ target: Connection) {
        guard target === connection, target.phase == .opening || target.phase == .running else { return }
        let now = environment.now()
        // Does not rely on the renewal, which may hang.
        if now >= target.expiry { return stop(target, .helperLost) }
        switch console() {
        case .unknown: return stop(target, .session)
        case .locked: setLocked(target, true)
        case .unlocked: setLocked(target, false)
        }
        guard boardIsUsable else { return stop(target, .board) }
        if environment.officialApp() { return stop(target, .officialApp) }
        target.ticks += 1
        if target.ticks % 4 == 0 {
            refreshService()
            guard target.phase == .opening || target.phase == .running else { return }
        }
        let isOpening = target.phase == .opening
        let isWaiting = isOpening || target.sending != nil
        if isWaiting, now - target.activity > (isOpening ? Self.openLimit : Self.frameLimit) {
            stop(target, .timeout)
        }
    }

    private func receive(_ notice: Notice) {
        switch notice {
        case .locked:
            if connection?.phase == .preparing { connection?.lockedDuringPreparation = true }
            lockedUntil = environment.now() + 2
            if let connection { inspect(connection) }
        case .unlocked:
            lockedUntil = nil
            if let connection { inspect(connection) }
        case .leaving:
            cancelRecovery(showing: End.session.text)
            if let connection { stop(connection, .session) }
        case .sleeping:
            asleep = true
            if let connection { stop(connection, .sleep) }
        case .waking:
            asleep = false
        }
    }

    private func setLocked(_ target: Connection, _ locked: Bool) {
        guard target.locked != locked else { return }
        target.locked = locked
        if locked {
            onHidden?()
            // Never let an unclaimed ordinary frame start after the lock. An in-flight ZIP
            // must finish as one transaction before the black page can follow it.
            if target.link?.discardPending() == true { target.sending = nil }
        }
        target.epoch += 1
        target.encoding?.cancel()
        target.encoding = nil
        target.pairs.disarm()
        target.lastPress = nil
        target.lastRelease = nil
        target.shownImages = nil
        target.rejected = nil
        target.wanted = nil
        diagnostics.record(.lock, locked ? 1 : 0)
        if locked { pump(target) } else { sample(target) }
        describe(target)
    }

    // MARK: Screen

    private func sample(_ target: Connection) {
        guard target.phase == .running, !target.locked, let faces else { return }
        target.wanted = faces()
        if let rejected = target.rejected, rejected != target.wanted {
            target.rejected = nil
            describe(target)
        }
        pump(target)
    }

    /// One frame at a time. Whatever changes meanwhile is replaced by the latest page.
    private func pump(_ target: Connection) {
        guard target === connection, target.phase == .running, target.sending == nil else { return }
        if target.locked {
            if target.shown != .black { submit(Frame(content: .black, images: nil, epoch: target.epoch), target.black, target) }
            return
        }
        guard target.encoding == nil, let page = target.wanted, target.shown != .page(page),
              target.rejected != page else { return }
        guard page.count == Self.keyCount, let images = environment.render(page) else {
            return reject(page, target)
        }
        // Not every difference between faces is visible.
        if images == target.shownImages {
            target.shown = .page(page)
            return
        }
        let frame = Frame(content: .page(page), images: images, epoch: target.epoch)
        let archive = environment.archive
        target.encoding = Task { [weak self] in
            let zip = await Task.detached { archive(images) }.value
            // After a lock, `encoding` may already belong to a newer page.
            guard let self, !Task.isCancelled, target.epoch == frame.epoch else { return }
            target.encoding = nil
            // The session may have changed since the last check.
            inspect(target)
            guard target === connection, target.phase == .running, target.epoch == frame.epoch,
                  !target.locked else { return }
            guard target.wanted == page else { return pump(target) }
            guard let zip else { return reject(page, target) }
            submit(frame, zip, target)
        }
    }

    private func submit(_ frame: Frame, _ zip: Data, _ target: Connection) {
        target.pairs.disarm()
        target.sending = frame
        describe(target)
        target.requests += 1
        target.activity = environment.now()
        diagnostics.record(.send, target.requests)
        target.link?.submit(zip)
    }

    /// Keeps the last page that worked. Without one, there is nothing to verify.
    private func reject(_ page: [DeviceFace?], _ target: Connection) {
        diagnostics.record(.rejected)
        target.rejected = page
        if target.usedSince == nil { return stop(target, .screen) }
        describe(target)
    }

    private func frameShown(_ target: Connection) {
        guard let frame = target.sending else { return }
        target.sending = nil
        diagnostics.record(.receive)
        diagnostics.record(.screen)
        if frame.epoch == target.epoch {
            target.shown = frame.content
            target.shownImages = frame.images
            if frame.content != .black {
                target.pairs.arm()
                if target.usedSince == nil { target.usedSince = environment.now() }
            }
        } else {
            // From before a lock or unlock. Input has to wait for a frame that was made after it.
            target.shown = nil
            target.shownImages = nil
        }
        refreshFlags()
        describe(target)
        pump(target)
    }

    private func describe(_ target: Connection) {
        guard target === connection, target.phase == .opening || target.phase == .running else { return }
        let text: String
        if target.locked {
            text = target.shown == .black ? "Mac 잠금 · 검은 화면 전송 후 응답을 받았습니다. 실제 표시는 확인할 수 없습니다." : "Mac 잠금 · D200 화면을 끄는 중…"
        } else if target.phase == .opening {
            text = "D200 응답 대기 중…"
        } else if target.rejected != nil {
            text = "D200 연결됨 · 새 화면을 만들지 못해 이전 화면을 유지합니다."
        } else if !target.pairs.isArmed {
            text = "D200 화면 전송 중…"
        } else {
            let press = target.lastPress.map { "\($0 + 1)번" } ?? "없음"
            let release = target.lastRelease.map { "\($0 + 1)번" } ?? "없음"
            text = "D200 연결됨 · 입력 확인 전용 · 마지막 누름 \(press) · 마지막 뗌 \(release)"
        }
        if status != text { status = text }
    }

    // MARK: Transport events

    /// The device is gone, as opposed to a failed transfer. The codes may arrive sign-extended.
    nonisolated static func isRemoval(_ code: Int) -> Bool {
        switch UInt32(truncatingIfNeeded: code) {
        case UInt32(D200Fault.removed.code), 0x1000_0003, // MACH_SEND_INVALID_DEST: the driver's port died with the device.
             0xE000_02C0, // kIOReturnNoDevice
             0xE000_02D9: // kIOReturnNotAttached
            true
        default: false
        }
    }

    private func receive(_ event: D200Transport.Event, from target: Connection) {
        if target === unclosed {
            if case .closed(let code) = event { closedLate(target, code) }
            return
        }
        guard target === connection, target.phase != .finished else { return }
        switch event {
        case .closed(let code): return closed(target, code)
        case .failed(let code):
            diagnostics.record(.error, Int(Int32(truncatingIfNeeded: code)))
            if Self.isRemoval(code) {
                if target.phase == .closing {
                    if target.end.mayBeRemoval { target.end = .unplugged }
                } else {
                    stop(target, .unplugged)
                }
            } else {
                stop(target, .usb)
            }
            return
        default: break
        }

        guard target.phase == .opening || target.phase == .running else { return }
        switch event {
        case .open:
            diagnostics.record(.usbOpen)
            target.activity = environment.now()
            describe(target)
        case .info:
            diagnostics.record(.info)
            run(target)
        case .progress(let sent, let total):
            if sent == 1 { diagnostics.record(.reports, total) }
            if sent == total || sent.isMultiple(of: 16) { diagnostics.record(.progress, sent) }
            target.activity = environment.now()
        case .ready:
            run(target)
            frameShown(target)
        case .key(let key, let down):
            inspect(target)
            guard target.phase == .running else { return }
            guard target.pairs.accept(key, down: down) else {
                diagnostics.record(.keyRejected)
                return
            }
            if down {
                diagnostics.record(.keySummary)
                target.lastPress = key
            } else { target.lastRelease = key }
            describe(target)
        case .keepalive(let delay):
            diagnostics.record(.keepalive, delay)
        case .failed, .closed:
            break
        }
    }

    private func run(_ target: Connection) {
        guard target.phase == .opening else { return }
        target.phase = .running
        target.activity = environment.now()
        refreshFlags()
        describe(target)
        inspect(target)
        if target.locked { pump(target) } else { sample(target) }
    }

    // MARK: Closing

    /// The consumer closes first. The guard is released only after that was confirmed.
    private func stop(_ target: Connection, _ reason: End) {
        guard target === connection, target.phase != .finished else { return }
        guard target.phase != .closing else {
            // A decision of the user or a change of the user must also prevent a recovery.
            if [.user, .quitting, .session].contains(reason) { target.end = reason }
            return
        }
        onHidden?()
        target.end = reason
        target.phase = .closing
        target.monitoring?.cancel()
        target.encoding?.cancel()
        target.pairs.disarm()
        target.sending = nil
        target.wanted = nil
        status = "D200 연결 정리 중…"
        refreshFlags()
        guard let link = target.link else { return }
        link.stop()
        target.closing = Task { [weak self, environment] in
            do { try await environment.pause(Self.closeLimit) } catch { return }
            await self?.closeTimedOut(target)
        }
    }

    private func closed(_ target: Connection, _ code: Int) {
        let removed = Self.isRemoval(code)
        if target.phase != .closing {
            target.end = removed ? .unplugged : .usb
            target.phase = .closing
            refreshFlags()
        } else if removed, target.end.mayBeRemoval {
            target.end = .unplugged
        }
        target.isClean = code == 0 || removed
        diagnostics.record(.close, Int(Int32(truncatingIfNeeded: code)))
        Task { await finish(target) }
    }

    private func closeTimedOut(_ target: Connection) async {
        guard target === connection, target.phase == .closing else { return }
        diagnostics.record(.timeout)
        target.isClean = false
        unclosed = target
        await finish(target)
    }

    /// Without the confirmation, the guard was left to expire by itself.
    private func releaseGuard(_ target: Connection, _ lease: Lease) async {
        let result = await limited(Self.releaseLimit, lease.release)
        diagnostics.record(.release, result.code)
        if result == .helper(.deviceGone) {
            if target.end.mayBeRemoval { target.end = .unplugged }
        } else if result != .done {
            target.guardUnconfirmed = true
        }
    }

    private func closedLate(_ target: Connection, _ code: Int) {
        diagnostics.record(.close, Int(Int32(truncatingIfNeeded: code)))
        guard target.mayHoldGuard, let lease = target.lease else { return }
        target.mayHoldGuard = false
        Task {
            await releaseGuard(target, lease)
            target.link = nil
            target.lease = nil
            guard (code == 0 || Self.isRemoval(code)), !target.guardUnconfirmed else { return }
            unclosed = nil
            if connection == nil, !changingService { status = target.end.text }
        }
    }

    private func finish(_ target: Connection) async {
        guard target === connection, target.phase != .finished else { return }
        onHidden?()
        target.phase = .finished
        target.renewing?.cancel()
        target.monitoring?.cancel()
        target.encoding?.cancel()
        target.closing?.cancel()
        summarize(target)

        if unclosed !== target {
            if target.mayHoldGuard, let lease = target.lease {
                await releaseGuard(target, lease)
            }
            target.link = nil
            target.lease = nil
        }
        connection = nil
        if unclosed === target {
            status = End.unclosed.text
        } else {
            status = target.isClean ? target.end.text : "\(target.end.text) USB 닫기 중 오류가 있었습니다."
            if target.locked, target.shown != .black { status += " 이전 화면이 남아 있을 수 있습니다." }
            if target.guardUnconfirmed {
                status += " 도우미 해제 미확인 · 기본 매크로에 주의하세요."
            } else {
                recover(after: target)
            }
        }
        refreshFlags()
        let waiting = waiters
        waiters = []
        waiting.forEach { $0.resume() }
        if mayExplainDenial(of: target) { onPermissionDenied?() }
    }

    /// The Mac may have been locked, put to sleep or told to quit while the helper was still answering.
    private func mayExplainDenial(of target: Connection) -> Bool {
        (target.end == .helperDenied || target.end == .monitoringRequired) && target.expected == nil && !target.lockedDuringPreparation
            && !quitting && !changingService && !asleep && connection == nil
            && console() == .unlocked && environment.serviceStatus() == .enabled
    }

    /// Only categories and numeric results. No individual key is logged.
    private func summarize(_ target: Connection) {
        diagnostics.record(.ending, target.end.rawValue)
        switch target.end {
        case .user, .quitting: break
        case .unplugged: diagnostics.record(.unplug)
        case .helperLost, .helperRefused: diagnostics.record(.helperLost)
        case .timeout: diagnostics.record(.timeout)
        case .usb, .screen, .unclosed: diagnostics.record(.error)
        case .session, .sleep, .locked: diagnostics.record(.lock)
        default: diagnostics.record(.rejected)
        }

    }

    // MARK: Recovery

    private func recover(after target: Connection) {
        guard autoRecover, !quitting, !changingService, target.isClean,
              target.end == .unplugged || target.end == .sleep,
              target.usedSince != nil || target.expected != nil else { return }
        guard let identity = target.expected ?? target.identity else {
            status = "\(target.end.text) 같은 기기인지 확인할 수 없어 자동 복구하지 않습니다."
            return
        }
        if let since = target.usedSince, environment.now() - since >= Self.stableUse { recoveryOpened = 0 }
        guard recoveryOpened < Self.recoveryOpens else {
            status = "자동 복구 횟수를 모두 사용했습니다. 직접 연결하세요."
            return
        }
        status = "\(target.end.text) 같은 기기를 기다리는 중…"
        recovering = Task { [weak self] in await self?.waitForDevice(identity) }
    }

    private func waitForDevice(_ identity: DeckIdentity) async {
        var spent: TimeInterval = 0
        var seen: UInt64?
        while !Task.isCancelled {
            do { try await environment.pause(1) } catch { return }
            guard !Task.isCancelled else { return }
            // Neither sleep nor a locked Mac uses up the time, and nothing looks for USB meanwhile.
            guard !asleep, console() == .unlocked else {
                seen = nil
                continue
            }
            if let reason = obstacle() { return endRecovery(reason.text) }
            spent += 1
            guard spent <= Self.recoveryLimit else {
                return endRecovery("제한 시간 안에 D200을 찾지 못했습니다. 직접 연결하세요.")
            }
            let found = await discover()
            guard !Task.isCancelled else { return }
            guard let found else {
                seen = nil
                continue
            }
            guard found.identity == identity else { return endRecovery(End.replaced.text) }
            // The same connection has to be there twice in a row.
            guard seen == found.parentID else {
                seen = found.parentID
                continue
            }
            recovering = nil
            recoveryOpened += 1
            diagnostics.record(.reconnect, recoveryOpened)
            return begin(expected: identity)
        }
    }

    private func endRecovery(_ text: String) {
        recovering = nil
        status = text
        refreshFlags()
    }

    private func cancelRecovery(showing text: String? = nil) {
        guard let recovering else { return }
        recovering.cancel()
        self.recovering = nil
        if let text { status = text }
        refreshFlags()
    }
}

// MARK: - Real dependencies

extension D200Controller.Environment {
    @MainActor
    static func live() -> Self {
        Self(
            now: { ProcessInfo.processInfo.systemUptime },
            session: { ConsoleSession.current() },
            officialApp: {
                NSWorkspace.shared.runningApplications.contains {
                    D200Controller.isOfficialApp(identifier: $0.bundleIdentifier, name: $0.localizedName)
                }
            },
            access: .live(),
            serviceStatus: { D200GuardClient.service.status },
            register: { try D200GuardClient.service.register() },
            unregister: {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    D200GuardClient.service.unregister(completionHandler: { @Sendable error in
                        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                    })
                }
            },
            discover: {
                let pair = try D200Pair.discover()
                return D200Controller.Found(parentID: pair.parentID, consumerID: pair.consumerID,
                                            identity: pair.serial.flatMap { DeckIdentity($0) })
            },
            makeLease: { onLoss in
                let client = D200GuardClient()
                client.onLoss = { onLoss() }
                return D200Controller.Lease(acquire: { try await client.acquire(parentID: $0) },
                                            renew: { try await client.renew() },
                                            release: { try await client.releaseConfirmed() })
            },
            makeLink: { consumerID, event in
                let transport = D200Transport(consumerID: consumerID, event: event)
                return D200Controller.Link(start: { transport.start() }, submit: { transport.submit($0) },
                                           stop: { transport.stop() }, authorize: { transport.authorize(until: $0) },
                                           discardPending: { transport.discardPending() })
            },
            render: { D200Page.render($0) },
            archive: { D200Page.archive($0) },
            pause: { try await Task.sleep(for: .seconds($0), tolerance: .milliseconds(50)) },
            observe: { handler in
                let observer = D200SessionObserver(handler)
                return { observer.invalidate() }
            })
    }
}

extension D200Controller {
    /// The bundle identifier of Ulanzi Studio differs between releases, so its name counts, too.
    nonisolated static func isOfficialApp(identifier: String?, name: String?) -> Bool {
        if let identifier = identifier?.lowercased(),
           identifier == "com.ulanzi" || identifier.hasPrefix("com.ulanzi.") { return true }
        let name = (name ?? "").lowercased().filter { !$0.isWhitespace }
        return name.hasPrefix("ulanzistudio") || name.hasPrefix("ulanzideck")
    }
}

@MainActor
private final class D200SessionObserver: NSObject {
    private let handler: @MainActor (D200Controller.Notice) -> Void

    init(_ handler: @escaping @MainActor (D200Controller.Notice) -> Void) {
        self.handler = handler
        super.init()
        let center = NSWorkspace.shared.notificationCenter
        for (name, action) in [(NSWorkspace.willSleepNotification, #selector(sleeping)),
                               (NSWorkspace.didWakeNotification, #selector(waking)),
                               (NSWorkspace.sessionDidResignActiveNotification, #selector(leaving))] {
            center.addObserver(self, selector: action, name: name, object: nil)
        }
        for (name, action) in [("com.apple.screenIsLocked", #selector(locked)),
                               ("com.apple.screenIsUnlocked", #selector(unlocked))] {
            DistributedNotificationCenter.default().addObserver(
                self, selector: action, name: Notification.Name(name), object: nil,
                suspensionBehavior: .deliverImmediately)
        }
    }

    func invalidate() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    @objc private func sleeping() { handler(.sleeping) }
    @objc private func waking() { handler(.waking) }
    @objc private func leaving() { handler(.leaving) }
    @objc private func locked() { handler(.locked) }
    @objc private func unlocked() { handler(.unlocked) }
}

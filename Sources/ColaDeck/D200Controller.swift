import AppKit
import Combine
import DeckCore
import DeckGuardShared
import Foundation
import ServiceManagement

/// Coordinates the helper's guard, the USB transport and the page shown on a D200.
/// It reports keys to its owner and runs no action itself. A connection is either for diagnosis or for normal
/// use, and stays so until it ends. Only normal use shows a page while the Mac is locked.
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
        /// Answered by `holding` with the same ID.
        var confirm: @MainActor (Int) -> Void = { _ in }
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
        /// Like `discover`, but for one of several devices, chosen by its parent ID.
        var find: @Sendable (UInt64) throws -> Found = { _ in throw DeckGuardError.deviceNotFound }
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
    /// Normal input and answers about a held key count only this long, measured in system uptime.
    static let inputLimit: TimeInterval = 0.5
    /// A held normal key counts only while the I/O thread is heard from this often. Its keepalive comes every
    /// 2 seconds. Renewing the lease does not prove that a release would still arrive.
    static let silenceLimit: TimeInterval = 3
    /// In normal use, a page on which only live values differ waits this long after the last one. No key works
    /// during a transfer, which takes more than 3 seconds.
    static let valueSpacing: TimeInterval = 10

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
        /// Only refuses to open. Losing the profile ends a connection like the user does.
        case unassigned

        var text: String {
            switch self {
            case .unassigned: "D200에 지정한 프로필이 없습니다."
            case .user, .quitting: "D200 연결 안 됨"
            case .unready: "D200 편집기를 준비하지 못했습니다."
            case .board: "D200에서 사용하는 프로필의 배치를 확인하세요."
            case .locked: "Mac 잠금을 푼 뒤 연결하세요."
            case .session: "Mac 세션을 확인할 수 없어 D200 연결을 종료했습니다."
            case .sleep: "Mac 잠자기로 D200 연결을 종료했습니다."
            case .officialApp: "Ulanzi Studio를 종료한 뒤 다시 연결하세요."
            case .serviceMissing: "D200 헬퍼를 먼저 등록하세요."
            case .serviceApproval: "시스템 설정 > 일반 > 로그인 항목에서 D200 헬퍼를 허용하세요."
            case .helperRefused: "D200 헬퍼가 기기를 보호하지 못했습니다. 다시 시도하세요."
            case .helperLost: "D200 헬퍼 연결이 끊겼습니다. 기본 매크로가 동작할 수 있습니다."
            case .notFound: "D200을 찾을 수 없습니다. 한 대만 연결했는지 확인하세요."
            case .replaced: "연결 중 기기가 바뀌었습니다. 직접 다시 연결하세요."
            case .unplugged: "D200 USB 연결이 분리되었습니다."
            case .usb: "D200 USB 통신 오류로 연결을 종료했습니다."
            case .timeout: "D200이 제한 시간 안에 응답하지 않았습니다."
            case .screen: "D200 화면을 만들지 못했습니다."
            case .unclosed: "USB 반납을 확인하지 못했습니다. 기기를 분리하고 ColaDeck을 다시 실행하세요."
            case .monitoringRequired: "헬퍼의 입력 모니터링 허용을 확인하지 못했습니다."
            case .monitoringUnavailable: "헬퍼의 입력 모니터링 상태를 조회할 수 없습니다. 헬퍼 등록과 버전을 확인하세요."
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
        private(set) var held = Set<Int>()
        /// When each press that counts and is not released yet went down.
        private(set) var counted: [Int: TimeInterval] = [:]
        private(set) var isArmed = false

        mutating func arm() { isArmed = true }
        mutating func disarm() {
            isArmed = false
            drop()
        }

        /// Forgets the presses so far. Their releases do not count, but the next press does.
        mutating func drop() { counted.removeAll() }

        /// Whether the report counts. A release counts only after its own press did.
        mutating func accept(_ key: Int, down: Bool, at time: TimeInterval = 0) -> Bool {
            guard (0..<D200Controller.keyCount).contains(key) else { return false }
            guard down else {
                held.remove(key)
                return counted.removeValue(forKey: key) != nil
            }
            guard held.insert(key).inserted, isArmed else { return false }
            counted[key] = time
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
        /// What the keys meant when the page was drawn.
        var token: Int?
    }

    private enum Phase { case preparing, opening, running, closing, finished }

    private struct HoldCheck {
        let id: Int
        let key: Int
        let started: TimeInterval
        let asked: TimeInterval
        let completion: @MainActor (Bool) -> Void
    }

    @MainActor
    private final class Connection {
        weak var owner: D200Controller?
        /// For normal use, as opposed to diagnosis.
        let isNormal: Bool
        /// Made by the launch of the app instead of the user, so a denial must not open the permission notice.
        let isAutomatic: Bool
        /// Set only for a recovery, which must not open any other device.
        let expected: DeckIdentity?
        /// Set only if this very device was chosen. Nil stands for the only one attached.
        let parentID: UInt64?
        /// Set only if another device is opened together with this one.
        let preflight: D200Preflight?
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
        var wantedToken: Int?
        var shownToken: Int?
        var rejected: [DeviceFace?]?
        /// Nil from every lock and unlock until a frame made after it was shown.
        var shown: Content?
        var shownImages: [Data]?
        /// When the last transfer was answered.
        var shownAt: TimeInterval = 0
        var sending: Frame?
        var activity: TimeInterval = 0
        /// When the I/O thread sent its last event, as opposed to when that event was handled here.
        var heard: TimeInterval = 0
        /// When the first page was shown.
        var usedSince: TimeInterval?

        var pairs = KeyPairs()
        /// Normal input may have started something since the last lock, unlock or connection.
        var mayHaveInput = false
        var hold: HoldCheck?
        var holds = 0
        var lastPress: Int?
        var lastRelease: Int?
        var guardUnconfirmed = false
        var ticks = 0
        var requests = 0

        var renewing: Task<Void, Never>?
        var monitoring: Task<Void, Never>?
        var encoding: Task<Void, Never>?
        var closing: Task<Void, Never>?

        init(owner: D200Controller, isNormal: Bool, isAutomatic: Bool, expected: DeckIdentity?, parentID: UInt64?,
             preflight: D200Preflight?) {
            self.owner = owner
            self.isNormal = isNormal
            self.isAutomatic = isAutomatic
            self.expected = expected
            self.parentID = parentID
            self.preflight = preflight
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
    /// Never called for a launch, a recovery or an attempt that something else ended.
    var onPermissionDenied: (() -> Void)?
    /// Controls a second D200. It is returned together with this one, and always before the helper is removed.
    var companion: D200Controller? {
        didSet {
            // Whoever shows this controller also shows what is left of the pair.
            companionChanges = companion?.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        }
    }
    /// Gets the keys that are down after every report, even one that does not count, and an empty set at the end.
    /// Returns whether this device owns the input. Without it, this device always does.
    /// Not asked about normal input.
    var claim: (@MainActor (Set<Int>) -> Bool)?

    /// Gets a key, whether it went down, all keys that are down now, and the system uptime of its HID callback.
    /// Only for a connection made with `connectNormally`, and only while `normalInputReady`.
    var onNormalInput: (@MainActor (Int, Bool, Set<Int>, TimeInterval) -> Void)?
    /// The presses so far must not run anything anymore, and their releases will not be reported.
    /// Called synchronously when a connection ends, the Mac is locked or unlocked, a report arrives too late, the
    /// I/O thread falls silent during a press, or the token changes during a press. The last one can happen
    /// within `onNormalInput`, if that changes the page.
    var onNormalCancel: (@MainActor () -> Void)?
    /// What may be shown while the Mac is locked. Without it, or if it returns nil, the screen stays black.
    var normalLockedFaces: (@MainActor () -> [DeviceFace?])?
    /// Like the `token` of `configure`, but for the page of a locked Mac.
    var normalLockedToken: (@MainActor () -> Int)?
    let diagnostics: D200Diagnostics
    /// Of this very device, without the companion.
    @Published private(set) var ownStatus = End.user.text
    @Published private(set) var isOwnConnected = false
    @Published private var isOwnBusy = false
    /// These also tell when only the companion is left, so that the settings can still return it.
    /// Its own text stays in front, because it can hold a warning.
    private(set) var status: String {
        get {
            guard !isActive, !changingService, companion?.canDisconnect == true else { return ownStatus }
            return "\(ownStatus) · 다른 D200은 계속 사용 중"
        }
        set { ownStatus = newValue }
    }
    var connected: Bool { isOwnConnected || companion?.connected == true }
    var busy: Bool { isOwnBusy || companion?.busy == true }
    @Published private(set) var serviceStatus: SMAppService.Status = .notRegistered
    /// Belongs to this Mac and is not part of a backup. Separate from the MK.2 recovery and from connecting at launch.
    nonisolated static let autoRecoverKey = "reconnectD200AfterRemoval"
    /// Off until the user opts in. Kept across launches only with `defaults`. It never opens a device by itself,
    /// but only allows a recovery after a connection was lost. Switching it off also ends a recovery that is waiting.
    @Published var autoRecover = false {
        didSet {
            if oldValue != autoRecover { defaults?.set(autoRecover, forKey: Self.autoRecoverKey) }
            guard oldValue, !autoRecover else { return }
            cancelRecovery(showing: "D200 자동 복구를 껐습니다.")
            if let target = connection, target.expected != nil, target.usedSince == nil { stop(target, .user) }
        }
    }

    /// Whether this deck has a profile. Without one nothing is opened, and a connection, an attempt or a recovery
    /// ends at once. None of them comes back when a profile is assigned again.
    @Published var isAssigned = true {
        didSet {
            guard oldValue != isAssigned else { return }
            guard !isAssigned else {
                if ownStatus == End.unassigned.text { ownStatus = End.user.text }
                return
            }
            cancelRecovery(showing: End.user.text)
            guard let connection else { return }
            if connection.phase == .finished {
                // Still releasing the guard. A recovery or a permission notice must not follow.
                connection.end = .user
            } else {
                stop(connection, .user)
            }
        }
    }

    private let environment: Environment
    /// Where `autoRecover` is kept. Nil for every controller but the app's first one.
    private let defaults: UserDefaults?
    private var editor: EditorModel?
    private var faces: (@MainActor () -> [DeviceFace?])?
    private var token: @MainActor () -> Int = { 0 }
    private var press: (@MainActor (Int, Bool, Set<Int>) -> Void)?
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
    /// The purpose of the connection that `recovering` waits to open again.
    private var recoversNormally = false
    private var stopObserving: (@MainActor () -> Void)?
    private var companionChanges: AnyCancellable?

    /// The app's first controller, the only one that remembers `autoRecover`.
    convenience init() { self.init(environment: .live(), defaults: .standard) }

    init(environment: Environment, diagnostics: D200Diagnostics = D200Diagnostics(), defaults: UserDefaults? = nil) {
        self.environment = environment
        self.diagnostics = diagnostics
        self.defaults = defaults
        // Replaces the wrapper, so that reading the choice does not count as changing it.
        _autoRecover = Published(initialValue: defaults?.object(forKey: Self.autoRecoverKey) as? Bool ?? false)
    }

    // MARK: Commands

    /// `token` changes whenever a key may mean something else. `press` gets a key, whether it went down, and all
    /// keys that are down now, but only while the frame on the device was drawn for the current token.
    /// Only a connection for diagnosis calls `press`.
    func configure(editor: EditorModel, faces: @escaping @MainActor () -> [DeviceFace?],
                   token: @escaping @MainActor () -> Int = { 0 },
                   press: (@MainActor (Int, Bool, Set<Int>) -> Void)? = nil) {
        self.editor = editor
        self.faces = faces
        self.token = token
        self.press = press
        if stopObserving == nil, !quitting {
            stopObserving = environment.observe { [weak self] in self?.receive($0) }
        }
        refreshService()
    }

    /// Another profile is active on this deck. The connection and its guard stay as they are.
    func use(_ editor: EditorModel) {
        self.editor = editor
        refresh()
    }

    /// Draws a new page now instead of at the next poll.
    func refresh() {
        if let connection { sample(connection) }
    }

    /// Whether this very device is in use or waited for. Never includes the companion.
    var isActive: Bool { connection != nil || recovering != nil }

    /// Whether this very device may show a page now, as opposed to a black or closing screen.
    var isShowing: Bool { connection.map { $0.phase == .running && !$0.locked } ?? false }

    /// Whether the current connection, or the one a recovery is waiting for, is for normal use.
    var normalMode: Bool { connection?.isNormal ?? (recovering != nil && recoversNormally) }

    /// Whether the current connection is for normal use and treats the Mac as locked.
    var normalIsLocked: Bool { connection.map { $0.isNormal && $0.locked } ?? false }

    /// Whether a normal key may run something at this very moment. Checks everything anew and changes nothing.
    var normalInputReady: Bool {
        guard let connection else { return false }
        return isReady(connection)
    }

    /// For diagnosis. With `parentID`, opens only that device and never recovers it, because a replugged one
    /// gets a new ID. With `preflight`, takes no lease before the other device may take one, too.
    func connect(parentID: UInt64? = nil, preflight: D200Preflight? = nil) {
        request(parentID, normal: false, preflight)
    }

    /// For normal use, but otherwise like `connect`.
    func connectNormally(parentID: UInt64? = nil, preflight: D200Preflight? = nil) {
        request(parentID, normal: true, preflight)
    }

    /// Tries the only D200 once for normal use, as the user chose for the launch. A failure only changes the
    /// status: it shows no notice, registers no helper and is not tried again.
    func connectAtLaunch() {
        request(nil, normal: true, nil, automatic: true)
    }

    /// Asks whether the press reported at `started` is still down, alone, on the current page. The answer
    /// follows all reports that reached the Mac before it. Calls `completion` exactly once.
    func confirmHeld(key: Int, started: TimeInterval, _ completion: @escaping @MainActor (Bool) -> Void) {
        guard let target = connection, target.isNormal else { return completion(false) }
        inspect(target)
        guard isHeld(key, since: started, target), let link = target.link else { return completion(false) }
        let previous = target.hold
        target.holds += 1
        target.hold = HoldCheck(id: target.holds, key: key, started: started,
                                asked: ProcessInfo.processInfo.systemUptime, completion: completion)
        link.confirm(target.holds)
        previous?.completion(false)
    }

    private func request(_ parentID: UInt64?, normal: Bool, _ preflight: D200Preflight?, automatic: Bool = false) {
        guard connection == nil, !changingService, !quitting else { return }
        guard companion?.isActive != true else {
            status = "다른 D200을 사용 중입니다. 두 대 연결을 먼저 해제하세요."
            return
        }
        cancelRecovery()
        // The user is at the Mac, even if the wake notice went missing.
        if !automatic { asleep = false }
        recoveryOpened = 0
        begin(expected: nil, parentID: parentID, normal: normal, automatic: automatic, preflight: preflight)
    }

    /// Also cancels an attempt or a recovery that is still on its way.
    func disconnect() {
        companion?.disconnect()
        cancelRecovery(showing: End.user.text)
        if let connection { stop(connection, .user) }
    }

    func registerHelper() {
        guard !changingService, !quitting, connection == nil, companion?.isActive != true else { return }
        cancelRecovery()
        changeService("D200 헬퍼 등록 중…") { [environment] in
            var failed = false
            do { try await environment.register() } catch { failed = true }
            // macOS can report an error although only the approval is missing.
            switch environment.serviceStatus() {
            case .enabled: return "D200 헬퍼를 사용할 수 있습니다."
            case .requiresApproval: return End.serviceApproval.text
            default: return failed ? "D200 헬퍼를 등록하지 못했습니다." : End.serviceMissing.text
            }
        }
    }

    /// Ends the connection first and unregisters only after USB was returned.
    func removeHelper() {
        guard !changingService, !quitting else { return }
        cancelRecovery()
        changeService("D200 헬퍼 제거 중…") { [weak self, environment] in
            guard let self else { return "" }
            companion?.disconnect()
            if let connection { stop(connection, .user) }
            await idle()
            await companion?.idle()
            guard unclosed == nil, companion?.unclosed == nil else { return End.unclosed.text }
            do { try await environment.unregister() } catch { return "D200 헬퍼를 제거하지 못했습니다." }
            return "D200 헬퍼를 제거했습니다."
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
        // At the same time, so that two slow devices do not add up.
        let other = companion.map { companion in Task { await companion.shutdown() } }
        cancelRecovery()
        if let connection { stop(connection, .quitting) }
        await idle()
        await other?.value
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
        guard isAssigned else { return .unassigned }
        guard editor != nil, faces != nil else { return .unready }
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
            || companion?.canDisconnect == true
    }

    private func refreshFlags() {
        let isConnected = connection?.phase == .running
        let isBusy = changingService || recovering != nil
            || connection.map { $0.phase != .running || $0.usedSince == nil } ?? false
        if isOwnConnected != isConnected { isOwnConnected = isConnected }
        if isOwnBusy != isBusy { isOwnBusy = isBusy }
    }

    // MARK: Opening

    private func begin(expected: DeckIdentity?, parentID: UInt64? = nil, normal: Bool, automatic: Bool = false,
                       preflight: D200Preflight? = nil) {
        if let reason = obstacle() {
            diagnostics.record(.rejected)
            status = reason.text
            refreshFlags()
            return
        }
        attempt += 1
        diagnostics.record(.attempt, attempt)
        diagnostics.record(.service, serviceStatus.rawValue)
        let next = Connection(owner: self, isNormal: normal, isAutomatic: automatic, expected: expected,
                              parentID: parentID, preflight: preflight)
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

        guard let before = await discover(target.parentID) else { return .notFound }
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
        if let preflight = target.preflight {
            // The helper answers no such query while there is any lease.
            await preflight.pass(target)
            guard target.phase == .preparing else { return nil }
            if let reason = obstacle() { return reason }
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

        guard let after = await discover(target.parentID) else { return .unplugged }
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
                    let delay = max(0, ProcessInfo.processInfo.systemUptime - queuedAt)
                    if target === owner.connection {
                        let ms = Int(delay * 1000)
                        switch event {
                        case .key, .holding: break // never timestamp individual keys
                        default: if ms >= 10 { owner.diagnostics.record(.queue, ms) }
                        }
                    }
                    owner.receive(event, from: target, sent: owner.environment.now() - delay)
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

    private func discover(_ parentID: UInt64? = nil) async -> Found? {
        let discover = environment.discover, find = environment.find
        return await Task.detached { () -> Found? in
            guard let parentID else { return try? discover() }
            guard let found = try? find(parentID), found.parentID == parentID else { return nil }
            return found
        }.value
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
            return stop(target, .timeout)
        }
        if isSilent(target, at: now) {
            diagnostics.record(.keyRejected)
            cancelPresses(target)
        }
    }

    /// Whether a normal key is held, but its release may have been missed.
    private func isSilent(_ target: Connection, at time: TimeInterval) -> Bool {
        isPressing(target) && time - target.heard >= Self.silenceLimit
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
        target.wantedToken = nil
        target.shownToken = nil
        target.shown = nil
        diagnostics.record(.lock, locked ? 1 : 0)
        // Before anything is drawn for the new session.
        endInput(target)
        if locked { pump(target) } else { sample(target) }
        describe(target)
    }

    // MARK: Normal input

    private func currentToken(_ target: Connection) -> Int? {
        target.locked ? normalLockedToken?() : token()
    }

    private func isReady(_ target: Connection) -> Bool {
        guard target === connection, target.isNormal, target.phase == .running, !quitting, !asleep,
              target.sending == nil, target.pairs.isArmed, environment.now() < target.expiry,
              serviceStatus == .enabled, boardIsUsable, !environment.officialApp(),
              console() == (target.locked ? .locked : .unlocked) else { return false }
        guard let shown = target.shownToken else { return false }
        return shown == currentToken(target)
    }

    private func isHeld(_ key: Int, since started: TimeInterval, _ target: Connection) -> Bool {
        target.pairs.held == [key] && target.pairs.counted[key] == started && isReady(target)
    }

    /// Ends the presses so far, but not the input. The state is final before anyone is told.
    private func cancelPresses(_ target: Connection) {
        target.pairs.drop()
        let check = target.hold
        target.hold = nil
        check?.completion(false)
        onNormalCancel?()
    }

    /// Also cancels what released keys have started. Input goes on with the next page, if there is one.
    private func endInput(_ target: Connection) {
        guard target.mayHaveInput else { return }
        target.mayHaveInput = false
        cancelPresses(target)
    }

    /// Call after `inspect`.
    private func receiveNormal(_ key: Int, down: Bool, at time: TimeInterval, _ target: Connection) {
        let wasPressing = !target.pairs.counted.isEmpty
        let counts = target.pairs.accept(key, down: down, at: time)
        let age = ProcessInfo.processInfo.systemUptime - time
        guard (0..<Self.inputLimit).contains(age) else {
            diagnostics.record(.keyRejected)
            // Neither a late press nor what a late release would decide may run.
            if counts || wasPressing { cancelPresses(target) }
            return
        }
        guard counts else { return diagnostics.record(.keyRejected) }
        guard isReady(target) else {
            // The key was meant for the page on the device, which is no longer the current one.
            diagnostics.record(.keyRejected)
            if wasPressing { cancelPresses(target) } else { target.pairs.drop() }
            return sample(target)
        }
        if down { diagnostics.record(.keySummary) }
        onNormalInput?(key, down, target.pairs.held, time)
        // Draws what was put off during the press.
        if target.pairs.counted.isEmpty { sample(target) }
    }

    private func answered(_ id: Int, _ isSettled: Bool, _ target: Connection) {
        guard let check = target.hold, check.id == id else { return }
        target.hold = nil
        inspect(target)
        let isFresh = ProcessInfo.processInfo.systemUptime - check.asked < Self.inputLimit
        check.completion(isSettled && isFresh && isHeld(check.key, since: check.started, target))
    }

    // MARK: Screen

    private func sample(_ target: Connection) {
        guard target === connection, target.phase == .running else { return }
        if target.locked {
            // Only after the black page has replaced the one from before the lock.
            guard target.isNormal, target.shown != nil, let normalLockedFaces, let normalLockedToken else { return }
            target.wanted = normalLockedFaces()
            target.wantedToken = normalLockedToken()
        } else {
            guard let faces else { return }
            target.wanted = faces()
            target.wantedToken = token()
        }
        if target.isNormal, !target.pairs.counted.isEmpty, target.wantedToken != target.shownToken {
            // The keys that are down may mean something else now, even if they look the same.
            cancelPresses(target)
        }
        if let rejected = target.rejected, rejected != target.wanted {
            target.rejected = nil
            describe(target)
        }
        pump(target)
    }

    /// One frame at a time. Whatever changes meanwhile is replaced by the latest page.
    private func pump(_ target: Connection) {
        guard target === connection, target.phase == .running, target.sending == nil else { return }
        if target.locked, target.shown == nil {
            return submit(Frame(content: .black, images: nil, epoch: target.epoch), target.black, target)
        }
        guard !target.locked || target.isNormal else { return }
        guard target.encoding == nil, let page = target.wanted, target.rejected != page else { return }
        let token = target.wantedToken
        // Nothing may be shown while locked, so the black page stays.
        if target.shown == .black, page.allSatisfy({ $0 == nil }) { return }
        guard target.shown != .page(page) else {
            // Another page that looks the same needs no transfer.
            target.shownToken = token
            return
        }
        guard !isPressing(target), !isTooEarly(page, token, target) else { return }
        guard page.count == Self.keyCount, let images = environment.render(page) else {
            return reject(page, target)
        }
        // Not every difference between faces is visible.
        if images == target.shownImages {
            target.shown = .page(page)
            target.shownToken = token
            return
        }
        let frame = Frame(content: .page(page), images: images, epoch: target.epoch, token: token)
        let archive = environment.archive
        target.encoding = Task { [weak self] in
            let zip = await Task.detached { archive(images) }.value
            // After a lock, `encoding` may already belong to a newer page.
            guard let self, !Task.isCancelled, target.epoch == frame.epoch else { return }
            target.encoding = nil
            // The session may have changed since the last check.
            inspect(target)
            // Every lock and unlock starts a new epoch.
            guard target === connection, target.phase == .running, target.epoch == frame.epoch else { return }
            guard target.wanted == page else { return pump(target) }
            guard !isPressing(target) else { return }
            guard let zip else { return reject(page, target) }
            submit(frame, zip, target)
        }
    }

    /// A transfer would lose the release of a normal press, so it waits. `sample` ends the press first if its
    /// key may mean something else, and is called again after the release.
    private func isPressing(_ target: Connection) -> Bool { target.isNormal && !target.pairs.counted.isEmpty }

    /// Values that change all the time must not keep the keys from working. The next poll asks again.
    /// Whatever else differs, including whether a key shows a value at all, does not wait.
    private func isTooEarly(_ page: [DeviceFace?], _ token: Int?, _ target: Connection) -> Bool {
        guard target.isNormal, token == target.shownToken, case .page(let old)? = target.shown,
              environment.now() - target.shownAt < Self.valueSpacing, old.count == page.count else { return false }
        return zip(old, page).allSatisfy { before, after in
            guard let old = before, let new = after else { return before == nil && after == nil }
            guard (old.value == nil) == (new.value == nil), (old.quota == nil) == (new.quota == nil),
                  (old.progress == nil) == (new.progress == nil) else { return false }
            var same = new
            same.value = old.value
            same.quota = old.quota
            same.progress = old.progress
            return same == old
        }
    }

    private func submit(_ frame: Frame,_ zip: Data, _ target: Connection) {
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
        if target.usedSince == nil, !target.locked { return stop(target, .screen) }
        describe(target)
    }

    private func frameShown(_ target: Connection) {
        guard let frame = target.sending else { return }
        target.sending = nil
        target.shownAt = environment.now()
        diagnostics.record(.receive)
        diagnostics.record(.screen)
        if frame.epoch == target.epoch {
            target.shown = frame.content
            target.shownImages = frame.images
            target.shownToken = frame.token
            if frame.content != .black {
                target.pairs.arm()
                target.mayHaveInput = target.isNormal
                if target.usedSince == nil { target.usedSince = environment.now() }
            }
        } else {
            // From before a lock or unlock. Input has to wait for a frame that was made after it.
            target.shown = nil
            target.shownImages = nil
            target.shownToken = nil
        }
        refreshFlags()
        describe(target)
        // The page may have changed during the transfer. The first press after it must not find an old token.
        if target.isNormal { sample(target) }
        pump(target)
    }

    private func describe(_ target: Connection) {
        guard target === connection, target.phase == .opening || target.phase == .running else { return }
        let text: String
        if target.locked {
            switch target.shown {
            case .black?: text = "Mac 잠금 · 검은 화면 전송 후 응답을 받았습니다. 실제 표시는 확인할 수 없습니다."
            case .page?: text = "Mac 잠금 · 잠금 화면에 허용한 키만 사용"
            case nil: text = "Mac 잠금 · D200 화면을 끄는 중…"
            }
        } else if target.phase == .opening {
            text = "D200 응답 대기 중…"
        } else if target.rejected != nil {
            text = "D200 연결됨 · 새 화면을 만들지 못해 이전 화면을 유지합니다."
        } else if !target.pairs.isArmed {
            text = "D200 화면 전송 중…"
        } else if target.isNormal {
            text = "D200 연결됨 · 일반 사용"
        } else {
            let press = target.lastPress.map { "\($0 + 1)번" } ?? "없음"
            let release = target.lastRelease.map { "\($0 + 1)번" } ?? "없음"
            text = "D200 연결됨 · 화면과 키 인식만 진단 · 마지막 누름 \(press) · 마지막 뗌 \(release)"
        }
        if ownStatus != text { ownStatus = text }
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

    /// `sent` is when the I/O thread sent the event.
    private func receive(_ event: D200Transport.Event, from target: Connection, sent: TimeInterval) {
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

        // The first event after a silence, which may be the late release itself, must not hide it.
        if isSilent(target, at: sent) { inspect(target) }
        target.heard = max(target.heard, sent)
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
        case .holding(let id, let isSettled):
            answered(id, isSettled, target)
        case .key(let key, let down, at: let time):
            inspect(target)
            guard target.phase == .running else { return }
            if target.isNormal { return receiveNormal(key, down: down, at: time, target) }
            let counts = target.pairs.accept(key, down: down)
            let ownsInput = claim?(target.pairs.held) ?? true
            guard counts else {
                diagnostics.record(.keyRejected)
                return
            }
            if down {
                diagnostics.record(.keySummary)
                target.lastPress = key
            } else { target.lastRelease = key }
            describe(target)
            guard ownsInput, let press else { return }
            // Another deck or an edit may have changed the page since this frame was drawn.
            if target.shownToken != token() { sample(target) }
            guard target.phase == .running, target.shownToken == token() else { return }
            press(key, down, target.pairs.held)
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
        // No release is taken from here on.
        _ = claim?([])
        target.end = reason
        target.phase = .closing
        target.monitoring?.cancel()
        target.encoding?.cancel()
        target.pairs.disarm()
        target.sending = nil
        target.wanted = nil
        target.preflight?.leave(target)
        endInput(target)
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
            target.pairs.disarm()
            endInput(target)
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
        // Also reached without `stop` if the device closed by itself.
        _ = claim?([])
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
            if target.locked, target.shown == nil { ownStatus += " 이전 화면이 남아 있을 수 있습니다." }
            if target.guardUnconfirmed {
                ownStatus += " 헬퍼 해제 미확인 · 기본 매크로에 주의하세요."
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
            && !target.isAutomatic && !quitting && !changingService && !asleep && connection == nil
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
        guard autoRecover, target.parentID == nil, !quitting, !changingService, target.isClean,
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
        let normal = target.isNormal
        recoversNormally = normal
        recovering = Task { [weak self] in await self?.waitForDevice(identity, normal: normal) }
    }

    private func waitForDevice(_ identity: DeckIdentity, normal: Bool) async {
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
            return begin(expected: identity, normal: normal)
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
                                           discardPending: { transport.discardPending() },
                                           confirm: { transport.confirm($0) })
            },
            render: { D200Page.render($0) },
            archive: { D200Page.archive($0) },
            pause: { try await Task.sleep(for: .seconds($0), tolerance: .milliseconds(50)) },
            observe: { handler in
                let observer = D200SessionObserver(handler)
                return { observer.invalidate() }
            },
            find: { parentID in
                guard let pair = try D200Pair.discoverAll().first(where: { $0.parentID == parentID }) else {
                    throw DeckGuardError.deviceNotFound
                }
                return D200Controller.Found(parentID: pair.parentID, consumerID: pair.consumerID,
                                            identity: pair.serial.flatMap { DeckIdentity($0) })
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

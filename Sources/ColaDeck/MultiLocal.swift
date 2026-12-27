import AppKit
import DeckCore

/// The apps that a list's own shortcuts may go to, as found at the physical key-down.
/// Shortcuts for an app that the list opens itself are not part of it.
struct MultiCapture: Equatable, Sendable {
    fileprivate(set) var pressed: TimeInterval = 0
    fileprivate(set) var recipients: [ShortcutTarget: ShortcutSnapshot] = [:]

    init() {}
}

/// How a request to open something ended.
enum LocalOpening: Equatable, Sendable {
    /// Nil if the process cannot be identified, which must stop everything that depends on it.
    case opened(ShortcutSnapshot?)
    case failed
}

/// Opening with a result, replaced by a fake in tests.
@MainActor
protocol MultiSystem {
    func bundleID(of app: URL) -> String?
    func launch(_ app: URL, completion: @escaping @MainActor (LocalOpening) -> Void)
    func open(_ item: URL, with app: URL, completion: @escaping @MainActor (LocalOpening) -> Void)
    /// Whether the app on disk is really this service, by its signature.
    func accepts(_ service: DeckService, at app: URL) async -> Bool
}

/// Runs the steps of one list that act on this Mac, and tells which service process the list may control.
/// Use a new one for every run. Each step is sent at most once and never to another app instead.
@MainActor
final class MultiLocal {
    /// How long one step may wait for an app.
    static let limit: TimeInterval = 10
    /// The only reason that is not meant for display: the service is absent and the list did not open it.
    static let notRunning = MultiResult.unknown("notRunning")

    private static let stopped = MultiResult.blocked("실행 조건이 바뀌어 중지했습니다.")
    private static let notOpened = MultiResult.failed("열지 못했습니다.")
    private static let late = MultiResult.unknown("제시간에 열렸는지 확인하지 못했습니다.")
    private static let changed = MultiResult.blocked("대상 앱이 바뀌어 중지했습니다.")
    private static let unidentified = MultiResult.blocked("대상 앱을 확인하지 못했습니다.")
    private static let ambiguous = MultiResult.blocked("대상 앱이 여러 개 실행 중입니다.")
    private static let ownApp = MultiResult.blocked(MultiTestCheck.ownApp)

    /// One request to open something.
    @MainActor
    private final class Launch {
        /// Nil while macOS has not answered.
        var result: LocalOpening?
        var wasFront = false
        var url: URL?
        var isChecking = false
        /// The answer of the signature check, which is made only for services.
        var isTrusted: Bool?
    }

    private let focus: ShortcutFocus
    private let session: () -> ConsoleSession
    private let files: any LocalSystem
    private let opener: any MultiSystem
    private let processes: any ShortcutSystem
    /// The process that must never get a shortcut. Set only for a test, which starts in the editor itself.
    private let forbidden: pid_t?
    private let clock: () -> TimeInterval
    private let pause: @MainActor () async -> Void

    private var isCancelled = false
    private var started: Set<UUID> = []
    private var launches: [UUID: Launch] = [:]
    /// The latest step of this list that opened the service.
    private var opened: [DeckService: Launch] = [:]
    /// The process that this run controls. Never replaced by another one that merely appears.
    private var bound: [DeckService: ShortcutSnapshot] = [:]

    convenience init(focus: ShortcutFocus, forbidden: pid_t? = nil) {
        self.init(focus: focus, session: ConsoleSession.current, files: MacSystem(), opener: MacSystem(),
                  processes: MacShortcutSystem(), forbidden: forbidden, clock: { HIDReport.now },
                  pause: { try? await Task.sleep(for: .milliseconds(50)) })
    }

    init(focus: ShortcutFocus, session: @escaping () -> ConsoleSession, files: any LocalSystem,
         opener: any MultiSystem, processes: any ShortcutSystem, forbidden: pid_t? = nil,
         clock: @escaping () -> TimeInterval, pause: @escaping @MainActor () async -> Void) {
        self.focus = focus
        self.session = session
        self.files = files
        self.opener = opener
        self.processes = processes
        self.forbidden = forbidden
        self.clock = clock
        self.pause = pause
    }

    /// Ends every wait at its next check, and nothing is sent or reported afterwards.
    func cancel() { isCancelled = true }

    // MARK: Steps

    /// `pressed` is the hardware time of the key-down. A late one finds nothing, so its shortcuts fail.
    func capture(_ list: MultiAction, pressed: TimeInterval) -> MultiCapture {
        var capture = MultiCapture()
        guard list.isValid else { return capture }
        capture.pressed = pressed
        let dispatch = ShortcutDispatch(session: session, system: processes)
        var tried: Set<ShortcutTarget> = []
        for step in list.steps {
            guard case .local(.shortcut(let binding), wait: _) = step.command,
                  tried.insert(binding.target).inserted,
                  // Checked for each app, because finding the one before can take a moment.
                  focus.isTimely(pressed), let app = dispatch.capture(binding) else { continue }
            if binding.target == .current {
                focus.observe(app)
                guard focus.isUnchanged(app, since: pressed) else { continue }
            }
            capture.recipients[binding.target] = app
        }
        return capture
    }

    /// `lateFailure` runs later if an app that the list did not wait for could not be opened after all.
    func run(_ step: MultiStep, captured: MultiCapture, isValid: @escaping @MainActor () -> Bool,
             lateFailure: @escaping @MainActor (String) -> Void) async -> MultiResult {
        guard allows(isValid) else { return Self.stopped }
        guard started.insert(step.id).inserted else { return .blocked("이미 실행한 단계입니다.") }
        switch step.command {
        case .local(.shortcut(let binding), wait: _):
            let recipient = captured.recipients[binding.target]
            if binding.target == .current, let recipient,
               !focus.isUnchanged(recipient, since: captured.pressed) {
                return .blocked(ShortcutFailure.changed.rawValue)
            }
            return send(binding, to: recipient, isValid: isValid)
        case .local(.media(let media), wait: _):
            // Only these are sent as events, which need a permission and have no visible effect here.
            let isEvent = switch media {
            case .playPause, .previous, .next: true
            case .volumeUp, .volumeDown, .mute: false
            }
            guard executor(isValid).perform(.media(media)) else {
                guard allows(isValid) else { return Self.stopped }
                // The executor does not say why, so this asks for the same permission that it needs.
                if isEvent, !files.canPostEvents { return .blocked(ShortcutFailure.permission.rawValue) }
                return .failed("미디어 동작을 실행하지 못했습니다.")
            }
            return isEvent ? .requested : .done
        case .local(.quit, wait: _), .local(.openApp, wait: _):
            return .blocked("단일 키에서만 실행할 수 있는 앱 동작입니다.")
        case .local(let action, wait: let waits):
            return await open(action, for: step.id, waits: waits, isValid: isValid, lateFailure: lateFailure)
        case .shortcut(let chord, openedBy: let source):
            guard let launch = launches[source] else { return .blocked("앞에서 연 앱이 없습니다.") }
            let result = await poll(isValid) { self.front(launch) }
            guard result == .done, case .opened(let app)? = launch.result else { return result }
            // Checks once more that exactly this process is in front.
            return send(ShortcutBinding(chord: chord), to: app, isValid: isValid)
        case .delay, .ha, .discord, .obs, .folder, .page:
            return .blocked("이 Mac에서 실행할 단계가 아닙니다.")
        }
    }

    private func open(_ action: LocalAction, for id: UUID, waits: Bool, isValid: @escaping @MainActor () -> Bool,
                      lateFailure: @escaping @MainActor (String) -> Void) async -> MultiResult {
        let launch = Launch()
        launches[id] = launch
        switch executor(isValid).request(for: action) {
        case .launch(let app)?:
            let bundleID = opener.bundleID(of: app)
            guard allows(isValid) else {
                launch.result = .failed
                return Self.stopped
            }
            launch.url = app
            if let service = DeckService.allCases.first(where: { $0.id == bundleID }) { opened[service] = launch }
            opener.launch(app, completion: { result in
                launch.result = result
                if result == .failed, !waits, !self.isCancelled { lateFailure("앱을 열지 못했습니다.") }
            })
            guard waits else { return .requested }
            return await poll(isValid) { self.front(launch) }
        case .open(let item, with: let app)?:
            opener.open(item, with: app, completion: { launch.result = $0 })
            return await poll(isValid) {
                guard let result = launch.result else { return nil }
                return result == .failed ? Self.notOpened : .done
            }
        case .media?, nil:
            launch.result = .failed
            return allows(isValid) ? Self.notOpened : Self.stopped
        }
    }

    private func send(_ binding: ShortcutBinding, to recipient: ShortcutSnapshot?,
                      isValid: @escaping @MainActor () -> Bool) -> MultiResult {
        if let forbidden {
            // The path may lead elsewhere since the preflight. The dispatch posts only to `recipient`,
            // so checking that process is enough.
            if recipient?.pid == forbidden { return Self.ownApp }
            // Without a recipient, the front app could be the editor.
            if recipient == nil, binding.target == .current { return Self.unidentified }
        }
        let dispatch = ShortcutDispatch(session: { self.gate(isValid) }, system: processes)
        guard let failure = dispatch.failure(binding, expecting: recipient) else { return .requested }
        switch failure {
        case .locked: return Self.stopped
        // The captured process has quit since, which must stop the list. Without one it is a plain failure.
        case .notRunning where recipient != nil: return .blocked(failure.rawValue)
        case .unsupported, .notRunning, .unavailable: return .failed(failure.rawValue)
        case .permission, .secureInput, .unknownTarget, .changed, .ambiguous: return .blocked(failure.rawValue)
        }
    }

    /// `done` once the opened process is in front, nil while that can still happen.
    private func front(_ launch: Launch) -> MultiResult? {
        guard let result = launch.result else { return nil }
        guard case .opened(let app) = result else { return Self.notOpened }
        guard let app else { return Self.unidentified }
        if processes.frontmost() == app {
            launch.wasFront = true
            return .done
        }
        return launch.wasFront ? Self.changed : nil
    }

    // MARK: Services

    /// Finds the one process that later steps may control. `done` if this list opened it, `requested` if it was
    /// already running, and exactly `notRunning` if it is absent and the list did not open it.
    /// Like a single key press, a running service is found by its identifier. One opened by the list
    /// must also be signed by its maker, as in `ServiceLauncher`.
    func service(_ target: DeckService, isValid: @escaping @MainActor () -> Bool) async -> MultiResult {
        guard allows(isValid) else { return Self.stopped }
        guard let launch = opened[target] else {
            let running = find(target)
            guard let first = running.first else { return bound[target] == nil ? Self.notRunning : Self.changed }
            guard running.count == 1 else { return Self.ambiguous }
            guard let app = first else { return Self.unidentified }
            guard bound[target] == nil || bound[target] == app else { return Self.changed }
            bound[target] = app
            return .requested
        }
        if !launch.isChecking, let url = launch.url {
            launch.isChecking = true
            Task { [opener] in launch.isTrusted = await opener.accepts(target, at: url) }
        }
        return await poll(isValid) { self.confirm(target, launch) }
    }

    /// Whether the process found by `service` is still the only one. Cheap enough to ask before every request.
    func matches(_ target: DeckService) -> Bool {
        guard !isCancelled, let app = bound[target] else { return false }
        return find(target) == [app]
    }

    private func confirm(_ target: DeckService, _ launch: Launch) -> MultiResult? {
        guard let result = launch.result else { return nil }
        guard case .opened(let app) = result else { return Self.notOpened }
        guard let app else { return Self.unidentified }
        guard let isTrusted = launch.isTrusted else { return nil }
        guard isTrusted else { return .blocked("앱 서명을 확인할 수 없습니다.") }
        let running = find(target)
        // The list of running apps can lag behind the answer to the launch.
        if running.isEmpty { return bound[target] == app ? Self.changed : nil }
        guard running.count == 1 else { return Self.ambiguous }
        guard running == [app] else { return Self.changed }
        bound[target] = app
        return .done
    }

    private func find(_ target: DeckService) -> [ShortcutSnapshot?] {
        processes.apps(bundleID: target.id).filter { $0.bundleID == target.id }.map(\.snapshot)
    }

    // MARK: Gates

    private func allows(_ isValid: @MainActor () -> Bool) -> Bool {
        !isCancelled && !Task.isCancelled && session() == .unlocked && isValid()
    }

    /// Lets the existing checks right before a dispatch also cover the run itself.
    private func gate(_ isValid: @MainActor () -> Bool) -> ConsoleSession {
        allows(isValid) ? .unlocked : .locked
    }

    private func executor(_ isValid: @escaping @MainActor () -> Bool) -> LocalExecutor {
        LocalExecutor(session: { self.gate(isValid) }, system: files)
    }

    /// Asks `check` until it has an answer. An answer after the limit is never used, not even after a stall.
    private func poll(_ isValid: @MainActor () -> Bool, check: @MainActor () -> MultiResult?) async -> MultiResult {
        let deadline = clock() + Self.limit
        while true {
            guard allows(isValid) else { return Self.stopped }
            guard clock() < deadline else { return Self.late }
            if let result = check() { return result }
            await pause()
        }
    }
}

extension MacSystem: MultiSystem {
    func bundleID(of app: URL) -> String? { Bundle(url: app)?.bundleIdentifier }

    func launch(_ app: URL, completion: @escaping @MainActor (LocalOpening) -> Void) {
        start(app, handler: Self.opening(completion))
    }

    func open(_ item: URL, with app: URL, completion: @escaping @MainActor (LocalOpening) -> Void) {
        start(item, with: app, handler: Self.opening(completion))
    }

    /// Reads the whole app, so it runs in the background.
    func accepts(_ service: DeckService, at app: URL) async -> Bool {
        (try? await DiscordRPC.background { service.accepts(app) }) == true
    }

    /// The error can name the target, so only the fact is passed on.
    nonisolated static func opening(_ completion: @escaping @MainActor (LocalOpening) -> Void) -> Completion {
        return { app, error in
            let result: LocalOpening = error == nil ? .opened(app.flatMap { MacShortcutSystem.snapshot($0) }) : .failed
            Task { @MainActor in completion(result) }
        }
    }
}

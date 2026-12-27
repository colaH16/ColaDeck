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
        var target: AppTarget?
        var isChecking = false
        /// The answer of the signature check, which is made only for services.
        var isTrusted: Bool?
    }

    private let focus: ShortcutFocus
    private let session: () -> ConsoleSession
    private let files: any LocalSystem
    private let opener: any MultiSystem
    private let processes: any ShortcutSystem
    private let quitter: AppQuitDispatch?
    /// The process that must never get a shortcut. Set only for a test, which starts in the editor itself.
    private let forbidden: pid_t?
    private let clock: () -> TimeInterval
    private let pause: @MainActor () async -> Void

    private var isCancelled = false
    private var started: Set<UUID> = []
    private var launches: [UUID: Launch] = [:]
    /// Keep attempts in step order, including a failed lookup of a legacy path. At most ten per list.
    private var appLaunches: [(path: String, launch: Launch)] = []
    /// A later explicit open may start a new instance, but references to the old one stay retired.
    private var confirmedQuits: [(target: AppTarget, process: ShortcutSnapshot)] = []
    /// The latest step of this list that opened the service.
    private var opened: [DeckService: Launch] = [:]
    /// The process that this run controls. Never replaced by another one that merely appears.
    private var bound: [DeckService: ShortcutSnapshot] = [:]

    convenience init(focus: ShortcutFocus, forbidden: pid_t? = nil) {
        self.init(focus: focus, session: ConsoleSession.current, files: MacSystem(), opener: MacSystem(),
                  processes: MacShortcutSystem(), quitter: AppQuitDispatch(), forbidden: forbidden, clock: { HIDReport.now },
                  pause: { try? await Task.sleep(for: .milliseconds(50)) })
    }

    init(focus: ShortcutFocus, session: @escaping () -> ConsoleSession, files: any LocalSystem,
         opener: any MultiSystem, processes: any ShortcutSystem, quitter: AppQuitDispatch? = nil, forbidden: pid_t? = nil,
         clock: @escaping () -> TimeInterval, pause: @escaping @MainActor () async -> Void) {
        self.focus = focus
        self.session = session
        self.files = files
        self.opener = opener
        self.processes = processes
        self.quitter = quitter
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
        case .local(.quit(let target), wait: let waits):
            guard !waits, target.isValid else { return Self.unidentified }
            return await quit(target, isValid: isValid)
        case .local(let action, wait: let waits):
            return await open(action, for: step, waits: waits, isValid: isValid, lateFailure: lateFailure)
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

    private func open(_ action: LocalAction, for step: MultiStep, waits: Bool, isValid: @escaping @MainActor () -> Bool,
                      lateFailure: @escaping @MainActor (String) -> Void) async -> MultiResult {
        let launch = Launch()
        if step.command.openedAppPath != nil {
            launches[step.id] = launch
            if case .openApp(let target) = action { launch.target = target }
        }
        switch executor(isValid).request(for: action) {
        case .launch(let app)?:
            let bundleID = launch.target?.bundleID ?? opener.bundleID(of: app)
            guard allows(isValid) else {
                launch.result = .failed
                return Self.stopped
            }
            launch.url = app
            appLaunches.append((app.path, launch))
            if let service = DeckService.allCases.first(where: { $0.id == bundleID }) { opened[service] = launch }
            opener.launch(app, completion: { result in
                guard launch.result == nil else { return }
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
            guard allows(isValid) else { return Self.stopped }
            if case .app(let path) = action {
                // Even when app validation fails, a legacy symlink may still resolve. Only use
                // that information to suppress a dependent quit, never to select a recipient.
                let original = URL(fileURLWithPath: path, isDirectory: true).path
                appLaunches.append((original, launch))
                if let resolved = processes.realPath(original), resolved != original {
                    appLaunches.append((resolved, launch))
                }
                guard allows(isValid) else { return Self.stopped }
            }
            // A failed identity probe cannot distinguish replacement from a missing target.
            return launch.target == nil ? Self.notOpened : Self.changed
        }
    }

    private func quit(_ target: AppTarget, isValid: @MainActor () -> Bool) async -> MultiResult {
        guard let quitter else { return Self.stopped }
        var expected: ShortcutSnapshot?
        if let launch = appLaunches.last(where: {
            $0.path == target.path || $0.path == target.resolvedPath
        })?.launch {
            let result = await poll(isValid) {
                guard let answer = launch.result else { return nil }
                guard case .opened(let app) = answer else { return .skippedDependency }
                guard let app else { return Self.unidentified }
                if self.confirmedQuits.contains(where: { $0.process == app }) {
                    return self.afterQuit(target, reason: AppQuitDispatch.Failure.notRunning.rawValue)
                }
                return self.ready(target, process: app, needsFront: false)
            }
            guard result == .done, case .opened(let app)? = launch.result else { return result }
            expected = app
        } else if confirmedQuits.contains(where: { $0.target.resolvedPath == target.resolvedPath }) {
            let result = afterQuit(target, reason: AppQuitDispatch.Failure.notRunning.rawValue)
            return allows(isValid) ? result : Self.stopped
        }
        switch quitter.request(target, expecting: expected, isCurrent: { allows(isValid) }) {
        case .ignored: return Self.stopped
        case .failed(let reason):
            guard allows(isValid) else { return Self.stopped }
            switch reason {
            case .notRunning:
                guard files.resolve(target.path, as: .verified(target))?.path == target.resolvedPath else {
                    return Self.changed
                }
                return allows(isValid) ? .failed(reason.rawValue) : Self.stopped
            case .refused: return .failed(reason.rawValue)
            case .ambiguous, .changed, .ownApp: return .blocked(reason.rawValue)
            }
        case .accepted(let app):
            let result = await quitter.observe(app, isCurrent: { allows(isValid) })
            guard allows(isValid) else { return .blocked(AppQuitDispatch.Result.unconfirmed.rawValue) }
            guard result == .terminated, let process = app.process else { return .unknown(result.rawValue) }
            confirmedQuits.append((target, process))
            return .done
        }
    }

    /// A confirmed exit cannot turn into a pending launch. A replacement is never a recipient.
    private func afterQuit(_ target: AppTarget, reason: String) -> MultiResult {
        guard files.resolve(target.path, as: .verified(target))?.path == target.resolvedPath,
              processes.apps(bundleID: target.bundleID).isEmpty else { return Self.changed }
        return .failed(reason)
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
        if let quit = confirmedQuits.first(where: { $0.process == app }) {
            return afterQuit(quit.target, reason: ShortcutFailure.notRunning.rawValue)
        }
        if let target = launch.target {
            let status = ready(target, process: app, needsFront: true)
            if status == .done { launch.wasFront = true }
            if status == nil, launch.wasFront { return Self.changed }
            return status
        }
        if processes.frontmost() == app {
            launch.wasFront = true
            return .done
        }
        return launch.wasFront ? Self.changed : nil
    }

    /// LaunchServices can answer before the app appears in the running list or has a bundle URL.
    /// Wait for those details, but never accept Safari, another web app, a duplicate or a reused PID.
    private func ready(_ target: AppTarget, process: ShortcutSnapshot, needsFront: Bool) -> MultiResult? {
        let apps = processes.apps(bundleID: target.bundleID)
        guard let first = apps.first else { return nil }
        guard apps.count == 1 else { return Self.ambiguous }
        guard first.bundleID == target.bundleID, process.pid > 0, first.snapshot == process else { return Self.changed }
        guard first.isFinishedLaunching, let path = first.path,
              !needsFront || processes.frontmost() == process else { return nil }
        guard path == target.resolvedPath || path == target.path || processes.realPath(path) == target.resolvedPath,
              files.resolve(target.path, as: .verified(target))?.path == target.resolvedPath else { return Self.changed }
        // A slow volume may have delayed the probe. Read the process and its readiness again.
        let current = processes.apps(bundleID: target.bundleID)
        guard current.count == 1, let only = current.first, only.bundleID == target.bundleID,
              only.snapshot == process, only.path == path, only.isFinishedLaunching,
              !needsFront || processes.frontmost() == process else { return Self.changed }
        return .done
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
        if confirmedQuits.contains(where: { $0.process == app }) { return Self.changed }
        guard let isTrusted = launch.isTrusted else { return nil }
        guard isTrusted else { return .blocked("앱 서명을 확인할 수 없습니다.") }
        let running = find(target)
        // The list of running apps can lag behind the answer to the launch.
        if running.isEmpty { return bound[target] == app ? Self.changed : nil }
        guard running.count == 1 else { return Self.ambiguous }
        guard running == [app] else { return Self.changed }
        if let identity = launch.target {
            let status = ready(identity, process: app, needsFront: false)
            guard status == .done else { return status }
        }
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
            if let result = check() {
                guard allows(isValid) else { return Self.stopped }
                return clock() < deadline ? result : Self.late
            }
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

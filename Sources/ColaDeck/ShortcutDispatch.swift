import AppKit
import Carbon.HIToolbox
import DeckCore

/// One running process. The launch time tells it from a later process that reuses the number.
struct ShortcutSnapshot: Equatable, Sendable {
    let pid: Int32
    let launched: Date

    init(pid: Int32, launched: Date) {
        self.pid = pid
        self.launched = launched
    }
}

/// Why a shortcut was not sent. The texts never name an app, a path or a key.
enum ShortcutFailure: String, CaseIterable {
    case unsupported = "지원하지 않는 단축키입니다. 편집기에서 다시 설정하세요."
    case locked = "Mac 잠금 해제를 확인하지 못해 단축키를 보내지 않았습니다."
    case permission = "손쉬운 사용 권한이 필요합니다. 시스템 설정 > 개인정보 보호 및 보안 > 손쉬운 사용에서 ColaDeck을 켜세요."
    case secureInput = "보안 입력 중이라 단축키를 보내지 않았습니다. 암호 입력을 마친 뒤 다시 누르세요."
    case unknownTarget = "받을 앱을 확인하지 못해 단축키를 보내지 않았습니다. 다시 누르세요."
    case changed = "키를 누른 뒤 받을 앱이 바뀌어 단축키를 보내지 않았습니다. 다시 누르세요."
    case notRunning = "지정한 앱이 실행 중이 아닙니다. 앱을 연 뒤 다시 누르세요."
    case ambiguous = "지정한 앱이 여러 개 실행 중이라 단축키를 보내지 않았습니다."
    case unavailable = "단축키를 보내지 못했습니다. 다시 누르세요."
}

/// Sends one keyboard shortcut to one running app. Never launches or activates an app, retries,
/// or falls back to another app.
@MainActor
struct ShortcutDispatch {
    private let session: () -> ConsoleSession
    private let system: any ShortcutSystem

    init() {
        self.init(session: ConsoleSession.current, system: MacShortcutSystem())
    }

    init(session: @escaping () -> ConsoleSession, system: any ShortcutSystem) {
        self.session = session
        self.system = system
    }

    private var unlocked: Bool { session() == .unlocked }

    /// The app that should receive the shortcut. Call this when the key goes down,
    /// and pass the result to `send` even if it is nil.
    func capture(_ binding: ShortcutBinding) -> ShortcutSnapshot? {
        guard binding.isValid, unlocked else { return nil }
        return try? find(binding.target).get()
    }

    /// Nil means the events were handed to macOS, not that the app acted on them.
    /// Otherwise nothing was sent, and the text says why.
    func send(_ binding: ShortcutBinding, expecting: ShortcutSnapshot?) -> String? {
        failure(binding, expecting: expecting)?.rawValue
    }

    /// Same as `send`, but with the reason as a value.
    /// The lookup can take a moment, so secure input and the lock are checked after it.
    func failure(_ binding: ShortcutBinding, expecting: ShortcutSnapshot?) -> ShortcutFailure? {
        guard binding.isValid else { return .unsupported }
        guard unlocked else { return .locked }
        guard system.canPostEvents else { return .permission }
        guard let post = system.prepare(ShortcutStroke.pair(for: binding.chord)) else { return .unavailable }
        switch find(binding.target) {
        case .failure(let failure): return failure
        case .success(let found):
            guard let expecting else { return .unknownTarget }
            guard found == expecting else { return .changed }
            guard !system.hasSecureInput else { return .secureInput }
            guard unlocked else { return .locked }
            post(found.pid)
            return nil
        }
    }

    private func find(_ target: ShortcutTarget) -> Result<ShortcutSnapshot, ShortcutFailure> {
        switch target {
        case .current:
            return system.frontmost().map(Result.success) ?? .failure(.unknownTarget)
        case .application(let bundleID, let path):
            let matches = system.apps(bundleID: bundleID).filter {
                $0.bundleID == bundleID && isSame($0.path, path)
            }
            guard let app = matches.first else { return .failure(.notRunning) }
            guard matches.count == 1 else { return .failure(.ambiguous) }
            return app.snapshot.map(Result.success) ?? .failure(.unknownTarget)
        }
    }

    /// Looks at the disk only if the texts differ. Safari, for example, runs from a linked location.
    private func isSame(_ running: String?, _ chosen: String) -> Bool {
        guard let running else { return false }
        if Self.trimmed(running) == Self.trimmed(chosen) { return true }
        guard let first = system.realPath(running), let second = system.realPath(chosen) else { return false }
        return first == second
    }

    private static func trimmed(_ path: String) -> Substring {
        var path = path[...]
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
}

extension ShortcutFailure: Error {}

/// Tells whether the front app is still the one from the physical key-down, which reaches the main thread
/// a little later. All times are on the clock of the key reports. Answers no while it is not watching.
@MainActor
final class ShortcutFocus: NSObject {
    /// How late a key-down may be handled and still choose a recipient.
    static let maxDelay: TimeInterval = 0.1

    private let center: NotificationCenter
    private let clock: () -> TimeInterval
    private let front: () -> ShortcutSnapshot?
    private let identify: (Notification) -> ShortcutSnapshot?
    private var isWatching = false
    /// The app of the latest change known here, and when that change was noticed.
    private var app: ShortcutSnapshot?
    private var changed: TimeInterval = 0

    init(center: NotificationCenter, clock: @escaping () -> TimeInterval, front: @escaping () -> ShortcutSnapshot?,
         identify: @escaping (Notification) -> ShortcutSnapshot?) {
        self.center = center
        self.clock = clock
        self.front = front
        self.identify = identify
        super.init()
    }

    static func mac() -> ShortcutFocus {
        ShortcutFocus(center: NSWorkspace.shared.notificationCenter, clock: { HIDReport.now },
                      front: { MacShortcutSystem().frontmost() }, identify: { notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            return app.flatMap { MacShortcutSystem.snapshot($0) }
        })
    }

    func start() {
        guard !isWatching else { return }
        isWatching = true
        center.addObserver(self, selector: #selector(activated(_:)),
                           name: NSWorkspace.didActivateApplicationNotification, object: nil)
        record(front())
    }

    func stop() {
        center.removeObserver(self)
        isWatching = false
        app = nil
    }

    func isTimely(_ pressed: TimeInterval) -> Bool {
        (0...Self.maxDelay).contains(clock() - pressed)
    }

    /// Takes the front app as just read from the system. If it is not the known one, its notification is
    /// still queued, so the change may be newer than the key-down. Only later presses can trust it.
    func observe(_ current: ShortcutSnapshot) {
        if isWatching, current != app { record(current) }
    }

    /// False after any change since the key-down, even if the same app is in front again.
    func isUnchanged(_ expected: ShortcutSnapshot, since pressed: TimeInterval) -> Bool {
        isWatching && app == expected && changed < pressed
    }

    /// Noticed at the earliest when it happened, so a change after a key-down never looks older than it.
    @objc private func activated(_ notification: Notification) {
        record(identify(notification))
    }

    private func record(_ current: ShortcutSnapshot?) {
        app = current
        changed = clock()
    }
}

/// One half of a key press. The modifiers travel only as flags on the key itself,
/// so no modifier key goes down and none can stay down.
struct ShortcutStroke: Equatable {
    let keyCode: UInt16
    let isDown: Bool
    let flags: CGEventFlags

    static func pair(for chord: ShortcutChord) -> [ShortcutStroke] {
        let flags = Self.flags(for: chord)
        return [true, false].map { ShortcutStroke(keyCode: chord.keyCode, isDown: $0, flags: flags) }
    }

    private static let arrows: Set<UInt16> = [123, 124, 125, 126]
    /// Help, Home, Page Up, Forward Delete, End and Page Down.
    private static let navigation: Set<UInt16> = [114, 115, 116, 117, 119, 121]
    private static let keypad: Set<UInt16> = [
        65, 67, 69, 71, 75, 76, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92, 95
    ]

    /// Includes the fn and keypad flags that a real keyboard sets for certain keys.
    private static func flags(for chord: ShortcutChord) -> CGEventFlags {
        let code = chord.keyCode
        var flags: CGEventFlags = []
        if chord.modifiers.contains(.command) { flags.insert(.maskCommand) }
        if chord.modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if chord.modifiers.contains(.control) { flags.insert(.maskControl) }
        if chord.modifiers.contains(.shift) { flags.insert(.maskShift) }
        if chord.isFunctionKey || arrows.contains(code) || navigation.contains(code) {
            flags.insert(.maskSecondaryFn)
        }
        if arrows.contains(code) || keypad.contains(code) { flags.insert(.maskNumericPad) }
        return flags
    }
}

struct ShortcutRunningApp {
    var bundleID: String?
    var path: String?
    /// Nil if the process cannot be identified, which must stop the shortcut.
    var snapshot: ShortcutSnapshot?
    var isFinishedLaunching = true
}

/// Everything that touches macOS, replaced by a fake in tests.
@MainActor
protocol ShortcutSystem {
    var canPostEvents: Bool { get }
    var hasSecureInput: Bool { get }
    func frontmost() -> ShortcutSnapshot?
    func apps(bundleID: String) -> [ShortcutRunningApp]
    func realPath(_ path: String) -> String?
    /// Builds every event without sending any. Nil if one could not be built,
    /// so a failure cannot leave the key down.
    func prepare(_ strokes: [ShortcutStroke]) -> ((pid_t) -> Void)?
}

struct MacShortcutSystem: ShortcutSystem {
    /// Only reads the permission. Never prompts for it.
    var canPostEvents: Bool { CGPreflightPostEventAccess() }

    var hasSecureInput: Bool { IsSecureEventInputEnabled() }

    func frontmost() -> ShortcutSnapshot? {
        NSWorkspace.shared.frontmostApplication.flatMap { Self.snapshot($0) }
    }

    func apps(bundleID: String) -> [ShortcutRunningApp] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { !$0.isTerminated }
            .map {
                ShortcutRunningApp(bundleID: $0.bundleIdentifier, path: $0.bundleURL?.path, snapshot: Self.snapshot($0),
                                   isFinishedLaunching: $0.isFinishedLaunching)
            }
    }

    /// Bounded, so a dead network volume cannot freeze the main thread.
    func realPath(_ path: String) -> String? {
        let url = PathProbe.shared.check(path, as: .app, using: { path, _ in
            guard let real = realpath(path, nil) else { return nil }
            defer { free(real) }
            return URL(fileURLWithPath: String(cString: real), isDirectory: true)
        })
        return url?.path
    }

    /// Posts to one process only. The private source ignores modifiers held on a real keyboard,
    /// and the zero interval keeps that keyboard working right after the shortcut.
    func prepare(_ strokes: [ShortcutStroke]) -> ((pid_t) -> Void)? {
        guard let source = CGEventSource(stateID: .privateState) else { return nil }
        source.localEventsSuppressionInterval = 0
        let events = strokes.compactMap { stroke in
            let event = CGEvent(keyboardEventSource: source, virtualKey: stroke.keyCode, keyDown: stroke.isDown)
            event?.flags = stroke.flags
            return event
        }
        guard events.count == strokes.count else { return nil }
        return { pid in
            for event in events { event.postToPid(pid) }
        }
    }

    /// Asks the kernel for the start time, because `launchDate` is missing for apps
    /// that LaunchServices did not start. Safe on any thread.
    nonisolated static func snapshot(_ app: NSRunningApplication) -> ShortcutSnapshot? {
        let pid = app.processIdentifier
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard !app.isTerminated, pid > 0,
              proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let seconds = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
        return ShortcutSnapshot(pid: pid, launched: Date(timeIntervalSince1970: seconds))
    }
}

import AppKit
import Combine
import DeckCore

/// Only the saved board and the actual console session determine what the device can show.
struct DeviceScreen {
    /// The key and gesture that opened the next panel. Folders are shared, so the way back
    /// and the locked permission both depend on the key that was actually used.
    struct Step: Equatable {
        let page: UUID
        let index: Int
        let longPress: Bool
        /// The editor opened the folder itself, with or without a key that leads there. `index` is only
        /// the key to return to. Grants nothing while locked.
        var manager = false
    }

    private enum Route {
        case folder, back, page

        init?(_ entry: Entry, longPress: Bool) {
            switch entry.kind {
            case .folder where !longPress: self = .folder
            case .back where !longPress: self = .back
            case .next where !longPress, .previous where !longPress: self = .page
            case .regular:
                switch longPress ? entry.longAction : entry.action {
                case .folder?: self = .folder
                case .previousPage?, .nextPage?: self = .page
                default: return nil
                }
            default: return nil
            }
        }
    }

    /// Where the device was, with the exact way that led there.
    struct Place: Equatable {
        let session: ConsoleSession
        let page: UUID
        let path: [Step]
    }

    private(set) var session: ConsoleSession = .unknown
    private(set) var page: UUID?
    /// From the root page to the panel before `page`. Empty on a root page.
    private(set) var path: [Step] = []
    private(set) var entries: [Entry?] = Array(repeating: nil, count: 15)
    private var locked: Bool { session == .locked }

    mutating func transition(to state: ConsoleSession, board: Board) {
        session = state
        page = nil
        refresh(board)
    }

    /// Nil while nothing is shown.
    var place: Place? { page.map { Place(session: session, page: $0, path: path) } }

    /// Returns to an earlier place in the same kind of session, by the same way and only if every step is still
    /// allowed. Otherwise shows the start page. No key action runs.
    @discardableResult
    mutating func restore(_ place: Place, board: Board) -> Bool {
        guard session == place.session else { return false }
        page = place.page
        path = place.path
        refresh(board)
        return self.place == place
    }

    /// Goes where the editor is. Only an unlocked screen follows, and only by a route that the saved board
    /// allows exactly as given. Otherwise nothing changes. No key action runs.
    mutating func browse(to place: Place, board: Board) -> Bool {
        guard session == .unlocked, place.session == session else { return false }
        var next = self
        guard next.restore(place, board: board) else { return false }
        self = next
        return true
    }

    /// Returns to the start page unless every step to the current panel is still allowed.
    mutating func refresh(_ board: Board) {
        guard session != .unknown, !locked || board.activeLockedStart != nil else {
            entries = Array(repeating: nil, count: board.grid.keyCount)
            page = nil
            path = []
            return
        }
        let current: UUID
        if let page, isRouteValid(to: page, board: board) {
            current = page
        } else {
            current = locked ? board.lockedStart : board.normalStart
            path = []
        }
        page = current
        entries = board.activeSlots(current, locked: locked)
    }

    private func isRouteValid(to page: UUID, board: Board) -> Bool {
        let panels = path.map(\.page) + [page]
        guard board.pages.contains(panels[0]),
              !locked || board.reachableLockedPages.contains(panels[0]) else { return false }
        return path.indices.allSatisfy { index in
            let step = path[index]
            guard entries.indices.contains(step.index) else { return false }
            if step.manager { return session == .unlocked && board.folderName(panels[index + 1]) != nil }
            if isOpenedByList(step, target: panels[index + 1], board: board) { return true }
            return board.canEnter(from: step.page, index: step.index, longPress: step.longPress, locked: locked)
                && board.destination(from: step.page, index: step.index, locked: locked, longPress: step.longPress,
                                     path: Array(panels[..<index])) == panels[index + 1]
        }
    }

    /// Whether the key still runs a list that ends in this folder. Lists never run while locked.
    private func isOpenedByList(_ step: Step, target: UUID, board: Board) -> Bool {
        let slots = board.activeSlots(step.page)
        guard session == .unlocked, slots.indices.contains(step.index), let entry = slots[step.index],
              entry.kind == .regular, case .multi(let id)? = step.longPress ? entry.longAction : entry.action
        else { return false }
        return board.folderName(target) != nil && board.multi(id)?.steps.last?.command == .folder(target)
    }

    /// Takes the last step of the list that this key has just run. Back then returns to the key, as from any
    /// other folder. A board never lets a list lead back into a panel on the way here.
    mutating func finish(_ command: MultiCommand, from index: Int, longPress: Bool, board: Board) -> Bool {
        guard session == .unlocked, let page, isRouteValid(to: page, board: board),
              entries.indices.contains(index), let entry = entries[index], entry.kind == .regular,
              case .multi(let id)? = longPress ? entry.longAction : entry.action,
              board.multi(id)?.steps.last?.command == command else { return false }
        switch command {
        case .folder(let target):
            guard board.folderName(target) != nil else { return false }
            path.append(Step(page: page, index: index, longPress: longPress))
            self.page = target
        case .page(let target):
            guard board.pages.contains(target) else { return false }
            path = []
            self.page = target
        default:
            return false
        }
        refresh(board)
        return true
    }

    /// Whether the key opens a folder that this session may not enter.
    func isFolderBlocked(_ index: Int, board: Board) -> Bool {
        guard let page, entries.indices.contains(index), let entry = entries[index] else { return false }
        let longPress = entry.action == nil && entry.longAction != nil
        guard Route(entry, longPress: longPress) == .folder else { return false }
        return !board.canEnter(from: page, index: index, longPress: longPress, locked: locked)
    }

    /// The climate and preset as one binding, or nil if the route taken does not permit it.
    /// While locked, the permission comes from the climate key that opened this folder.
    func presetBinding(at index: Int, board: Board) -> (binding: HABinding, visible: Bool)? {
        guard session != .unknown, let page, isRouteValid(to: page, board: board),
              entries.indices.contains(index), case .preset(let preset)? = entries[index]?.action,
              var climate = board.climateSource(page),
              climate.serverID == preset.serverID, climate.entityID == preset.climateID else { return nil }
        var visible = true
        if locked {
            guard let step = path.last, let origin = board.slots(step.page, locked: true)[step.index],
                  let parent = origin.ha, parent.serverID == climate.serverID,
                  parent.entityID == climate.entityID else { return nil }
            climate.controlLocked = parent.controlLocked
            visible = origin.visible
        }
        climate.presets[0] = preset.item
        guard climate.target(preset: 0, locked: locked, visible: visible) != nil else { return nil }
        return (climate, visible)
    }

    /// A late update may arrive after the key or its route was changed but before the next frame.
    func stillShows(_ entry: Entry, at index: Int, board: Board) -> Bool {
        guard session != .unknown, entries.indices.contains(index), entries[index] == entry,
              let page, isRouteValid(to: page, board: board) else { return false }
        return !locked || board.slots(page, locked: true)[index] == entry
    }

    /// The live value a key may show here, or nil to draw the key without it.
    /// While locked, the key, its display and the route taken must all permit it.
    func display(at index: Int, board: Board) -> KeyDisplay? {
        guard entries.indices.contains(index), let entry = entries[index],
              let display = entry.shownDisplay(locked: locked),
              stillShows(entry, at: index, board: board) else { return nil }
        return display
    }

    /// The chosen Discord or OBS state a key may show here, by the same rules as a live value.
    func service(at index: Int, board: Board) -> ServiceDisplay? {
        guard entries.indices.contains(index), let entry = entries[index],
              let service = entry.shownService(locked: locked),
              stillShows(entry, at: index, board: board) else { return nil }
        return service
    }

    /// The account whose usage a key may show here. A key without a choice follows its action,
    /// but never while locked: that takes a chosen display with its own permission.
    func quotaTarget(at index: Int, board: Board) -> QuotaTarget? {
        if let service = service(at: index, board: board) { return service.quotaTarget }
        guard session == .unlocked, entries.indices.contains(index),
              let target = entries[index]?.effectiveService?.quotaTarget,
              let page, isRouteValid(to: page, board: board) else { return nil }
        return target
    }

    /// The usage refresh that a decided press may start right now, or nil. The key, the route to it and
    /// the session must still be those of the press. `console` is the session just read from the system.
    func quotaBinding(for press: HAKeys.Press, longPress: Bool, console: ConsoleSession,
                      board: Board) -> QuotaBinding? {
        guard let binding = permittedQuota(for: press, longPress: longPress, console: console, board: board)
        else { return nil }
        guard locked else { return binding }
        // While locked, refreshing never reaches beyond what the lock screen may show.
        let shown = board.quotaAccounts(locked: true)
        guard binding.target == .all ? !shown.isEmpty : shown.contains(binding.target) else { return nil }
        return binding
    }

    /// Whether a current press may refresh by its own permission, but the lock screen shows none of its accounts.
    /// False for outdated presses and keys without permission, which must not react at all.
    func refusesQuota(for press: HAKeys.Press, longPress: Bool, console: ConsoleSession, board: Board) -> Bool {
        permittedQuota(for: press, longPress: longPress, console: console, board: board) != nil
            && quotaBinding(for: press, longPress: longPress, console: console, board: board) == nil
    }

    /// Checks the press and the permission of its key, but not whether the account may be shown.
    private func permittedQuota(for press: HAKeys.Press, longPress: Bool, console: ConsoleSession,
                                board: Board) -> QuotaBinding? {
        guard session != .unknown, console == session,
              let page, isRouteValid(to: page, board: board),
              entries.indices.contains(press.key), entries[press.key] == press.entry,
              board.slots(page, locked: locked)[press.key] == press.entry, press.entry.kind == .regular,
              case .quota(let binding)? = press.action(longPress: longPress) else { return nil }
        return !locked || (press.entry.visible && binding.allowLocked) ? binding : nil
    }

    // Only presentation changes on non-executable keys can reuse the input revision.
    func readOnlyChanges(_ indices: [Int]) -> Bool {
        !indices.isEmpty && indices.allSatisfy { entries.indices.contains($0) && entries[$0]?.ha?.canTogglePower == false }
    }

    /// Moves on key-down. Keys with a long press wait for `open` instead.
    /// `physical` is the full key snapshot. Any other key still down makes the press a chord.
    /// A one-report swap from another key still counts, so a lost release cannot block it.
    mutating func press(_ keys: Set<Int>, physical: Set<Int>? = nil, board: Board) -> Bool {
        guard keys.count == 1, physical ?? keys == keys,
              let index = keys.first, entries.indices.contains(index),
              entries[index]?.longAction == nil else { return false }
        return open(index, longPress: false, board: board)
    }

    mutating func open(_ index: Int, longPress: Bool, board: Board) -> Bool {
        guard session != .unknown, let page, isRouteValid(to: page, board: board),
              entries.indices.contains(index), let entry = entries[index],
              let route = Route(entry, longPress: longPress),
              let target = board.destination(from: page, index: index, locked: locked, longPress: longPress,
                                             path: path.map(\.page)) else { return false }
        switch route {
        case .folder: path.append(Step(page: page, index: index, longPress: longPress))
        case .back:
            guard target == path.last?.page else { return false }
            path.removeLast()
        case .page: path = []
        }
        self.page = target
        refresh(board)
        return true
    }
}

// AC-049: the colors of a press reach its key and all neighbors, so while locked they must not tell more
// than the key itself may.
extension DeviceScreen {
    /// The service whose loss ends the warning before a long action. Nil if only the time held may count,
    /// because losing the warning would tell about a connection that the key must not reveal.
    func warningService(for press: HAKeys.Press, board: Board) -> FeedbackService? {
        let action = press.action(longPress: true)
        guard session != .unlocked else { return FeedbackService(action) }
        switch action {
        case .ha?, .preset?:
            return showsHomeStatus(of: press.entry, at: press.key, longPress: true, board: board) ? .home : nil
        case .discord(let binding)?:
            return binding.permits(locked: true, visible: press.entry.visible) ? .discord : nil
        default:
            return nil // OBS never runs while locked.
        }
    }

    /// Runs a device or preset action. Without permission to tell its state, the press looks the same
    /// whether or not the request was sent.
    @MainActor
    func runHome(_ press: HAKeys.Press, longPress: Bool, board: Board, home: HomeAssistant,
                 feedback: FeedbackLifecycle) {
        let binding: HABinding, visible: Bool, preset: Int?
        switch press.action(longPress: longPress) {
        case .ha(let device)?:
            (binding, visible, preset) = (device, press.entry.visible, nil)
        case .preset?:
            guard let route = presetBinding(at: press.key, board: board) else { return }
            (binding, visible, preset) = (route.binding, route.visible, 0)
        default:
            return
        }
        guard press.generation == home.generation,
              home.invoke(binding, visible: visible, preset: preset, session: session),
              showsHomeStatus(of: press.entry, at: press.key, longPress: longPress, board: board) else { return }
        feedback.mark(.stopRequested, key: press.key, started: press.started, service: .home)
    }
}

/// Keeps the usage monitor on the accounts that saved keys show, whether or not a device or the editor
/// is open. Without a valid board or a known session, and during sleep, there is nothing to follow.
@MainActor
final class QuotaFollower {
    struct Scope: Equatable {
        let accounts: Set<QuotaTarget>
        let session: ConsoleSession
    }

    static let interval: TimeInterval = 2

    /// Called only for changes. Nil means stop.
    var onChange: ((Scope?) -> Void)?
    private(set) var scope: Scope?
    private let console: @MainActor () -> ConsoleSession
    private let pause: @MainActor (TimeInterval) async throws -> Void
    private var accounts: (unlocked: Set<QuotaTarget>, locked: Set<QuotaTarget>)?
    private var asleep = false
    private var timer: Task<Void, Never>?

    init(console: @escaping @MainActor () -> ConsoleSession = { ConsoleSession.current() },
         pause: @escaping @MainActor (TimeInterval) async throws -> Void = {
             try await Task.sleep(for: .seconds($0), tolerance: .milliseconds(500))
         }) {
        self.console = console
        self.pause = pause
    }

    /// Takes the saved board, or nil while there is no valid one.
    func follow(_ board: Board?, d200: Board? = nil) {
        // A D200 never contributes accounts to the lock screen.
        accounts = board == nil && d200 == nil ? nil : (
            unlocked: (board?.quotaAccounts(locked: false) ?? []).union(d200?.quotaAccounts(locked: false) ?? []),
            locked: board?.quotaAccounts(locked: true) ?? []
        )
        check()
    }

    func sleep(_ value: Bool) {
        asleep = value
        check()
    }

    /// Reads the session now instead of waiting for the timer.
    @discardableResult
    func check() -> Scope? {
        var next: Scope?
        if let accounts, !asleep {
            switch console() {
            case .unlocked: next = Scope(accounts: accounts.unlocked, session: .unlocked)
            case .locked: next = Scope(accounts: accounts.locked, session: .locked)
            case .unknown: break
            }
        }
        watch()
        if next != scope {
            scope = next
            onChange?(next)
        }
        return next
    }

    var isPolling: Bool { timer != nil }

    /// No device may be connected to report a lock, so the session is polled while any saved key shows usage
    /// in either session. Without one nothing refreshes by itself, and a manual refresh checks the session first.
    private func watch() {
        guard let accounts, !accounts.unlocked.isEmpty || !accounts.locked.isEmpty, !asleep else {
            timer?.cancel()
            timer = nil
            return
        }
        guard timer == nil else { return }
        timer = Task { [weak self, pause] in
            while !Task.isCancelled {
                do { try await pause(Self.interval) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.check()
            }
        }
    }
}

/// The latest list started by a key, as far as the device is concerned. `MultiRunner` carries it out; this
/// tells whether what it reports still belongs to the screen. Everything of an earlier or cancelled run is ignored.
struct MultiProgress {
    /// Where the device is. Leaving it by hand ends the run.
    struct Place: Equatable {
        let generation: UInt64
        let page: UUID?
        let path: [DeviceScreen.Step]
    }

    struct Run {
        let id = UUID()
        let list: MultiAction
        let key: Int
        let longPress: Bool
        /// The HID time of the key-down.
        let started: TimeInterval
        /// The page that holds the key.
        let origin: UUID?
        fileprivate(set) var place: Place
    }

    enum Update: Equatable {
        case ignored, shown
        /// Reported after the end, for example by an app that could not be opened after all.
        case late
    }

    private(set) var run: Run?
    /// Such as "2/5". Nil once the list has ended.
    private(set) var step: String?
    private var status: String?
    private var ended = false
    private var physical = Set<Int>()

    /// Takes every report, even one that the current frame ignores, and returns the keys that went down.
    mutating func observe(_ keys: Set<Int>) -> Set<Int> {
        defer { physical = keys }
        return keys.subtracting(physical)
    }

    mutating func begin(_ list: MultiAction, key: Int, longPress: Bool, started: TimeInterval, at place: Place) -> UUID {
        cancel()
        let new = Run(list: list, key: key, longPress: longPress, started: started, origin: place.page, place: place)
        run = new
        return new.id
    }

    mutating func cancel() {
        run = nil
        step = nil
        status = nil
        ended = false
    }

    /// Without a `step`, the list has ended.
    mutating func update(_ id: UUID, status: String, step: String?) -> Update {
        guard run?.id == id else { return .ignored }
        let isLate = ended && step == nil
        self.status = status
        self.step = step
        ended = step == nil
        return isLate ? .late : .shown
    }

    /// The list itself has changed the page.
    mutating func moved(to place: Place) {
        run?.place = place
        step = nil
    }

    /// Whether the run may do anything now. An edited list never goes on.
    func allows(_ id: UUID, at place: Place, board: Board) -> Bool {
        guard let run, run.id == id, run.place == place else { return false }
        return board.multi(run.list.id) == run.list
    }

    /// What the key at this position of the page has to show.
    func shownStep(at index: Int, on page: UUID?) -> String? {
        guard let run, run.key == index, run.origin == page else { return nil }
        return step
    }

    /// Whether this text is the latest status of the run.
    func owns(_ text: String) -> Bool { status == text }
}

@MainActor
final class DeckController: NSObject,NSApplicationDelegate, ObservableObject {
    let d200Controller = D200Controller()
    private let restart = AppRestart(effects: .live())
    private lazy var d200PermissionNotice = D200PermissionNotice(effects: .live(restart: { [restart] in
        restart.request()
    }))
    private var d200Screen = DeviceScreen()
    @Published private var line = StatusLine("USB 연결 안 됨")
    private(set) var status: String {
        get { line.text }
        set { line.text = newValue }
    }
    @Published private(set) var isConnected = false
    @Published private(set) var stopping = false
    @Published private(set) var handingOff = false
    private var handoffTask: Task<Void, Never>?
    private var handoffFailure: USBError?
    private var ignoreInputThrough: TimeInterval = 0
    private var usbRelease = ElgatoHandoff.USBRelease()
    /// The last brightness change failed. Outlives the connection, because the final restore can fail, too.
    @Published private(set) var brightnessFailed = false
    @Published private(set) var pressed = Set<Int>()
    /// Whether an accidentally removed device is connected again by itself. On unless the user turned it off.
    @Published private(set) var recoveryEnabled = USBRecovery.isEnabled(in: .standard)
    /// From an accidental removal until the device accepts keys again or the attempt ends.
    @Published private(set) var recovering = false
    /// The latest diagnostic lines, newest first. They identify no device, board or account.
    @Published private(set) var recoveryHistory: [String] = []
    lazy var workspace = EditorWorkspace(root: URL.applicationSupportDirectory.appending(path: "ColaDeck"),
                                         confirmPageExposure: { DeckController.confirmPageExposure($0) })
    var editor: EditorModel { workspace.mk2 }

    /// Test models have no alert and deny exposure by default.
    private static func confirmPageExposure(_ labels: [String]) -> Bool {
        guard ConsoleSession.current() == .unlocked else { return false }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "잠금 중 표시되거나 실행될 수 있는 항목이 늘어납니다"
        alert.informativeText = labels.joined(separator: ", ") +
            "\n\n표시를 허용한 키와 정보가 보이거나 폴더가 열리고, 실행을 허용한 동작을 누구나 사용할 수 있습니다. 변경할까요?"
        alert.addButton(withTitle: "취소").keyEquivalent = "\r"
        alert.addButton(withTitle: "변경").keyEquivalent = ""
        return alert.runModal() == .alertSecondButtonReturn && ConsoleSession.current() == .unlocked
    }

    /// Kept here with the model, so that closing the window loses nothing.
    var editorSession: EditorSession { workspace.mk2Session }
    let backups = BackupCoordinator(archive: BackupArchive(root:
        URL.applicationSupportDirectory.appending(path: "ColaDeck/Backups", directoryHint: .isDirectory)))

    let d200Backups = BackupCoordinator(archive: BackupArchive(root:
        URL.applicationSupportDirectory.appending(path: "ColaDeck/D200/Backups", directoryHint: .isDirectory),
        grid: .d200), grid: .d200)

    private func startBackups() {
        backups.peer = d200Backups
        d200Backups.peer = backups
        // Recover shared preferences before either peer snapshots them at launch.
        let d200First = BackupTransaction.pending(.standard, grid: .d200)
        if d200First { start(d200Backups, for: workspace.d200, session: workspace.d200Session) }
        start(backups, for: editor, session: editorSession)
        if !d200First { start(d200Backups, for: workspace.d200, session: workspace.d200Session) }
        recoveryEnabled = USBRecovery.isEnabled(in: .standard)
    }

    private func start(_ coordinator: BackupCoordinator, for model: EditorModel, session: EditorSession) {
        coordinator.home = home
        coordinator.available = { [weak self, weak model] in
            guard let self, let model else { return false }
            return !isTerminating && !stopping && multiRunner.key == nil && pressed.isEmpty
                && keys.press == nil && !discord.hasPress && !obs.hasPress && !home.hasPendingAction
                && !obs.state.recordBusy && !obs.state.bufferBusy && !launcher.hasPendingAction
                && !session.isUnfinished(in: model)
        }
        coordinator.didRestore = { [weak self, weak model] old, new in
            if old.feedback != new.feedback { NotificationCenter.default.post(name: FeedbackStrength.changed, object: nil) }
            guard let self, model?.grid == .mk2 else { return }
            if old.usbRecovery != new.usbRecovery { setRecoveryEnabled(new.usbRecovery) }
            if old.brightness != new.brightness { _ = applyBrightness(new.brightness) }
        }
        coordinator.warningsEnabled = true
        coordinator.start(model)
    }
    let menuBar = MenuBarController()
    private let quitGuard = QuitGuard.alerts()
    private var isReviewingQuit = false
    let home = HomeAssistant()
    let discord = DiscordClient()
    let obs = OBSClient()
    private(set) lazy var quota = QuotaCoordinator(home: home)
    private let quotaFollower = QuotaFollower()
    private var appChanges: AnyCancellable?
    private var batteryChanges: AnyCancellable?
    private var quotaBoard: AnyCancellable?
    private let launcher = ServiceLauncher()
    private let local = LocalDispatch()
    private let quitApp = AppQuitDispatch()
    /// Watches the front app only while a device is connected.
    private let shortcutFocus = ShortcutFocus.mac()
    private lazy var shortcuts = ShortcutKeys(focus: shortcutFocus)
    private lazy var multiKeys = MultiKeys(focus: shortcutFocus)
    private let multiRunner = MultiRunner()
    private var multi = MultiProgress()
    /// Runs unsaved lists of the editor with the same runner. Works without a device, too.
    private(set) lazy var multiTest = MultiTester(runner: multiRunner, host: multiTestHost)
    private var isTerminating = false
    private var keys = HAKeys()
    private var holdTimer: Task<Void, Never>?
    /// The latest question to the worker and what to do once it confirms the hold.
    private var holdCheck: (query: HoldQuery, confirmed: @MainActor () -> Void)?
    private struct Overlay: Hashable {
        let face: DeviceFace?
        let phase: NeighborFeedback.Phase
        let pressed: Bool
    }
    private let feedback = FeedbackLifecycle()
    private let displays = DisplayRefresh()
    private var overlays: [Overlay: Data] = [:]
    /// The latest key-down handled here.
    private var lastDown: TimeInterval = 0
    /// While an event is handled, only the final frame is drawn.
    private var batching = false
    private var needsPresent = false
    private var baseFrame: DeckFrame?
    private var visibleTiles: [DeviceFace?] = []
    /// Shown once USB is returned, instead of the general text.
    private var returnNotice: String?
    /// Where a recovered device may go on. Used for the first session after it is back, if at all.
    private var returnPlace: DeviceScreen.Place?
    private var sessionWatch = SessionWatch()
    private lazy var recovery: USBRecovery = makeRecovery()
    private var worker: DeckWorker?
    /// Identifies the current worker, so that late events of an earlier one are ignored.
    private var connection: UInt64 = 0
    private var screen = DeviceScreen()
    private var board = Board(first: [])
    private var observation: AnyCancellable?
    private var protection: AnyCancellable?
    private var conflict: AnyCancellable?
    private var navigationSetting: AnyCancellable?
    private var editorSelection: AnyCancellable?
    private var asleep = false
    /// Kept apart from the board, so that neither a backup nor undo changes it.
    private static let navigationLinkedKey = "navigationLinked"
    private static let blockedStatus = "배치 보호 중 · 모든 키 중지"
    private static let elgatoStatus = "Elgato 앱 실행 · USB 반납 중…"
    private var applications: NSKeyValueObservation?
    private var activity: NSObjectProtocol?
    private var generation: UInt64 = 0
    private var revision: UInt64 = 0
    private var deferredRevision = false
    private var images: [DeviceFace: KeyBitmaps] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        launcher.notice = { [weak self] message in self?.status = message }
        menuBar.install(for: self)
        // Load the board before anything else can start.
        startBackups()
        d200Controller.onHidden = { BatteryMonitor.shared.setD200Panel(false) }
        // Both the settings and the menu bar connect through this controller.
        d200Controller.onPermissionDenied = { [weak self] in
            guard let self, !isTerminating else { return }
            d200PermissionNotice.present()
        }
        d200Controller.configure(editor: workspace.d200) { [weak self] in
            self?.d200Faces() ?? Array(repeating: nil, count: D200Page.keyCount)
        }
        followNavigation()
        protection = editor.$diagnostic.sink { [weak self] failure in
            guard let self else { return }
            if failure != nil {
                self.blockKeys()
            } else if self.worker == nil, self.status == Self.blockedStatus {
                self.status = "배치를 불러왔습니다. MK.2를 다시 연결하세요."
            }
        }
        // Also set while the file only conflicts, and always before `diagnostic`.
        conflict = editor.$isProtected.sink { [weak self] isProtected in
            guard isProtected, let self else { return }
            editor.receiveDevicePlace(nil)
            recovery.stop(.protected)
        }
        feedback.onChange = { [weak self] in self?.presentFrame() }
        batteryChanges = BatteryMonitor.shared.$devices.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, screen.entries.contains(where: { $0?.battery != nil }) else { return }
                batch { self.render(onlyIfChanged: true) }
            }
        appChanges = AppRunState.changes.sink { [weak self] _ in
            guard let self, screen.entries.contains(where: { $0?.appBackground != nil }) else { return }
            batch { self.render(onlyIfChanged: true) }
        }
        displays.onTick = { [weak self] in self?.batch { self?.render(onlyIfChanged: true) } }
        NotificationCenter.default.addObserver(self, selector: #selector(feedbackStrengthChanged),
                                               name: FeedbackStrength.changed, object: nil)
        obs.onFeedback = { [weak self] value in
            // A held custom key owns the hint around it.
            guard let self, self.keys.press == nil else { return }
            self.feedback.followOBS(value)
        }
        obs.onRequestSent = { [weak self] key, started in
            self?.feedback.mark(.stopRequested, key: key, started: started, service: .obs)
        }
        discord.onRequestSent = { [weak self] key, started in
            self?.feedback.mark(.stopRequested, key: key, started: started, service: .discord)
        }
        obs.confirmHold = { [weak self] key, started, confirmed in
            self?.confirmHold(key, started: started, then: confirmed)
        }
        obs.onDisplayChange = { [weak self] in self?.serviceChanged() }
        discord.onDisplayChange = { [weak self] in self?.serviceChanged() }
        home.onDisplayChange = { [weak self] in self?.serviceChanged() }
        followQuota()
        let center = NSWorkspace.shared.notificationCenter
        applications = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
            DispatchQueue.main.async { self?.checkOwnership() }
        }
        center.addObserver(self, selector: #selector(sleeping), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(waking), name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(leavingSession),
                           name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        // A short lock can fall between two checks of the session. Without immediate delivery, these notices
        // would wait until ColaDeck is the active app.
        for (name, action) in [("com.apple.screenIsLocked", #selector(screenLocked)),
                               ("com.apple.screenIsUnlocked", #selector(screenUnlocked))] {
            DistributedNotificationCenter.default().addObserver(
                self, selector: action, name: Notification.Name(name), object: nil,
                suspensionBehavior: .deliverImmediately)
        }

        let policy = StartupPolicy(defaults: .standard, session: ConsoleSession.current(),
                                   elgatoRunning: officialAppRunning)
        switch policy.usb {
        case .skip: break
        case .occupied: if editor.diagnostic == nil { status = StartupPolicy.elgatoNotice }
        case .connect: if worker == nil { toggle(editor: editor) }
        }
        policy.restoreServices(home: home, discord: discord, obs: obs)
    }

    // MARK: Navigation shared with the editor

    private func followNavigation() {
        editor.navigationLinked = UserDefaults.standard.object(forKey: Self.navigationLinkedKey) as? Bool ?? true
        for model in [editor, workspace.d200] {
            model.isEditingNavigationTarget = { [weak self, weak model] in
                guard let self, let model, workspace.current === model else { return true }
                let window = menuBar.editorAnchor?.window
                return window?.attachedSheet != nil || NSApp.modalWindow != nil
                    || workspace.session.sheet(for: model) != nil
            }
            model.isChoosingAction = { [weak self, weak model] in
                guard let self, let model, workspace.current === model else { return true }
                return workspace.session.isUnfinished(in: model)
            }
            model.navigationInput = { [weak self] in
                NavigationInput(self?.menuBar.editorAnchor?.window?.firstResponder)
            }
            model.finishTextInput = { [weak self, weak model] in
                guard let self, workspace.current === model, let window = menuBar.editorAnchor?.window,
                      NavigationInput(window.firstResponder) == .text else { return false }
                return window.makeFirstResponder(nil) && NavigationInput(window.firstResponder) == .idle
            }
        }
        editor.onBrowse = { [weak self] place in self?.browseDevice(place) }
        // The device may have moved while D200 was shown. Also published before the new value is stored.
        editorSelection = workspace.$selected.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshEditorLocation() }
        // Published before the new value is stored, so this has to run a moment later.
        navigationSetting = editor.$navigationLinked.dropFirst().removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] linked in
                UserDefaults.standard.set(linked, forKey: Self.navigationLinkedKey)
                // Unlinking already cancelled the old request synchronously. A new local click may follow it.
                if linked, self?.editor.navigationLinked == true { self?.refreshEditorLocation() }
            }
    }

    /// Whether the device and the editor may move each other right now.
    private var canLinkNavigation: Bool {
        workspace.selected == .mk2 && editor.navigationLinked && worker?.acceptingInput == true && generation != 0
            && !asleep && !stopping && !recovering && !handingOff && !isTerminating
            && !editor.isProtected && editor.diagnostic == nil && board == editor.layout
            && screen.session == .unlocked && ConsoleSession.current() == .unlocked
    }

    /// Gives the editor the place of the device, or nil to drop one that it has not shown yet.
    func refreshEditorLocation() {
        editor.receiveDevicePlace(canLinkNavigation ? screen.place : nil)
    }

    /// The user has opened a page or folder in the editor. The device follows without running any key.
    private func browseDevice(_ place: DeviceScreen.Place) {
        // This is newer than any movement of the device that the editor has yet to show.
        editor.receiveDevicePlace(nil)
        var next = screen
        guard editor.canSendBrowse, canLinkNavigation, place != screen.place,
              next.browse(to: place, board: board) else { return }
        batch {
            abandonInput()
            feedback.clear()
            pressed = []
            screen = next
            // A new revision, even for identical keys, so that a key held now counts only after its release.
            render()
        }
    }

    /// Independent of USB: saved keys keep their usage current even before a device connects.
    private func followQuota() {
        quota.onChange = { [weak self] in self?.batch { self?.render(onlyIfChanged: true) } }
        quotaFollower.onChange = { [weak self] scope in
            guard let self else { return }
            if let scope {
                self.quota.configure(accounts: scope.accounts, session: scope.session)
            } else {
                self.quota.stop()
            }
        }
        let d200 = workspace.d200
        quotaBoard = editor.$layout.combineLatest(editor.$diagnostic)
            .combineLatest(d200.$layout.combineLatest(d200.$diagnostic, d200.$isProtected), d200Controller.$connected)
            .sink { [weak self] mk2, other, connected in
                self?.quotaFollower.follow(mk2.1 == nil ? mk2.0 : nil,
                    d200: connected && other.1 == nil && !other.2 ? other.0 : nil)
            }
    }

    private func serviceChanged() {
        batch {
            checkConnections()
            render(onlyIfChanged: true)
        }
    }

    /// Also called before a key-down is recorded, so that a change from before it cannot affect it.
    private func checkConnections() {
        // `ready` also drops while Home Assistant rereads its states on the same connection.
        feedback.follow(.home, connection: home.generation)
        // Discord and OBS always report a loss before they can connect again.
        feedback.follow(.discord, connection: discord.voice == nil ? nil : 0)
        feedback.follow(.obs, connection: obs.ready ? 0 : nil)
    }

    private var officialAppRunning: Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier?.lowercased() == ElgatoHandoff.identifier.lowercased()
        }
    }

    private func checkOwnership() {
        guard worker != nil || recovering, !stopping, officialAppRunning else { return }
        recovery.stop(.officialApp)
        guard let worker, !stopping else { return }
        cancelMulti()
        launcher.cancel()
        obs.cancelInput()
        discord.cancelInput()
        stopping = true
        editor.receiveDevicePlace(nil)
        returnNotice = StartupPolicy.elgatoNotice
        status = Self.elgatoStatus
        worker.stop()
    }

    @objc private func screenLocked() { leave(.locked) }
    @objc private func screenUnlocked() { sessionWatch.observe(.unlocked); backups.notify(); d200Backups.notify() }
    @objc private func leavingSession() { leave(.unknown) }

    private func leave(_ session: ConsoleSession) {
        handoffTask?.cancel()
        editor.receiveDevicePlace(nil)
        editor.invalidateTargetPicks()
        workspace.d200.receiveDevicePlace(nil)
        workspace.d200.invalidateTargetPicks()
        backups.locked()
        d200Backups.locked()
        sessionWatch.observe(session)
    }

    @objc private func sleeping() {
        asleep = true
        editor.receiveDevicePlace(nil)
        handoffTask?.cancel()
        editor.invalidateTargetPicks()
        workspace.d200.receiveDevicePlace(nil)
        workspace.d200.invalidateTargetPicks()
        backups.locked()
        d200Backups.locked()
        worker?.suspend(true)
        sessionWatch.observe(.unknown)
        recovery.sleep(true)
        quotaFollower.sleep(true)
        feedback.clear()
        resetKeys()
        launcher.cancel()
        obs.sleep(true)
        discord.sleep(true)
        home.systemWillSleep()
    }
    @objc private func waking() {
        asleep = false
        worker?.suspend(false)
        recovery.sleep(false)
        quotaFollower.sleep(false)
        obs.sleep(false)
        discord.sleep(false)
        home.systemDidWake()
    }

    /// The app goes on in the menu bar, with all unsaved input.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Another request to quit can arrive while the first one is still being answered.
    private func mayQuit() -> Bool {
        guard !isReviewingQuit else { return false }
        isReviewingQuit = true
        defer { isReviewingQuit = false }
        return quitGuard.allowsQuit(workspace, settings: .shared, reveal: { menuBar.openEditor() })
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Nothing has been shut down yet, so the app can simply go on.
        guard isTerminating || mayQuit() else { return .terminateCancel }
        // Every path below ends the app, and shutting Discord down can take a while.
        isTerminating = true
        restart.quitApproved()
        handoffTask?.cancel()
        appChanges = nil
        batteryChanges = nil
        BatteryMonitor.shared.setPanel(false)
        recovery.stop(.quitting)
        cancelMulti()
        d200Controller.diagnostics.stop()
        quotaBoard = nil
        quotaFollower.follow(nil)
        backups.preferencesChanged()
        d200Backups.preferencesChanged()
        guard discord.needsShutdown || backups.writing || d200Backups.writing
                || d200Controller.connected || d200Controller.busy else { return .terminateNow }
        discord.disconnect()
        Task { @MainActor in
            await d200Controller.shutdown()
            let deadline = ContinuousClock.now + .seconds(5)
            while discord.active && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(30))
            }
            if discord.active || discord.warning {
                let alert = NSAlert()
                alert.messageText = "Discord 마이크 상태를 확인하지 못했습니다"
                alert.informativeText = "마이크가 열려 있을 수 있습니다. Discord에서 직접 음소거를 확인하세요."
                alert.addButton(withTitle: "종료")
                alert.runModal()
            }
            async let mk2Writes: Void = backups.prepareToQuit()
            async let d200Writes: Void = d200Backups.prepareToQuit()
            _ = await (mk2Writes, d200Writes)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        isTerminating = true
        handoffTask?.cancel()
        appChanges = nil
        batteryChanges = nil
        BatteryMonitor.shared.setPanel(false)
        recovery.stop(.quitting)
        cancelMulti()
        launcher.cancel()
        quota.stop()
        discord.disconnect()
        obs.disconnect()
        home.disconnect()
        worker?.shutdown()
        finish()
        // Last, because a failure shows an alert.
        restart.appWillTerminate()
    }

    /// Releases active holds and returns USB. A reload never reconnects by itself,
    /// so no key held across the failure can reach the new board.
    private func blockKeys() {
        // Set first: cancelling input can request a feedback frame of the old board.
        if worker != nil { stopping = true }
        editor.receiveDevicePlace(nil)
        launcher.cancel()
        obs.cancelInput()
        discord.cancelInput()
        resetKeys()
        baseFrame = nil
        feedback.clear()
        pressed = []
        board = Board(first: [])
        screen.refresh(board)
        status = Self.blockedStatus
        worker?.stop()
    }

    // A request owns the transfer until its last await returns. Cancellation is sticky
    // across a lock/unlock pair, even if verification was still in progress.
    func openElgato() {
        guard !isTerminating, !stopping, !handingOff else { return }
        handoffFailure = nil
        handingOff = true
        editor.receiveDevicePlace(nil)
        // Freeze presses now, including a hold whose confirmation is already queued.
        // Keep an existing connection until the official target has been verified.
        abandonInput()
        feedback.clear()
        pressed = []
        handoffTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.ignoreInputThrough = HIDReport.now
                self.handoffTask = nil
                self.handingOff = false
            }
            let handoff = ElgatoHandoff(
                unlocked: { !self.isTerminating && ConsoleSession.current() == .unlocked },
                release: { self.releaseForElgato() },
                readiness: { self.handoffReadiness }
            )
            let result = await handoff.perform()
            if !self.isTerminating { self.status = result.message }
        }
    }

    private func releaseForElgato() {
        recovery.stop(.user)
        if worker != nil { stopping = true }
        editor.receiveDevicePlace(nil)
        abandonInput()
        feedback.clear()
        pressed = []
        status = "동작 정리 및 USB 반납 확인 중…"
        worker?.stop()
    }

    private var handoffReadiness: ElgatoHandoff.Readiness {
        if let handoffFailure { return .failed(handoffFailure.message) }
        let usb = usbRelease.readiness(workerActive: worker != nil || stopping || recovering)
        guard usb == .ready else { return usb }
        if discord.uncertainHold {
            return .failed("Discord 임시 동작의 종료를 확인하지 못해 Elgato를 열지 않았습니다.")
        }
        if discord.inputBusy ||
           launcher.hasPendingAction || multiRunner.key != nil { return .waiting }
        return .ready
    }

    func toggle(editor: EditorModel) {
        guard editor === self.editor, !handingOff else { return }
        guard !recovering else { return stopRecovery() }
        // Whatever the user decides here, a later removal starts with new limits.
        recovery.stop(.user)
        if let worker {
            cancelMulti()
            launcher.cancel()
            obs.cancelInput()
            discord.cancelInput()
            stopping = true
            self.editor.receiveDevicePlace(nil)
            status = "반납 중…"
            worker.stop()
            return
        }
        guard !editor.isProtected else {
            status = editor.diagnostic == nil ? "배치 파일을 확인하세요." : Self.blockedStatus
            return
        }
        guard !officialAppRunning else {
            status = StartupPolicy.elgatoNotice
            return
        }
        status = "MK.2 연결 중…"
        returnPlace = nil
        connect()
    }

    /// Starts the only worker. With `expected`, it opens no other device and reports when all keys are released.
    private func connect(recovering expected: DeckIdentity? = nil) {
        guard worker == nil else { return }
        isConnected = true
        board = editor.layout
        observation = editor.$layout.dropFirst().sink { [weak self] layout in
            guard let self else { return }
            // Keep a deferred request across a save. It will read the refreshed route on dismissal.
            let wasRunning = self.multiRunner.key != nil
            self.obs.cancelInput()
            self.discord.cancelInput()
            self.resetKeys()
            // New timing applies only to presses that start after this.
            self.board = layout
            self.screen.refresh(layout)
            self.baseFrame = nil
            self.feedback.clear()
            self.render()
            if wasRunning { self.line.show("배치가 바뀌어 다중 동작 중지함", for: UUID()) }
        }
        stayActive(true)
        connection &+= 1
        brightnessFailed = false
        let id = connection
        let device = DeckWorker(recovering: expected, ready: { [weak self] isReady in
            DispatchQueue.main.async { [weak self] in self?.workerReady(isReady, from: id) }
        }, interrupted: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.connection == id, self.worker != nil else { return }
                self.editor.receiveDevicePlace(nil)
                self.abandonInput()
                self.feedback.clear()
                self.pressed = []
            }
        }, notify: { [weak self] event in
            DispatchQueue.main.async { [weak self] in self?.receive(event, from: id) }
        })
        worker = device
        shortcutFocus.start()
        device.setBrightness(BrightnessSettings.load(from: .standard))
        device.start()
    }

    /// Passes on settings the user has just applied. Returns false if no device will get them now;
    /// the next connection loads the saved ones.
    func applyBrightness(_ settings: BrightnessSettings) -> Bool {
        guard let worker, !stopping else { return false }
        worker.setBrightness(settings)
        return true
    }

    /// Keeps App Nap from delaying input and the search for a removed device.
    private func stayActive(_ isActive: Bool) {
        if isActive, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Stream Deck USB input"
            )
        } else if !isActive, let current = activity {
            ProcessInfo.processInfo.endActivity(current)
            activity = nil
        }
    }

    // MARK: Recovery after an accidental removal (AC-050)

    func setRecoveryEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: USBRecovery.enabledKey)
        recoveryEnabled = enabled
        if !enabled { recovery.stop(.disabled) }
    }

    func stopRecovery() { recovery.stop(.user) }

    private func makeRecovery() -> USBRecovery {
        let recovery = USBRecovery(environment: USBRecovery.Environment(
            console: { [weak self] in
                let session = ConsoleSession.current()
                self?.sessionWatch.observe(session)
                return session
            },
            obstacle: { [weak self] in self?.recoveryObstacle },
            open: { [weak self] identity in self?.connect(recovering: identity) }
        ))
        recovery.onChange = { [weak self] in self?.recoveryChanged() }
        recovery.onStop = { [weak self] reason in self?.recoveryStopped(reason) }
        return recovery
    }

    private var recoveryObstacle: USBRecovery.Reason? {
        if handingOff && worker == nil { return .user }
        return USBRecovery.obstacle(quitting: isTerminating, enabled: recoveryEnabled, isProtected: editor.isProtected,
                             officialApp: officialAppRunning)
    }

    private func recoveryChanged() {
        if recoveryHistory != recovery.history { recoveryHistory = recovery.history }
        if recovering != recovery.isActive { recovering = recovery.isActive }
        if let progress = recovery.progress {
            stayActive(progress != .paused)
            status = progress.text
        } else if worker == nil {
            stayActive(false)
        }
    }

    private func recoveryStopped(_ reason: USBRecovery.Reason) {
        returnPlace = nil
        guard let worker else {
            status = reason.notice
            return
        }
        stopping = true
        editor.receiveDevicePlace(nil)
        worker.stop()
        abandonInput()
        returnNotice = reason.notice
        status = reason == .officialApp ? Self.elgatoStatus : "반납 중…"
    }

    private func workerReady(_ isReady: Bool, from id: UInt64) {
        guard worker != nil, id == connection, !stopping, recovering else { return }
        recovery.ready(isReady)
        if !recovering {
            showPageStatus()
            refreshEditorLocation()
        }
    }

    private func connectionEnded(_ error: USBError?, of worker: DeckWorker) {
        let wasStopping = stopping
        usbRelease.ended(error, didConnect: worker.didConnect)
        if handingOff, let error { handoffFailure = error }
        let identity = worker.identity, didConnect = worker.didConnect, removed = worker.removed
        // A worker that never showed a page leaves the place of the one before it.
        returnPlace = screen.place ?? returnPlace
        finish()
        if recovery.isActive { return recovery.ended(error, removed: removed) }
        if !wasStopping, recovery.begin(after: error, identity: identity, didConnect: didConnect, removed: removed) {
            return
        }
        returnPlace = nil
        let ended = editor.diagnostic == nil ? returnNotice ?? "USB 반납 완료" : Self.blockedStatus
        returnNotice = nil
        // Stopping a recovery interrupts its worker, which is no failure.
        let failure = wasStopping && error == .interrupted ? nil : error
        status = failure?.message ?? ended
    }

    /// Drops everything that a key has started or may still start.
    private func abandonInput() {
        launcher.cancel()
        obs.cancelInput()
        discord.cancelInput()
        resetKeys()
    }

    private func receive(_ event: DeckEvent, from id: UInt64) {
        guard let worker, id == connection else { return }
        // Also counts while stopping or with a blocked board. Leaves `status` to the connection.
        if case .brightnessFailed(let failed) = event {
            brightnessFailed = failed
            return
        }
        if case .ended(let error) = event { return connectionEnded(error, of: worker) }
        if case .session(let state, _) = event, state != .unlocked { handoffTask?.cancel() }
        guard !stopping, editor.diagnostic == nil else { return }
        batch { handle(event) }
    }

    private func handle(_ event: DeckEvent) {
        switch event {
        case .holding, .input:
            guard !handingOff else { return }
            if case .input(_, _, _, _, _, _, let time) = event, time <= ignoreInputThrough { return }
            // Sent before the worker noticed that the device is gone, or before a recovered one is ready.
            guard worker?.acceptingInput == true, !recovering else { return abandonInput() }
        default: break
        }
        switch event {
        case .holding(let query):
            guard let check = holdCheck, check.query == query else { return }
            holdCheck = nil
            guard query.generation == generation, query.revision == revision else { return }
            check.confirmed()
        case .session(let state, let id):
            resetKeys()
            launcher.cancel()
            obs.cancelInput()
            discord.cancelInput()
            feedback.clear()
            // Images drawn for the previous session may contain values that this one must not show.
            images.removeAll()
            overlays.removeAll()
            generation = id
            quotaFollower.check()
            screen.transition(to: state, board: board)
            if let place = returnPlace, sessionWatch.isUnbroken { screen.restore(place, board: board) }
            returnPlace = nil
            sessionWatch.begin(state)
            render()
            refreshEditorLocation()
        case .physical(let physical, let time):
            feedback.observe(physical, at: time)
            _ = stopMulti(multi.observe(physical))
        case .input(let id, let version, let down, let held, let physical, let wasClear, let time):
            // A release counts for the decoration even if it belongs to an older frame.
            feedback.observe(physical, at: time)
            // Pressing the key of a running list again stops it, even on a frame that a step has just replaced.
            let stopped = stopMulti(multi.observe(physical).union(down))
            guard id == generation, version == revision else { return }
            pressed = held
            if !down.isEmpty {
                lastDown = time
                checkConnections()
                feedback.press(down, at: time)
                if let stopped { feedback.mark(.cancelled, key: stopped, started: time) }
            }
            guard HIDReport.now - time < 0.5 else {
                let interrupted = keys.press != nil
                if let key = multiRunner.key { _ = stopMulti([key]) }
                resetKeys()
                launcher.cancel()
                obs.cancelInput()
                discord.cancelInput()
                if interrupted { follow(.interrupted, time: time) }
                return
            }
            let timed = keys.press != nil
            var outputs = OBSKeys.Targets()
            var recipients = HAKeys.Shortcuts()
            var lists = HAKeys.Multis()
            if !timed {
                // First, so that as little as possible can change after the key-down.
                recipients = shortcuts.recipients(down: down, physical: physical, entries: screen.entries,
                                                  screen: screen.session, pressed: time)
                if stopped == nil {
                    lists = multiKeys.lists(down: down, physical: physical, entries: screen.entries,
                                            screen: screen.session, board: board, pressed: time)
                }
                // Nothing may start until a key with a long press has been decided.
                if !discord.hasPress, !obs.hasPress, down.count == 1, physical == held, down == held, let index = down.first,
                   screen.entries.indices.contains(index), let entry = screen.entries[index], entry.longAction == nil,
                   launcher.consume(entry, screen: screen.session) { return }
                if !discord.hasPress {
                    obs.input(down: down, held: physical, entries: screen.entries, screen: screen.session,
                              time: time, wasClear: wasClear, commonTiming: board.usesCommonTiming,
                              settings: board.timing)
                }
                discord.input(down: down, held: held, entries: screen.entries, screen: screen.session, time: time,
                              from: .mk2(connection))
                let depth = screen.path.count
                if let key = down.first, screen.press(down, physical: physical, board: board) {
                    cancelMulti()
                    showPage(openedBy: key, started: time, from: depth)
                    return
                }
                // That press has done its work. Without a key-down here, its release does nothing either.
                guard stopped == nil else { return }
                outputs = obs.targets(at: time, screen: screen.session)
            }
            let outcome = keys.input(down: down, held: held, physical: physical, entries: screen.entries,
                                     commonTiming: board.usesCommonTiming, settings: board.timing,
                                     generation: home.generation, outputs: outputs, shortcuts: recipients,
                                     multis: lists, now: time)
            follow(outcome, time: time)
            if !timed, let press = keys.press { startTimer(press, generation: id, revision: version) }
        case .ended, .brightnessFailed: break
        }
    }

    private func startTimer(_ press: HAKeys.Press, generation id: UInt64, revision version: UInt64) {
        holdTimer?.cancel()
        holdTimer = Task { [weak self] in
            for delay in press.timing.steps {
                let due = press.started + delay
                // A sleep can end slightly early on the HID clock.
                while HIDReport.now < due {
                    do { try await Task.sleep(for: .seconds(due - HIDReport.now)) } catch { return }
                }
                guard !Task.isCancelled, let self, self.generation == id, self.revision == version,
                      self.keys.press == press, !self.stopping else { return }
                let now = HIDReport.now
                if press.timing.actsWhileHeld {
                    guard now - due < PressTiming.maxTimerDelay else { return }
                    // Without an answer the press stays, and its release decides.
                    self.confirmHold(press.key, started: press.started) { [weak self] in
                        self?.runHeld(press, due: due)
                    }
                    return
                }
                self.follow(self.keys.elapsed(now: now), time: now)
            }
        }
    }

    private func confirmHold(_ key: Int, started: TimeInterval, then confirmed: @escaping @MainActor () -> Void) {
        guard let worker, !stopping else { return }
        let query = HoldQuery(generation: generation, revision: revision, key: key, started: started)
        holdCheck = (query, confirmed)
        worker.confirm(query)
    }

    /// Runs the long action of a key that the worker has just confirmed as held.
    private func runHeld(_ press: HAKeys.Press, due: TimeInterval) {
        let now = HIDReport.now
        // An input delivered before the confirmation may have decided or ended this press.
        guard keys.press == press, !stopping, !handingOff, now - due < PressTiming.maxTimerDelay else { return }
        guard ConsoleSession.current() == screen.session else {
            resetKeys()
            follow(.interrupted, time: now)
            return
        }
        follow(keys.elapsed(now: now), time: now)
    }

    /// Drops the press in progress and the running list. Whatever ends one here ends the other.
    private func resetKeys() {
        cancelMulti()
        holdTimer?.cancel()
        holdTimer = nil
        holdCheck = nil
        keys = HAKeys()
    }

    // MARK: Lists

    private var multiPlace: MultiProgress.Place {
        MultiProgress.Place(generation: generation, page: screen.page, path: screen.path)
    }

    private func startMulti(_ press: HAKeys.Press, longPress: Bool) {
        guard screen.session == .unlocked, ConsoleSession.current() == .unlocked else { return }
        func refuse(_ reason: String) {
            line.show(reason, for: UUID())
            feedback.mark(.cancelled, key: press.key, started: press.started)
        }
        guard multiRunner.key == nil else { return refuse("다른 다중 동작이 실행 중입니다.") }
        guard let start = press.multis.list(longPress: longPress), start.list.isValid,
              press.action(longPress: longPress) == .multi(start.list.id),
              board.multi(start.list.id) == start.list
        else { return refuse("다중 동작을 확인하지 못했습니다. 다시 누르세요.") }
        let id = multi.begin(start.list, key: press.key, longPress: longPress, started: press.started, at: multiPlace)
        multiRunner.start(start.list, key: press.key, captured: start.captured, local: start.local,
                          home: home, obs: obs, discord: discord, launcher: launcher,
                          isValid: { [weak self] in self?.allowsMulti(id) ?? false },
                          navigate: { [weak self] command in self?.finishMulti(id, with: command) ?? false },
                          update: { [weak self] text, step in self?.updateMulti(id, text, step: step) })
        guard multiRunner.key == press.key else {
            multi.cancel()
            return refuse("다중 동작을 시작하지 못했습니다.")
        }
        feedback.mark(.stopRequested, key: press.key, started: press.started)
    }

    /// Asked directly before each step and after each wait.
    private func allowsMulti(_ id: UUID) -> Bool {
        worker?.acceptingInput == true && !stopping && editor.diagnostic == nil && screen.session == .unlocked
            && multi.allows(id, at: multiPlace, board: board) && ConsoleSession.current() == .unlocked
    }

    private func finishMulti(_ id: UUID, with command: MultiCommand) -> Bool {
        guard allowsMulti(id), let run = multi.run else { return false }
        let depth = screen.path.count
        guard screen.finish(command, from: run.key, longPress: run.longPress, board: board) else { return false }
        multi.moved(to: multiPlace)
        batch { showPage(openedBy: run.key, started: run.started, from: depth) }
        return true
    }

    private func updateMulti(_ id: UUID, _ text: String, step: String?) {
        switch multi.update(id, status: text, step: step) {
        case .ignored: break
        case .late: line.update(id, with: text)
        case .shown:
            // The redraw can replace the text, so it goes first.
            batch { render(onlyIfChanged: true) }
            line.show(text, for: id)
        }
    }

    /// Returns the key of the list if it is among those that went down, after stopping it.
    private func stopMulti(_ down: Set<Int>) -> Int? {
        guard let key = multiRunner.key, down.contains(key) else { return nil }
        cancelMulti()
        render(onlyIfChanged: true)
        line.show("다중 동작 중지함", for: UUID())
        return key
    }

    /// Does not redraw. Forgets the run first, so nothing it still reports can reach the screen.
    /// Also ends a test, because it uses the same runner.
    private func cancelMulti() {
        multi.cancel()
        multiTest.stop("기기 조작이나 연결·배치 상태가 바뀌어 테스트를 중지했습니다.")
        multiRunner.cancel()
    }

    // MARK: Test of a list

    private var multiTestHost: MultiTestHost {
        MultiTestHost(
            interruption: { [weak self] in self?.testInterruption() },
            refusal: { [weak self] in self?.testRefusal() },
            problem: { [home, obs, discord] list in
                MultiTestCheck(home: home, obs: obs, discord: discord).problem(in: list)
            },
            peers: { [home, obs, discord, launcher, shortcutFocus] list in
                let local = MultiLocal(focus: shortcutFocus, forbidden: ProcessInfo.processInfo.processIdentifier)
                // The click stands for the key-down. Only fixed apps can be found, since `MultiTestCheck`
                // refuses shortcuts for the current app, which is the editor.
                return MultiPeers(captured: local.capture(list, pressed: HIDReport.now), local: local, home: home,
                                  obs: obs, discord: discord, launcher: launcher)
            }
        )
    }

    private func testInterruption() -> String? {
        if isTerminating { return "ColaDeck을 종료하는 중입니다." }
        if editor.diagnostic != nil { return "배치 파일을 확인하세요." }
        return ConsoleSession.current() == .unlocked ? nil : "Mac 잠금 해제를 확인하지 못했습니다."
    }

    private func testRefusal() -> String? {
        if stopping || handingOff { return "USB 반납이 끝난 뒤 다시 실행하세요." }
        // The device coming back would end the test.
        if recovering { return "USB 재연결이 끝난 뒤 다시 실행하세요." }
        // The first session of a new connection ends every list.
        if worker != nil, generation == 0 { return "MK.2 연결이 끝난 뒤 다시 실행하세요." }
        if multiRunner.key != nil { return "키로 시작한 다중 동작이 끝난 뒤 다시 실행하세요." }
        if keys.press != nil || obs.hasPress || discord.hasPress { return "누르고 있는 키를 뗀 뒤 다시 실행하세요." }
        return nil
    }

    private func follow(_ outcome: HAKeys.Outcome, time: TimeInterval) {
        if case .none = outcome { return }
        batch {
            switch outcome {
            case .none: break
            case .armed(let key):
                // The warning means the threshold was reached, not that the service is ready.
                // Home Assistant may be resyncing on the same connection and be ready again by the release.
                // A press that outlived its connection is refused by `feedback` itself.
                let service = keys.press.flatMap { screen.warningService(for: $0, board: board) }
                feedback.mark(.warning, key: key, started: keys.press?.started, service: service)
            case .cancelled(let key): feedback.mark(.cancelled, key: key)
            case .interrupted: feedback.disarm()
            case .run(let press, let longPress):
                feedback.disarm()
                perform(press, longPress: longPress, time: time)
            }
            // Paint a frame that was put off to keep the key-up of this press.
            if keys.press == nil && deferredRevision { render(onlyIfChanged: true) }
        }
    }

    /// Draws the new page. Of all feedback, only that of the press that led here stays.
    private func showPage(openedBy key: Int, started: TimeInterval, from depth: Int) {
        feedback.carry(key, started: started, as: screen.path.count > depth ? .folderOpened : .pressed)
        render()
        editor.deviceDidBrowse(refreshDevice: refreshEditorLocation)
    }

    /// Carries out only the chosen action. The other one never launches or changes anything.
    private func perform(_ press: HAKeys.Press, longPress: Bool, time: TimeInterval) {
        // A timer may get here after the device is gone.
        guard worker?.acceptingInput == true, !stopping, editor.diagnostic == nil,
              let action = press.action(longPress: longPress) else { return }
        switch action {
        case .folder, .previousPage, .nextPage:
            let depth = screen.path.count
            guard screen.open(press.key, longPress: longPress, board: board) else { return }
            cancelMulti()
            showPage(openedBy: press.key, started: press.started, from: depth)
        case .ha, .preset:
            screen.runHome(press, longPress: longPress, board: board, home: home, feedback: feedback)
        case .obs(let output):
            if let target = press.outputs[output] {
                // The client reports the request once it is really sent.
                _ = obs.runShort(output, expecting: target, screen: screen.session, key: press.key,
                                 started: press.started)
            } else {
                // Also requires both the frame and the console to be unlocked.
                _ = launcher.consume(action, screen: screen.session)
            }
        case .discord(let binding):
            guard !launcher.consume(action, screen: screen.session) else { return }
            discord.run(binding, key: press.key, visible: press.entry.visible, screen: screen.session,
                        pressed: press.started, time: time)
        case .local(.shortcut(let binding)):
            switch shortcuts.run(binding, for: press, longPress: longPress, screen: screen.session) {
            case .sent:
                line.show("단축키 요청함", for: UUID())
                feedback.mark(.stopRequested, key: press.key, started: press.started)
            case .failed(let reason):
                line.show(reason, for: UUID())
                feedback.mark(.cancelled, key: press.key, started: press.started)
            case .ignored: break
            }
        case .local(.quit(let target)):
            let request = UUID()
            let outcome = quitApp.run(target, screen: screen.session, isCurrent: {
                self.worker?.acceptingInput == true && !self.stopping && !self.handingOff && !self.isTerminating && self.editor.diagnostic == nil
            }) { [weak self] result in
                self?.line.update(request, with: result.rawValue)
            }
            switch outcome {
            case .requested:
                line.show("앱 종료 요청함", for: request)
                feedback.mark(.stopRequested, key: press.key, started: press.started)
            case .failed(let reason):
                line.show(reason.rawValue, for: request)
                feedback.mark(.cancelled, key: press.key, started: press.started)
            case .ignored: break
            }
        case .local(let action):
            let request = UUID()
            let outcome = local.run(action, screen: screen.session) { [weak self] in
                self?.line.update(request, with: action.failureNotice)
            }
            switch outcome {
            case .sent:
                line.show("\(action.label) 요청함", for: request)
                feedback.mark(.stopRequested, key: press.key, started: press.started)
            case .failed:
                line.show(action.failureNotice, for: request)
                feedback.mark(.cancelled, key: press.key, started: press.started)
            case .ignored: break
            }
        case .multi: startMulti(press, longPress: longPress)
        case .quota:
            // Also moves the coordinator to a session that changed since the key-down.
            guard let console = quotaFollower.check()?.session else { return }
            // Never tells why, since the reason would reveal something about the accounts.
            let refusal = "지금은 사용량을 새로 확인할 수 없습니다."
            guard let binding = screen.quotaBinding(for: press, longPress: longPress, console: console,
                                                    board: board) else {
                if screen.refusesQuota(for: press, longPress: longPress, console: console, board: board) {
                    line.show(refusal, for: UUID())
                    feedback.mark(.cancelled, key: press.key, started: press.started)
                }
                return
            }
            if quota.request(binding.target, session: console) {
                line.show("사용량 확인 요청함", for: UUID())
                feedback.mark(.stopRequested, key: press.key, started: press.started)
            } else {
                line.show(refusal, for: UUID())
            }
        }
    }

    private func displayTiles() -> [DeviceFace?] {
        var faces = screen.entries.enumerated().map { index, entry in
            entry.map { face($0, at: index) }
        }
        let visible = Set(faces.indices.filter { faces[$0] != nil })
        for index in visible {
            faces[index]?.isolated = NeighborFeedback(key: index, phase: .pressed)
                .positions(session: screen.session, visible: visible).isEmpty
        }
        return faces
    }

    private func bitmaps(_ tiles: [DeviceFace?]) -> [KeyBitmaps?] {
        let strength = FeedbackStrength.current
        var next: [DeviceFace: KeyBitmaps] = [:]
        let result: [KeyBitmaps?] = tiles.map { tile in
            guard let tile else { return nil }
            if let cached = images[tile] ?? next[tile] {
                next[tile] = cached
                return cached
            }
            guard let up = KeyRenderer.jpeg(tile.tile, pressed: false, state: tile.drawnState, value: tile.drawnValue,
                                            quota: tile.quota, backgroundRGB: tile.backgroundRGB),
                  let down = KeyRenderer.jpeg(tile.tile, pressed: true, state: tile.drawnState, value: tile.drawnValue,
                                              feedback: .pressed, strength: strength,
                                              isolated: tile.isolated, quota: tile.quota) else { return nil }
            let pair = KeyBitmaps(up: up, down: down)
            next[tile] = pair
            return pair
        }
        images = next
        return result
    }

    private func d200Faces() -> [DeviceFace?] {
        let model = workspace.d200
        guard !isTerminating, !asleep, !model.isProtected, model.diagnostic == nil,
              ConsoleSession.current() == .unlocked else {
            BatteryMonitor.shared.setD200Panel(false)
            return Array(repeating: nil, count: D200Page.keyCount)
        }
        let board = model.layout
        if d200Screen.session != .unlocked { d200Screen.transition(to: .unlocked, board: board) }
        d200Screen.refresh(board)
        if workspace.current === model, let place = model.savedDisplayPlace {
            _ = d200Screen.browse(to: place, board: board)
        }
        let screen = d200Screen
        BatteryMonitor.shared.setD200Panel(screen.entries.indices.contains { screen.battery(at: $0, board: board) != nil })
        return screen.entries.enumerated().map { index, entry in
            entry.map { face($0, at: index, screen: screen, board: board) }
        }
    }

    private func face(_ entry: Entry, at index: Int) -> DeviceFace {
        face(entry, at: index, screen: screen, board: board)
    }

    private func face(_ entry: Entry, at index: Int, screen: DeviceScreen, board: Board) -> DeviceFace {
        let services = ServiceReader(discord: discord, obs: obs, quota: { [quota] target, now in
            quota.presentation(target, at: now)
        })
        var face = DeviceFace(entry, at: index, screen: screen, board: board, home: home, services: services)
        face.backgroundRGB = screen.background(at: index, board: board).flatMap { AppRunState.color($0) }
        if let battery = screen.battery(at: index, board: board) {
            face.applyBattery(BatteryFace(battery, percent: BatteryMonitor.shared.percent(battery)))
        }
        if board.grid == .mk2, let step = multi.shownStep(at: index, on: screen.page) {
            face.show(progress: step, of: entry, at: index, screen: screen, board: board, home: home,
                      services: services)
        }
        return face
    }

    private func render(onlyIfChanged: Bool = false) {
        guard worker != nil, generation != 0, !stopping, editor.diagnostic == nil else { return }
        if !onlyIfChanged { baseFrame = nil }
        BatteryMonitor.shared.setPanel(screen.entries.indices.contains { screen.battery(at: $0, board: board) != nil })
        let tiles = displayTiles()
        let holding = discord.hasPress || obs.hasPress || keys.press != nil
        // Avoid dropping a physical release while a temporary action owns the key.
        // Once released, require a fully painted frame before accepting another down.
        let plan = RepaintPlan(from: visibleTiles, to: tiles, onlyIfChanged: onlyIfChanged, holding: holding,
                               deferred: deferredRevision, screen: screen)
        if onlyIfChanged && !plan.flush && tiles == visibleTiles { return }
        if plan.valuesOnly && !displays.admits() { return }
        deferredRevision = plan.isDeferred
        visibleTiles = tiles
        // Battery changes already request a repaint. Only expiring values need the short timer.
        displays.drawn(hasValues: tiles.indices.contains {
            tiles[$0]?.quota != nil || (tiles[$0]?.value != nil && screen.entries[$0]?.battery?.icon != true)
        })
        if !plan.keepsInput {
            if !onlyIfChanged { launcher.cancel(); obs.resetFrame() }
            discord.cancelInput()
            keys.cancel()
            holdTimer?.cancel()
            pressed = []
            revision &+= 1
            // The cancelled press can no longer run its long action.
            feedback.disarm()
        }
        let keys = bitmaps(tiles)
        baseFrame = DeckFrame(generation: generation, revision: revision, keys: keys)
        presentFrame()
        showPageStatus(onlyIfChanged: onlyIfChanged, valuesOnly: plan.displayOnly)
    }

    private func showPageStatus(onlyIfChanged: Bool = false, valuesOnly: Bool = false) {
        // Until a recovered device is ready, the status tells what to do.
        guard !recovering, let frame = baseFrame else { return }
        guard let page = screen.page else {
            status = screen.session == .locked ? "잠금 · 모든 페이지 숨김" : "세션 미확인 · 화면 차단"
            return
        }
        let name = board.folderName(page) ?? board.pageLabel(page)
        let mode = screen.session == .locked ? "잠금" : "일반"
        let imageFailed = zip(frame.keys, visibleTiles).contains { $0.0 == nil && $0.1 != nil }
        // The changes a list makes to the keys must not hide how far it is or how it ended.
        if onlyIfChanged, !imageFailed, multi.owns(line.text) { return }
        line.showPage("MK.2 · \(mode) · \(name)", valuesOnly: valuesOnly, imageFailed: imageFailed)
    }

    // Keep feedback out of render(): changing a decoration must not replace
    // the input revision, reset key gates, or cancel an in-flight service action.
    private func presentFrame() {
        guard !batching else {
            needsPresent = true
            return
        }
        guard let worker, var frame = baseFrame, !stopping,
              frame.generation == generation, frame.revision == revision, visibleTiles.count == 15 else { return }
        let visible = Set(frame.keys.indices.filter { frame.keys[$0] != nil })
        let presses = feedback.state.presses
        let mains = Set(presses.map(\.key))
        for press in presses {
            if press.neighbors {
                let cue = NeighborFeedback(key: press.key, phase: press.phase)
                for index in cue.positions(session: screen.session, visible: visible) where !mains.contains(index) {
                    frame.feedback[index] = overlay(at: index, phase: press.phase, pressed: false)
                }
            }
            // A hidden key on the lock screen stays black even while it is held.
            guard screen.session == .unlocked || visible.contains(press.key) else { continue }
            let neutral = press.phase == .pressed ? frame.keys[press.key]?.down : nil
            if let image = neutral ?? overlay(at: press.key, phase: press.phase, pressed: true) {
                frame.pressed[press.key] = PressedOverlay(started: press.started, image: image)
            }
        }
        frame.seen = lastDown
        worker.present(frame)
    }

    private func overlay(at index: Int, phase: NeighborFeedback.Phase, pressed: Bool) -> Data? {
        let face = visibleTiles[index]
        let key = Overlay(face: face, phase: phase, pressed: pressed)
        if let cached = overlays[key] { return cached }
        if overlays.count >= 128 { overlays.removeAll() }
        let image = KeyRenderer.jpeg(face?.tile, pressed: pressed, state: face?.drawnState, value: face?.drawnValue,
                                     feedback: phase, strength: FeedbackStrength.current,
                                     isolated: pressed && face?.isolated == true, quota: face?.quota)
        overlays[key] = image
        return image
    }

    private func batch(_ body: () -> Void) {
        guard !batching else { return body() }
        batching = true
        body()
        batching = false
        guard needsPresent else { return }
        needsPresent = false
        presentFrame()
    }

    /// Redraws the same frame, so held keys and running actions are not affected.
    @objc private func feedbackStrengthChanged() {
        images.removeAll()
        overlays.removeAll()
        guard let frame = baseFrame else { return }
        baseFrame = DeckFrame(generation: frame.generation, revision: frame.revision, keys: bitmaps(visibleTiles))
        presentFrame()
    }

    private func finish() {
        baseFrame = nil
        shortcutFocus.stop()
        displays.stop()
        feedback.clear()
        overlays.removeAll()
        lastDown = 0
        launcher.cancel()
        obs.cancelInput()
        discord.cancelInput()
        resetKeys()
        multi = MultiProgress()
        visibleTiles = []
        deferredRevision = false
        observation = nil
        worker = nil
        generation = 0
        screen = DeviceScreen()
        editor.receiveDevicePlace(nil)
        BatteryMonitor.shared.setPanel(false)
        images.removeAll()
        pressed = []
        stayActive(false)
        stopping = false
        isConnected = false
    }
}

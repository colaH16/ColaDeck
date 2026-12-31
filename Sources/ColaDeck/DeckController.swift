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

    /// Takes the saved board, or nil while there is no valid one. Only a D200 that `d200ShowsLocked` contributes
    /// accounts to the lock screen.
    func follow(_ board: Board?, d200: Board? = nil, d200ShowsLocked: Bool = false) {
        accounts = board == nil && d200 == nil ? nil : (
            unlocked: (board?.deckBoard(locked: false).quotaAccounts(locked: false) ?? [])
                .union(d200?.deckBoard(locked: false).quotaAccounts(locked: false) ?? []),
            locked: (board?.quotaAccounts(locked: true) ?? [])
                .union(d200ShowsLocked ? d200?.quotaAccounts(locked: true) ?? [] : [])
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

/// The profile of each kind of deck, or nil if it has none.
struct DeckAssignments: Equatable {
    var mk2: ProfileID?
    var d200: ProfileID?

    /// Two decks without a profile share nothing.
    var isShared: Bool { mk2 != nil && mk2 == d200 }
}

@MainActor
final class DeckController: NSObject,NSApplicationDelegate, ObservableObject {
    let d200Controller = D200Controller()
    private(set) lazy var d200Together = D200Together(first: d200Controller)
    private let restart = AppRestart(effects: .live())
    private lazy var d200PermissionNotice = D200PermissionNotice(effects: .live(restart: { [restart] in
        restart.request()
    }))
    /// The screen of the D200. The same as `screen` while both decks use one profile.
    private var follower = DeckFollower()
    /// One for each D200, used only in normal mode.
    private lazy var d200Routers = [0, 1].map { makeD200Router($0) }
    private let d200Launchers = [ServiceLauncher(), ServiceLauncher()]
    /// The key of a D200 has no colors of its own, so this never gets a press and marks nothing.
    private let d200Feedback = FeedbackLifecycle()
    /// Counts up whenever everything that a D200 has started must end.
    private var d200Generation: UInt64 = 0
    /// The faces last given to the D200, for the token they were made for.
    private var d200Shown: (token: Int, faces: [DeviceFace?])?
    private var d200Changes: AnyCancellable?
    private var d200Activity: NSObjectProtocol?
    @Published private var d200Line = StatusLine("")
    /// The result of the latest action of a D200, or empty.
    var d200Notice: String { d200Line.text }
    /// The profiles that the decks were last set up for.
    private var active = DeckAssignments()
    /// Looks for two MK.2.
    private var pairSearch: Task<Void, Never>?
    @Published private var line = StatusLine(DeckController.idleStatus)
    private(set) var status: String {
        get { line.text }
        set { line.text = newValue }
    }
    @Published private(set) var isConnected = false
    /// Two MK.2 are in use as one. False again once one of them is lost.
    @Published private(set) var isPaired = false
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
                                         preferences: .standard,
                                         confirmPageExposure: { DeckController.confirmPageExposure($0) })
    /// The profile that is active on the Stream Deck, whichever one is being edited.
    var editor: EditorModel { workspace.model(on: .mk2) }
    private var d200Editor: EditorModel { workspace.model(on: .d200) }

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

    /// Each coordinator belongs to one stored profile, not to the deck that uses it.
    func backups(for id: ProfileID) -> BackupCoordinator { id == .mk2 ? backups : d200Backups }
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
        start(backups, for: workspace.mk2, session: workspace.mk2Session)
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
                && d200Routers.allSatisfy { $0.held.isEmpty && !$0.isTiming }
                && !d200Launchers.contains { $0.hasPendingAction }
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
    /// The deck whose key started the latest list. A test has none.
    private var multiOwner: DeckSource?
    /// The deck that last used OBS, which works on one press at a time.
    private var obsOwner: DeckSource?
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
    private var worker: (any DeckDevice)?
    /// Keys held on the second of two devices that share a hold. `pressed` has those of the first one.
    private var sharedHeld = Set<Int>()
    /// Identifies the current worker, so that late events of an earlier one are ignored.
    private var connection: UInt64 = 0
    private var screen = DeviceScreen()
    /// The saved board, and what the deck runs of it in the current session.
    private var saved = Board(first: [])
    private var board = Board(first: [])
    private var observation: AnyCancellable?
    private var protection: AnyCancellable?
    private var conflict: AnyCancellable?
    private var navigationSettings: [AnyCancellable] = []
    private var editorSelection: AnyCancellable?
    private var d200Connection: AnyCancellable?
    private var asleep = false
    /// Kept apart from the board, so that neither a backup nor undo changes it.
    private static let navigationLinkedKey = "navigationLinked"
    private static let idleStatus = "USB 연결 안 됨"
    private static let unassignedStatus = "MK.2에 지정한 프로필이 없습니다."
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
        d200Together.onHidden = { BatteryMonitor.shared.setD200Panel(false) }
        // Both D200 share one page. A denial can end either one first. In diagnostic mode a key runs nothing.
        d200Together.configure(editor: d200Editor, faces: { [weak self] in
            self?.d200Faces() ?? Array(repeating: nil, count: D200Page.keyCount)
        }, token: { [weak self] in
            self?.updateFollower()
            return self?.follower.token ?? 0
        }, press: { _, _, _ in }, onPermissionDenied: { [weak self] in
            guard let self, !isTerminating else { return }
            d200PermissionNotice.present()
        })
        d200Routers.indices.forEach { bindD200($0) }
        for launcher in d200Launchers { launcher.notice = { [weak self] in self?.d200Line.text = $0 } }
        followD200Layout()
        active = assignments
        d200Together.setAssigned(active.d200 != nil)
        workspace.onActivation = { [weak self] in self?.activationChanged() }
        followNavigation()
        followProtection()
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
            guard let self, self.keys.press == nil, self.obsOwner == nil || self.obsOwner == .mk2 else { return }
            self.feedback.followOBS(value)
        }
        obs.onRequestSent = { [weak self] key, started in
            self?.feedback.mark(.stopRequested, key: key, started: started, service: .obs)
        }
        discord.onRequestSent = { [weak self] key, started in
            self?.feedback.mark(.stopRequested, key: key, started: started, service: .discord)
        }
        obs.confirmHold = { [weak self] key, started, confirmed in
            guard let self else { return }
            guard case .d200(let index) = self.obsOwner else {
                return self.confirmHold(key, started: started, then: confirmed)
            }
            self.d200(index).confirmHeld(key: key, started: started) { [weak self] isHeld in
                if isHeld, self?.d200Session(index) == .unlocked { confirmed() }
            }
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
                                   elgatoRunning: officialAppRunning,
                                   isRelaunch: AppRestart.isRelaunch(CommandLine.arguments))
        switch StartupPolicy.hasSettledProfile(.mk2, in: workspace, defaults: .standard) ? policy.usb : .skip {
        case .skip: break
        case .occupied: if editor.diagnostic == nil { status = StartupPolicy.elgatoNotice }
        case .connect: if worker == nil { toggle(editor: editor) }
        }
        if policy.connectD200, StartupPolicy.hasSettledProfile(.d200, in: workspace, defaults: .standard) {
            d200Controller.connectAtLaunch()
        }
        policy.restoreServices(home: home, discord: discord, obs: obs)
    }

    // MARK: Active profiles

    /// `editor` and `d200Editor` fall back to some profile, so ask this before a deck does anything with them.
    private func isAssigned(_ deck: DeckID) -> Bool { workspace.assignment(on: deck) != nil }

    private var assignments: DeckAssignments {
        DeckAssignments(mk2: workspace.assignment(on: .mk2), d200: workspace.assignment(on: .d200))
    }

    /// Of the profile on the Stream Deck.
    private func followProtection() {
        guard isAssigned(.mk2) else {
            protection = nil
            conflict = nil
            return
        }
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
    }

    /// Connected decks go on with their new profile at once. A deck without one is given back. None is connected.
    private func activationChanged() {
        let old = active
        let new = assignments
        active = new
        objectWillChange.send()
        for model in workspace.models { model.receiveDevicePlace(nil) }
        if old.d200 != new.d200 {
            cancelD200Input()
            follower.reset()
            followD200Layout()
            d200Together.setAssigned(new.d200 != nil)
        }
        if old.mk2 != new.mk2 {
            // Belongs to the first page of the old profile, which can have the same ID.
            returnPlace = nil
            followProtection()
            if new.mk2 == nil {
                releaseUnassigned()
            } else if worker == nil {
                if status == Self.unassignedStatus { status = Self.idleStatus }
            } else if !stopping {
                abandonInput()
                feedback.clear()
                pressed = []
                followLayout()
                let session = screen.session
                run(editor.layout, in: session)
                screen = DeviceScreen()
                screen.transition(to: session, board: board)
                joinSharedPlace()
                batch { render() }
            }
        }
        followQuotaBoards()
        updateGeometry()
        if new.d200 != nil { d200Together.use(d200Editor) }
        // A list that the D200 had started may still show its progress on a page that both shared.
        if old.d200 != new.d200, old.mk2 == new.mk2 { batch { render(onlyIfChanged: true) } }
        refreshEditorLocation()
    }

    /// The Stream Deck has no profile anymore. Ends its own work and returns USB. A D200 goes on.
    private func releaseUnassigned() {
        if worker == nil, pairSearch != nil || status == Self.blockedStatus { status = Self.idleStatus }
        pairSearch?.cancel()
        pairSearch = nil
        // Also returns a device that is just being opened again.
        recovery.stop(.user)
        guard let worker, !stopping else { return }
        // Set first: cancelling input can request a feedback frame of the old profile.
        stopping = true
        observation = nil
        abandonInput()
        baseFrame = nil
        feedback.clear()
        pressed = []
        status = "반납 중…"
        worker.stop()
    }

    private func run(_ layout: Board, in session: ConsoleSession) {
        saved = layout
        board = layout.deckBoard(locked: session != .unlocked)
    }

    private func updateGeometry() {
        var connected: [DeckID] = []
        if worker != nil, generation != 0 { connected.append(.mk2) }
        if d200Together.isConnected { connected.append(.d200) }
        workspace.showGeometry(of: connected.filter { isAssigned($0) })
    }

    // MARK: Navigation shared by the decks

    private var usesOneProfile: Bool { assignments.isShared }

    /// Whether the Stream Deck shows its page of the current session and takes keys right now.
    private var isStreamDeckLive: Bool {
        isAssigned(.mk2) && worker?.acceptingInput == true && generation != 0
            && !stopping && !recovering && !handingOff
            && screen.session != .unknown && screen.session == ConsoleSession.current()
            && !editor.isProtected && editor.diagnostic == nil && saved == editor.layout
    }

    /// In a known session. While locked, only a D200 in normal mode shows anything.
    private var isD200Usable: Bool {
        isAssigned(.d200) && !isTerminating && !asleep && !d200Editor.isProtected && d200Editor.diagnostic == nil
    }

    private var sharesScreen: Bool { usesOneProfile && isStreamDeckLive }

    /// Never refreshes a D200, because drawing one leads here.
    private func updateFollower() {
        let session = ConsoleSession.current()
        guard isD200Usable, session == .unlocked || (session == .locked && usesD200Normally) else { return }
        let token = follower.token
        follower.update(d200Editor.grid, board: d200Board(in: session), session: session,
                        shared: sharesScreen ? screen : nil)
        guard follower.token != token else { return }
        // Keys held now belong to the page before.
        for index in d200Routers.indices {
            d200Launchers[index].cancel()
            d200Routers[index].interrupt()
        }
        if let owner = multiOwner, owner != .mk2, let run = multi.run, run.place != multiPlace(of: owner) {
            cancelMulti(on: owner)
        }
    }

    /// The Stream Deck goes where a D200 with the same profile already is.
    private func joinSharedPlace() {
        guard usesOneProfile, d200Together.isConnected, screen.session == .unlocked,
              follower.screen.session == screen.session,
              let place = follower.screen.place, place != screen.place else { return }
        _ = screen.browse(to: place, board: board)
    }

    /// Call after every change of `screen`.
    private func passScreenOn() {
        guard sharesScreen, d200Together.isConnected, follower.screen.place != screen.place else { return }
        d200Together.refresh()
    }

    /// Moves all decks of a profile once. No key action runs.
    private func moveDecks(to next: DeviceScreen, throughStreamDeck: Bool) {
        guard throughStreamDeck else {
            follower.move(to: next)
            updateFollower()
            d200Together.refresh()
            return
        }
        batch {
            abandonInput()
            feedback.clear()
            pressed = []
            screen = next
            // A new revision, even for identical keys, so that a key held now counts only after its release.
            render()
        }
    }

    // MARK: D200 in normal mode

    private func d200(_ index: Int) -> D200Controller { index == 0 ? d200Controller : d200Together.second }

    private var usesD200Normally: Bool {
        d200Routers.indices.contains { d200($0).isOwnConnected && d200($0).normalMode }
    }

    private func d200Board(in session: ConsoleSession) -> Board {
        session == .unlocked ? d200Editor.deckLayout : d200Editor.layout.deckBoard(locked: true)
    }

    /// The session in which this device may act, or nil. The device and the system have to agree on it.
    private func d200Session(_ index: Int) -> ConsoleSession? {
        let device = d200(index), session = ConsoleSession.current()
        guard isD200Usable, !handingOff, device.isOwnConnected, device.normalMode, session != .unknown,
              device.normalIsLocked == (session == .locked) else { return nil }
        return session
    }

    private func d200Scene(_ index: Int) -> D200KeyRouter.Scene? {
        // First, so that the device compares its frame with the page of this moment.
        updateFollower()
        guard let session = d200Session(index), d200(index).normalInputReady,
              follower.screen.session == session else { return nil }
        return D200KeyRouter.Scene(screen: follower.screen, board: d200Board(in: session), token: follower.token)
    }

    private func bindD200(_ index: Int) {
        let device = d200(index)
        device.onNormalInput = { [weak self] key, down, held, time in
            guard let self else { return }
            batch { self.d200Routers[index].receive(key, down: down, held: held, at: time) }
        }
        device.onNormalCancel = { [weak self] in
            guard let self else { return }
            d200Routers[index].interrupt()
            // The device may tell only after this call that it is locked or gone.
            Task { @MainActor [weak self] in
                guard let self, d200Session(index) == nil else { return }
                d200Routers[index].cancel()
            }
        }
        device.normalLockedFaces = { [weak self] in
            self?.d200Faces(in: .locked) ?? Array(repeating: nil, count: D200Page.keyCount)
        }
        device.normalLockedToken = { [weak self] in
            self?.updateFollower()
            return self?.follower.token ?? 0
        }
    }

    private func makeD200Router(_ index: Int) -> D200KeyRouter {
        let source = DeckSource.d200(index)
        return D200KeyRouter(host: D200KeyRouter.Host(
            scene: { [weak self] in self?.d200Scene(index) },
            confirm: { [weak self] key, started, answer in
                self?.d200(index).confirmHeld(key: key, started: started, answer)
            },
            stopList: { [weak self] key in self?.stopMulti([key], on: source) != nil },
            shortcuts: { [weak self] report, scene in
                self?.shortcuts.recipients(down: report.down, physical: report.physical, entries: scene.screen.entries,
                                           screen: scene.screen.session, pressed: report.time) ?? HAKeys.Shortcuts()
            },
            lists: { [weak self] report, scene in
                self?.multiKeys.lists(down: report.down, physical: report.physical, entries: scene.screen.entries,
                                      screen: scene.screen.session, board: scene.board,
                                      pressed: report.time) ?? HAKeys.Multis()
            },
            isBusy: { [weak self] in self.map { $0.hasDiscordPress(on: source) || $0.hasOBSPress(on: source) } ?? true },
            launch: { [weak self] entry, session in
                self?.d200Launchers[index].consume(entry, screen: session) ?? true
            },
            services: { [weak self] report, scene in
                guard let self else { return }
                if !hasDiscordPress(on: source) {
                    sendOBS(down: report.down, held: report.physical, screen: scene.screen, board: scene.board,
                            time: report.time, wasClear: report.wasClear, from: source)
                }
                discord.input(down: report.down, held: report.held, overlapping: heldActions(besides: source),
                              entries: scene.screen.entries, screen: scene.screen.session, time: report.time,
                              from: .d200(index, 0))
            },
            outputs: { [weak self] time, session in
                self?.obs.targets(at: time, screen: session) ?? OBSKeys.Targets()
            },
            homeGeneration: { [weak self] in self?.home.generation ?? 0 },
            navigate: { [weak self] next in self?.navigateD200(to: next) },
            run: { [weak self] press, longPress, time in
                self?.perform(press, longPress: longPress, time: time, from: source)
            },
            interrupt: { [weak self] in self?.interruptD200(index) },
            cancel: { [weak self] in self?.cancelD200(index) },
            settled: { [weak self] in self?.refreshD200() }
        ))
    }

    /// Ends only what waits for a key-up of this device. If it may not act anymore, everything ends.
    private func interruptD200(_ index: Int) {
        guard d200Session(index) != nil else { return cancelD200(index) }
        let source = DeckSource.d200(index)
        cancelDiscord(on: source)
        // A command that waits for OBS goes on, because its own progress is a new frame.
        if hasOBSPress(on: source) { obs.resetFrame(from: source) }
    }

    private func cancelD200(_ index: Int) {
        let source = DeckSource.d200(index)
        d200Launchers[index].cancel()
        cancelOBS(on: source)
        cancelDiscord(on: source)
        cancelMulti(on: source)
    }

    private func cancelD200Input() {
        d200Generation &+= 1
        d200Routers.forEach { $0.cancel() }
    }

    private func refreshD200() {
        if usesD200Normally { d200Together.refresh() }
    }

    /// The key of a D200 opened this page. An MK.2 with the same profile goes there, too.
    private func navigateD200(to next: DeviceScreen) {
        for index in d200Routers.indices { cancelMulti(on: .d200(index)) }
        moveDecks(to: next, throughStreamDeck: sharesScreen)
        deckDidMove(.d200)
    }

    /// New keys, new timing or a blocked board end every press. Published before the new value is stored.
    private func followD200Layout() {
        guard isAssigned(.d200) else {
            d200Changes = nil
            return
        }
        let model = d200Editor
        d200Changes = model.$layout.dropFirst().map { _ in () }
            .merge(with: model.$isProtected.filter { $0 }.map { _ in () },
                   model.$diagnostic.filter { $0 != nil }.map { _ in () })
            .sink { [weak self] in self?.cancelD200Input() }
    }

    /// Without an MK.2, nothing else watches the front app or keeps App Nap away.
    private func followD200Use() {
        if usesD200Normally {
            shortcutFocus.start()
            if d200Activity == nil {
                d200Activity = ProcessInfo.processInfo.beginActivity(
                    options: .userInitiatedAllowingIdleSystemSleep, reason: "D200 USB input")
            }
        } else {
            cancelD200Input()
            d200Line.text = ""
            if worker == nil { shortcutFocus.stop() }
            if let d200Activity { ProcessInfo.processInfo.endActivity(d200Activity) }
            d200Activity = nil
        }
        // The lock screen needs other accounts now.
        followQuotaBoards()
    }

    // MARK: Services shared by the decks

    private static func holdIDs(of source: DeckSource) -> Set<String> {
        switch source {
        case .mk2: [HoldDevice.mk2(0).id, HoldDevice.mk2Shared(0).id]
        case .d200(let index): [HoldDevice.d200(index, 0).id]
        }
    }

    private func hasDiscordPress(on source: DeckSource) -> Bool { discord.isPressed(by: Self.holdIDs(of: source)) }
    private func hasOBSPress(on source: DeckSource) -> Bool { obs.hasPress && obsOwner == source }

    private func cancelDiscord(on source: DeckSource = .mk2) { discord.cancelInput(from: Self.holdIDs(of: source)) }

    /// Leaves alone what another deck has started. `obsOwner` cannot tell, because it may have changed
    /// while a command still waits for its status check.
    private func cancelOBS(on source: DeckSource = .mk2, resettingFrame: Bool = false) {
        if resettingFrame { obs.resetFrame(from: source) } else { obs.cancelInput(from: source) }
    }

    /// While a key of one deck is timed by OBS, reports of the others would end it.
    private func sendOBS(down: Set<Int>, held: Set<Int>, screen: DeviceScreen, board: Board, time: TimeInterval,
                         wasClear: Bool, from source: DeckSource) {
        guard !obs.hasPress || obsOwner == source else { return }
        if !obs.hasPress, down.contains(where: {
            screen.entries.indices.contains($0) && screen.entries[$0]?.integratedOBS != nil
        }) { obsOwner = source }
        obs.input(down: down, held: held, entries: screen.entries, screen: screen.session, time: time,
                  wasClear: wasClear, commonTiming: board.usesCommonTiming, settings: board.timing, from: source)
    }

    /// The temporary Discord actions of the keys held on all other decks, each read from its own page.
    private func heldActions(besides source: DeckSource) -> Set<DiscordAction> {
        func actions(_ keys: Set<Int>, in entries: [Entry?]) -> [DiscordAction] {
            keys.compactMap { entries.indices.contains($0) ? DiscordClient.heldAction(of: entries[$0]) : nil }
        }
        var result = source == .mk2 ? [] : actions(pressed.union(sharedHeld), in: screen.entries)
        for (index, router) in d200Routers.enumerated() where source != .d200(index) {
            result += actions(router.held, in: follower.screen.entries)
        }
        return Set(result)
    }

    // MARK: What an action needs to know about its deck

    private func deckScreen(of source: DeckSource) -> DeviceScreen { source == .mk2 ? screen : follower.screen }

    private func deckBoard(of source: DeckSource) -> Board {
        source == .mk2 ? board : d200Board(in: follower.screen.session)
    }

    private func serviceLauncher(of source: DeckSource) -> ServiceLauncher {
        if case .d200(let index) = source { return d200Launchers[index] }
        return launcher
    }

    private func pressFeedback(of source: DeckSource) -> FeedbackLifecycle { source == .mk2 ? feedback : d200Feedback }

    /// A timer or a late answer may ask after the device is gone.
    private func mayRun(on source: DeckSource) -> Bool {
        if case .d200(let index) = source { return d200Session(index) != nil }
        return isAssigned(.mk2) && worker?.acceptingInput == true && !stopping && editor.diagnostic == nil
    }

    private func tell(_ text: String, for request: UUID = UUID(), on source: DeckSource) {
        if source == .mk2 { line.show(text, for: request) } else { d200Line.show(text, for: request) }
    }

    /// Replaces only the text that the same request left there.
    private func amend(_ request: UUID, with text: String, on source: DeckSource) {
        if source == .mk2 { line.update(request, with: text) } else { d200Line.update(request, with: text) }
    }

    private func deckDidMove(_ deck: DeckID) {
        guard workspace.assignment(on: deck) == workspace.selected else { return }
        workspace.current.deviceDidBrowse(refreshDevice: refreshEditorLocation)
    }

    // MARK: Navigation shared with the editor

    private func followNavigation() {
        let linked = UserDefaults.standard.object(forKey: Self.navigationLinkedKey) as? Bool ?? true
        for model in workspace.models {
            model.navigationLinked = linked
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
            model.onBrowse = { [weak self, weak model] place in
                if let self, let model { browseDecks(place, from: model) }
            }
        }
        // The decks may have moved while another profile was shown. Also published before the new value is stored.
        editorSelection = workspace.$selected.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshEditorLocation() }
        d200Connection = d200Together.connectedChanges.dropFirst().removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.followD200Use()
                self?.updateGeometry()
                self?.refreshEditorLocation()
            }
        // Published before the new value is stored, so this has to run a moment later. One choice for all profiles.
        navigationSettings = workspace.models.map { model in
            model.$navigationLinked.dropFirst().removeDuplicates().receive(on: DispatchQueue.main)
                .sink { [weak self, weak model] linked in
                    guard let self, let model, model.navigationLinked == linked else { return }
                    UserDefaults.standard.set(linked, forKey: Self.navigationLinkedKey)
                    for other in workspace.models where other.navigationLinked != linked { other.navigationLinked = linked }
                    // Unlinking already cancelled the old request synchronously. A new local click may follow it.
                    if linked, workspace.current === model { refreshEditorLocation() }
                }
        }
    }

    /// Where the decks with the edited profile are, or nil while the editor may not follow or move them.
    private var linkedPlace: DeviceScreen.Place? {
        let model = workspace.current
        guard model.navigationLinked, !asleep, !isTerminating, !model.isProtected, model.diagnostic == nil,
              ConsoleSession.current() == .unlocked else { return nil }
        if editor === model, isStreamDeckLive { return screen.place }
        guard isAssigned(.d200), d200Editor === model, d200Together.isConnected else { return nil }
        updateFollower()
        return follower.screen.place
    }

    /// Gives the editor the place of the device, or nil to drop one that it has not shown yet.
    func refreshEditorLocation() {
        workspace.current.receiveDevicePlace(linkedPlace)
    }

    /// The user has opened a page or folder in the editor. The decks follow without running any key.
    private func browseDecks(_ place: DeviceScreen.Place, from model: EditorModel) {
        // This is newer than any movement of the device that the editor has yet to show.
        model.receiveDevicePlace(nil)
        guard workspace.current === model, model.canSendBrowse, let current = linkedPlace, place != current else { return }
        let throughStreamDeck = editor === model && isStreamDeckLive
        var next = throughStreamDeck ? screen : follower.screen
        guard next.browse(to: place, board: model.deckLayout) else { return }
        moveDecks(to: next, throughStreamDeck: throughStreamDeck)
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
        followQuotaBoards()
    }

    private func followQuotaBoards() {
        let d200 = d200Editor
        quotaBoard = editor.$layout.combineLatest(editor.$diagnostic)
            .combineLatest(d200.$layout.combineLatest(d200.$diagnostic, d200.$isProtected),
                           d200Together.connectedChanges)
            .sink { [weak self] mk2, other, connected in
                guard let self else { return }
                quotaFollower.follow(isAssigned(.mk2) && mk2.1 == nil ? mk2.0 : nil,
                    d200: isAssigned(.d200) && connected && other.1 == nil && !other.2 ? other.0 : nil, d200ShowsLocked: usesD200Normally)
            }
    }

    private func serviceChanged() {
        batch {
            checkConnections()
            render(onlyIfChanged: true)
        }
        refreshD200()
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
        cancelOBS()
        cancelDiscord()
        stopping = true
        editor.receiveDevicePlace(nil)
        returnNotice = StartupPolicy.elgatoNotice
        status = Self.elgatoStatus
        worker.stop()
    }

    @objc private func screenLocked() { leave(.locked) }
    @objc private func screenUnlocked() {
        sessionWatch.observe(.unlocked)
        backups.notify()
        d200Backups.notify()
        if usesD200Normally { quotaFollower.check() }
    }
    @objc private func leavingSession() { leave(.unknown) }

    private func leave(_ session: ConsoleSession) {
        handoffTask?.cancel()
        leaveEditors()
        backups.locked()
        d200Backups.locked()
        sessionWatch.observe(session)
        cancelD200Input()
        // Like an MK.2, it starts at its first page again, even if the lock ends before the next frame.
        if usesD200Normally {
            follower.reset()
            quotaFollower.check()
        }
    }

    private func leaveEditors() {
        for model in workspace.models {
            model.receiveDevicePlace(nil)
            model.invalidateTargetPicks()
        }
        // The Stream Deck returns to its first page after a lock, and so does a deck that shares it.
        if usesOneProfile, worker != nil { follower.reset() }
    }

    @objc private func sleeping() {
        asleep = true
        handoffTask?.cancel()
        leaveEditors()
        backups.locked()
        d200Backups.locked()
        worker?.suspend(true)
        sessionWatch.observe(.unknown)
        recovery.sleep(true)
        quotaFollower.sleep(true)
        feedback.clear()
        resetKeys()
        launcher.cancel()
        cancelD200Input()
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
        cancelD200Input()
        d200Controller.diagnostics.stop()
        quotaBoard = nil
        quotaFollower.follow(nil)
        backups.preferencesChanged()
        d200Backups.preferencesChanged()
        guard discord.needsShutdown || backups.writing || d200Backups.writing
                || d200Controller.connected || d200Controller.busy || d200Together.isActive else { return .terminateNow }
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
        cancelD200Input()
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
        cancelOBS()
        cancelDiscord()
        resetKeys()
        baseFrame = nil
        feedback.clear()
        pressed = []
        run(Board(first: []), in: screen.session)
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
        cancelD200Input()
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
            cancelOBS()
            cancelDiscord()
            stopping = true
            self.editor.receiveDevicePlace(nil)
            status = "반납 중…"
            worker.stop()
            return
        }
        guard isAssigned(.mk2) else {
            status = Self.unassignedStatus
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

    /// Connects two MK.2 that act as one. Only on request, and only if exactly two are attached.
    func connectBoth() {
        guard mayConnectBoth() else { return }
        recovery.stop(.user)
        status = "MK.2 두 대를 찾는 중…"
        pairSearch?.cancel()
        pairSearch = Task { [weak self] in
            let ids = await Task.detached { SameModel.mk2() }.value
            // Cancelled for good once the profile is gone, even if there is one again.
            guard let self, !Task.isCancelled else { return }
            pairSearch = nil
            // Anything may have happened during the search.
            guard mayConnectBoth() else { return }
            guard let ids else {
                status = SameModel.mk2Missing
                return
            }
            status = "MK.2 두 대 연결 중…"
            returnPlace = nil
            connect(both: ids)
        }
    }

    private func mayConnectBoth() -> Bool {
        guard worker == nil, !stopping, !handingOff, !recovering, !asleep, !isTerminating else { return false }
        guard isAssigned(.mk2) else {
            status = Self.unassignedStatus
            return false
        }
        guard !editor.isProtected else {
            status = editor.diagnostic == nil ? "배치 파일을 확인하세요." : Self.blockedStatus
            return false
        }
        guard !officialAppRunning else {
            status = StartupPolicy.elgatoNotice
            return false
        }
        return true
    }

    /// One of two devices is gone. Whatever it had started was already cancelled.
    private func deviceDetached(from id: UInt64) {
        guard worker != nil, id == connection, !stopping else { return }
        isPaired = false
        line.show("MK.2 한 대의 연결이 끊겨 나머지 한 대만 사용합니다.", for: UUID())
    }

    /// Starts the only worker. With `expected`, it opens no other device and reports when all keys are released.
    /// With `both`, two workers open exactly these devices and act as one.
    private func connect(recovering expected: DeckIdentity? = nil, both ids: [UInt64]? = nil) {
        guard worker == nil, isAssigned(.mk2) else { return }
        isConnected = true
        isPaired = ids != nil
        run(editor.layout, in: screen.session)
        followLayout()
        stayActive(true)
        connection &+= 1
        brightnessFailed = false
        let id = connection
        let interrupted: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.connection == id, let worker = self.worker else { return }
                self.editor.receiveDevicePlace(nil)
                self.abandonInput()
                self.feedback.clear()
                self.pressed = []
                worker.settle()
                // Only the other one of two devices can still accept input.
                guard worker.acceptingInput, !self.stopping else { return }
                self.batch { self.render(onlyIfChanged: true) }
                self.refreshEditorLocation()
            }
        }
        let notify: @Sendable (DeckEvent) -> Void = { [weak self] event in
            DispatchQueue.main.async { [weak self] in self?.receive(event, from: id) }
        }
        let device: any DeckDevice
        if let ids {
            guard let pair = DeckWorkerPair(deviceIDs: ids, interrupted: interrupted, detached: { [weak self] in
                DispatchQueue.main.async { [weak self] in self?.deviceDetached(from: id) }
            }, shared: { [weak self] hold in
                DispatchQueue.main.async { [weak self] in self?.receive(hold, from: id) }
            }, notify: notify) else {
                finish()
                status = SameModel.mk2Missing
                return
            }
            device = pair
        } else {
            device = DeckWorker(recovering: expected, ready: { [weak self] isReady in
                DispatchQueue.main.async { [weak self] in self?.workerReady(isReady, from: id) }
            }, interrupted: interrupted, notify: notify)
        }
        worker = device
        shortcutFocus.start()
        device.setBrightness(BrightnessSettings.load(from: .standard))
        device.start()
    }

    private func followLayout() {
        observation = editor.$layout.dropFirst().sink { [weak self] layout in
            guard let self else { return }
            // Keep a deferred request across a save. It will read the refreshed route on dismissal.
            let wasRunning = self.multiRunner.key != nil && (self.multiOwner == nil || self.multiOwner == .mk2)
            self.cancelOBS()
            self.cancelDiscord()
            self.resetKeys()
            // New timing applies only to presses that start after this.
            self.run(layout, in: self.screen.session)
            self.screen.refresh(self.board)
            self.baseFrame = nil
            self.feedback.clear()
            self.render()
            if wasRunning { self.line.show("배치가 바뀌어 다중 동작 중지함", for: UUID()) }
        }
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
        if !isAssigned(.mk2) || (handingOff && worker == nil) { return .user }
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
            // Another deck with this profile may have moved on in the meantime.
            let place = screen.place
            joinSharedPlace()
            if screen.place != place { batch { render() } }
            showPageStatus()
            refreshEditorLocation()
        }
    }

    private func connectionEnded(_ error: USBError?, of worker: any DeckDevice) {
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
        let ended = !isAssigned(.mk2) || editor.diagnostic == nil ? returnNotice ?? "USB 반납 완료" : Self.blockedStatus
        returnNotice = nil
        // Stopping a recovery interrupts its worker, which is no failure.
        let failure = wasStopping && error == .interrupted ? nil : error
        status = failure?.message ?? ended
    }

    /// Drops everything that a key has started or may still start.
    private func abandonInput() {
        launcher.cancel()
        cancelOBS()
        cancelDiscord()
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

    /// Input of the second device during a shared hold. It reaches Discord only, so it can run nothing else.
    private func receive(_ hold: SharedHold, from id: UInt64) {
        guard let worker, id == connection, !stopping, editor.diagnostic == nil else { return }
        batch {
            guard case .input(let session, let version, let down, let held, let time) = hold else {
                return cancelDiscord()
            }
            guard !handingOff, time > ignoreInputThrough else { return }
            guard worker.acceptingInput, !recovering else { return abandonInput() }
            guard session == generation, version == revision else { return }
            guard HIDReport.now - time < 0.5 else { return abandonInput() }
            sharedHeld = held
            discord.input(down: down, held: held, others: pressed, overlapping: heldActions(besides: .mk2),
                          entries: screen.entries, screen: screen.session, time: time, from: .mk2Shared(connection))
        }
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
            cancelOBS()
            cancelDiscord()
            feedback.clear()
            // Images drawn for the previous session may contain values that this one must not show.
            images.removeAll()
            overlays.removeAll()
            generation = id
            quotaFollower.check()
            run(saved, in: state)
            screen.transition(to: state, board: board)
            if let place = returnPlace, sessionWatch.isUnbroken { screen.restore(place, board: board) }
            returnPlace = nil
            if state != .unlocked, usesOneProfile { follower.reset() }
            joinSharedPlace()
            sessionWatch.begin(state)
            updateGeometry()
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
                if multiOwner == .mk2, let key = multiRunner.key { _ = stopMulti([key]) }
                resetKeys()
                launcher.cancel()
                cancelOBS()
                cancelDiscord()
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
                if !hasDiscordPress(on: .mk2), !hasOBSPress(on: .mk2),
                   down.count == 1, physical == held, down == held, let index = down.first,
                   screen.entries.indices.contains(index), let entry = screen.entries[index], entry.longAction == nil,
                   launcher.consume(entry, screen: screen.session) { return }
                if !hasDiscordPress(on: .mk2) {
                    sendOBS(down: down, held: physical, screen: screen, board: board, time: time,
                            wasClear: wasClear, from: .mk2)
                }
                discord.input(down: down, held: held, others: sharedHeld, overlapping: heldActions(besides: .mk2),
                              entries: screen.entries, screen: screen.session, time: time, from: .mk2(connection))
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
        sharedHeld = []
    }

    // MARK: Lists

    private func multiPlace(of source: DeckSource) -> MultiProgress.Place {
        multiPlace(of: source, on: deckScreen(of: source))
    }

    private func multiPlace(of source: DeckSource, on screen: DeviceScreen) -> MultiProgress.Place {
        MultiProgress.Place(generation: source == .mk2 ? generation : d200Generation,
                            page: screen.page, path: screen.path)
    }

    /// Whether the keys of this deck show and stop the running list. Decks on one page act as one.
    private func followsMulti(_ source: DeckSource) -> Bool {
        guard let multiOwner else { return false }
        return multiOwner.isSameModel(as: source) || sharesScreen
    }

    private func startMulti(_ press: HAKeys.Press, longPress: Bool, from source: DeckSource) {
        guard deckScreen(of: source).session == .unlocked, ConsoleSession.current() == .unlocked else { return }
        let board = deckBoard(of: source), feedback = pressFeedback(of: source)
        func refuse(_ reason: String) {
            tell(reason, on: source)
            feedback.mark(.cancelled, key: press.key, started: press.started)
        }
        guard multiRunner.key == nil else { return refuse("다른 다중 동작이 실행 중입니다.") }
        guard let start = press.multis.list(longPress: longPress), start.list.isValid,
              press.action(longPress: longPress) == .multi(start.list.id),
              board.multi(start.list.id) == start.list
        else { return refuse("다중 동작을 확인하지 못했습니다. 다시 누르세요.") }
        let id = multi.begin(start.list, key: press.key, longPress: longPress, started: press.started,
                             at: multiPlace(of: source))
        multiOwner = source
        multiRunner.start(start.list, key: press.key, captured: start.captured, local: start.local,
                          home: home, obs: obs, discord: discord, launcher: serviceLauncher(of: source),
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
        guard let source = multiOwner, mayRun(on: source) else { return false }
        if case .d200(let index) = source, !d200(index).isShowing { return false }
        return deckScreen(of: source).session == .unlocked
            && multi.allows(id, at: multiPlace(of: source), board: deckBoard(of: source))
            && ConsoleSession.current() == .unlocked
    }

    private func finishMulti(_ id: UUID, with command: MultiCommand) -> Bool {
        guard allowsMulti(id), let run = multi.run, let source = multiOwner else { return false }
        guard source == .mk2 else {
            var next = follower.screen
            guard next.finish(command, from: run.key, longPress: run.longPress, board: deckBoard(of: source))
            else { return false }
            // First, so that the new page does not end the list that opened it.
            multi.moved(to: multiPlace(of: source, on: next))
            moveDecks(to: next, throughStreamDeck: sharesScreen)
            deckDidMove(.d200)
            return true
        }
        let depth = screen.path.count
        guard screen.finish(command, from: run.key, longPress: run.longPress, board: board) else { return false }
        multi.moved(to: multiPlace(of: source))
        batch { showPage(openedBy: run.key, started: run.started, from: depth) }
        return true
    }

    private func updateMulti(_ id: UUID, _ text: String, step: String?) {
        let source = multiOwner ?? .mk2
        switch multi.update(id, status: text, step: step) {
        case .ignored: break
        case .late: amend(id, with: text, on: source)
        case .shown:
            // The redraw can replace the text, so it goes first.
            batch { render(onlyIfChanged: true) }
            refreshD200()
            tell(text, for: id, on: source)
        }
    }

    /// Returns the key of the list if it is among those that went down, after stopping it.
    private func stopMulti(_ down: Set<Int>, on source: DeckSource = .mk2) -> Int? {
        guard let key = multiRunner.key, down.contains(key), let owner = multiOwner, followsMulti(source)
        else { return nil }
        cancelMulti(on: owner)
        // The redraw of a D200 waits for the release of this key.
        batch { render(onlyIfChanged: true) }
        tell("다중 동작 중지함", on: owner)
        return key
    }

    /// Does not redraw. Forgets the run first, so nothing it still reports can reach the screen.
    /// Also ends a test, because it uses the same runner. The list of another deck goes on.
    private func cancelMulti(on source: DeckSource = .mk2) {
        let reason = "기기 조작이나 연결·배치 상태가 바뀌어 테스트를 중지했습니다."
        guard multiOwner == nil || multiOwner == source else { return multiTest.stop(reason) }
        multi.cancel()
        multiTest.stop(reason)
        multiRunner.cancel()
        multiOwner = nil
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
        if workspace.current.diagnostic != nil { return "배치 파일을 확인하세요." }
        return ConsoleSession.current() == .unlocked ? nil : "Mac 잠금 해제를 확인하지 못했습니다."
    }

    private func testRefusal() -> String? {
        if stopping || handingOff { return "USB 반납이 끝난 뒤 다시 실행하세요." }
        // The device coming back would end the test.
        if recovering { return "USB 재연결이 끝난 뒤 다시 실행하세요." }
        // The first session of a new connection ends every list.
        if worker != nil, generation == 0 { return "MK.2 연결이 끝난 뒤 다시 실행하세요." }
        if multiRunner.key != nil { return "키로 시작한 다중 동작이 끝난 뒤 다시 실행하세요." }
        if keys.press != nil || obs.hasPress || discord.hasPress || d200Routers.contains(where: \.isTiming) {
            return "누르고 있는 키를 뗀 뒤 다시 실행하세요."
        }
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
        deckDidMove(.mk2)
    }

    /// Carries out only the chosen action. The other one never launches or changes anything.
    private func perform(_ press: HAKeys.Press, longPress: Bool, time: TimeInterval, from source: DeckSource = .mk2) {
        guard mayRun(on: source), let action = press.action(longPress: longPress) else { return }
        let screen = deckScreen(of: source), board = deckBoard(of: source)
        let feedback = pressFeedback(of: source), launcher = serviceLauncher(of: source)
        switch action {
        case .folder, .previousPage, .nextPage:
            guard source == .mk2 else {
                var next = screen
                if next.open(press.key, longPress: longPress, board: board) { navigateD200(to: next) }
                return
            }
            let depth = screen.path.count
            guard self.screen.open(press.key, longPress: longPress, board: board) else { return }
            cancelMulti()
            showPage(openedBy: press.key, started: press.started, from: depth)
        case .ha, .preset:
            screen.runHome(press, longPress: longPress, board: board, home: home, feedback: feedback)
        case .obs(let output):
            if let target = press.outputs[output] {
                // The client reports the request once it is really sent.
                if !obs.hasPress { obsOwner = source }
                _ = obs.runShort(output, expecting: target, screen: screen.session, key: press.key,
                                 started: press.started, from: source)
            } else {
                // Also requires both the frame and the console to be unlocked.
                _ = launcher.consume(action, screen: screen.session)
            }
        case .discord(let binding):
            guard !launcher.consume(action, screen: screen.session) else { return }
            let device: HoldDevice = if case .d200(let index) = source { .d200(index, 0) } else { .mk2(connection) }
            discord.run(binding, key: press.key, visible: press.entry.visible, screen: screen.session,
                        pressed: press.started, time: time, from: device)
        case .local(.shortcut(let binding)):
            switch shortcuts.run(binding, for: press, longPress: longPress, screen: screen.session) {
            case .sent:
                tell("단축키 요청함", on: source)
                feedback.mark(.stopRequested, key: press.key, started: press.started)
            case .failed(let reason):
                tell(reason, on: source)
                feedback.mark(.cancelled, key: press.key, started: press.started)
            case .ignored: break
            }
        case .local(.quit(let target)):
            let request = UUID()
            let outcome = quitApp.run(target, screen: screen.session, isCurrent: {
                self.mayRun(on: source) && !self.handingOff && !self.isTerminating
            }) { [weak self] result in
                self?.amend(request, with: result.rawValue, on: source)
            }
            switch outcome {
            case .requested:
                tell("앱 종료 요청함", for: request, on: source)
                feedback.mark(.stopRequested, key: press.key, started: press.started)
            case .failed(let reason):
                tell(reason.rawValue, for: request, on: source)
                feedback.mark(.cancelled, key: press.key, started: press.started)
            case .ignored: break
            }
        case .local(let action):
            let request = UUID()
            let outcome = local.run(action, screen: screen.session) { [weak self] in
                self?.amend(request, with: action.failureNotice, on: source)
            }
            switch outcome {
            case .sent:
                tell("\(action.label) 요청함", for: request, on: source)
                feedback.mark(.stopRequested, key: press.key, started: press.started)
            case .failed:
                tell(action.failureNotice, for: request, on: source)
                feedback.mark(.cancelled, key: press.key, started: press.started)
            case .ignored: break
            }
        case .multi: startMulti(press, longPress: longPress, from: source)
        case .quota:
            // Also moves the coordinator to a session that changed since the key-down.
            guard let console = quotaFollower.check()?.session else { return }
            // Never tells why, since the reason would reveal something about the accounts.
            let refusal = "지금은 사용량을 새로 확인할 수 없습니다."
            guard let binding = screen.quotaBinding(for: press, longPress: longPress, console: console,
                                                    board: board) else {
                if screen.refusesQuota(for: press, longPress: longPress, console: console, board: board) {
                    tell(refusal, on: source)
                    feedback.mark(.cancelled, key: press.key, started: press.started)
                }
                return
            }
            if quota.request(binding.target, session: console) {
                tell("사용량 확인 요청함", on: source)
                feedback.mark(.stopRequested, key: press.key, started: press.started)
            } else {
                tell(refusal, on: source)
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
        // A locked board can have fewer keys than the deck. The rest stays black.
        return faces + Array(repeating: nil, count: max(0, DeckSpec.slotCount - faces.count))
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

    /// What a D200 shows in this session. All black unless the Mac really is in it.
    private func d200Faces(in session: ConsoleSession = .unlocked) -> [DeviceFace?] {
        let black = [DeviceFace?](repeating: nil, count: D200Page.keyCount)
        guard isD200Usable, ConsoleSession.current() == session else {
            BatteryMonitor.shared.setD200Panel(false)
            return black
        }
        updateFollower()
        let screen = follower.screen
        guard screen.session == session else { return black }
        // A new frame would swallow the key-up. It follows once the press is decided.
        if let d200Shown, d200Shown.token == follower.token, isD200Holding { return d200Shown.faces }
        let board = d200Board(in: session)
        // The last stored key has no place on this deck.
        let entries = screen.entries.prefix(D200Page.keyCount)
        BatteryMonitor.shared.setD200Panel(entries.indices.contains { screen.battery(at: $0, board: board) != nil })
        let showsProgress = followsMulti(.d200(0))
        let faces = entries.enumerated().map { index, entry in
            entry.map { face($0, at: index, screen: screen, board: board, showsProgress: showsProgress) }
        }
        let shown = faces + black.dropFirst(faces.count)
        d200Shown = (follower.token, shown)
        return shown
    }

    /// Whether a D200 waits for a key-up that decides something.
    private var isD200Holding: Bool {
        d200Routers.enumerated().contains { index, router in
            router.isTiming || hasDiscordPress(on: .d200(index)) || hasOBSPress(on: .d200(index))
        }
    }

    private func face(_ entry: Entry, at index: Int) -> DeviceFace {
        face(entry, at: index, screen: screen, board: board, showsProgress: followsMulti(.mk2))
    }

    /// `showsProgress` only for the profile that runs the list. Pages of another one can have the same ID.
    private func face(_ entry: Entry, at index: Int, screen: DeviceScreen, board: Board,
                      showsProgress: Bool) -> DeviceFace {
        let services = ServiceReader(discord: discord, obs: obs, quota: { [quota] target, now in
            quota.presentation(target, at: now)
        })
        var face = DeviceFace(entry, at: index, screen: screen, board: board, home: home, services: services)
        face.backgroundRGB = screen.background(at: index, board: board).flatMap { AppRunState.color($0) }
        if let battery = screen.battery(at: index, board: board) {
            face.applyBattery(BatteryFace(battery, percent: BatteryMonitor.shared.percent(battery)))
        }
        if showsProgress, let step = multi.shownStep(at: index, on: screen.page) {
            face.show(progress: step, of: entry, at: index, screen: screen, board: board, home: home,
                      services: services)
        }
        return face
    }

    private func render(onlyIfChanged: Bool = false) {
        guard worker != nil, generation != 0, !stopping, editor.diagnostic == nil else { return }
        passScreenOn()
        if !onlyIfChanged { baseFrame = nil }
        BatteryMonitor.shared.setPanel(screen.entries.indices.contains { screen.battery(at: $0, board: board) != nil })
        let tiles = displayTiles()
        let holding = hasDiscordPress(on: .mk2) || hasOBSPress(on: .mk2) || keys.press != nil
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
            if !onlyIfChanged { launcher.cancel(); cancelOBS(resettingFrame: true) }
            cancelDiscord()
            keys.cancel()
            holdTimer?.cancel()
            pressed = []
            sharedHeld = []
            revision &+= 1
            // The cancelled press can no longer run its long action.
            feedback.disarm()
        }
        let keys = bitmaps(tiles)
        let holds = screen.entries.indices.filter { DiscordClient.heldAction(of: screen.entries[$0]) != nil }
        baseFrame = DeckFrame(generation: generation, revision: revision, keys: keys, holds: Set(holds))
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
        line.showPage("\(isPaired ? "MK.2 두 대" : "MK.2") · \(mode) · \(name)", valuesOnly: valuesOnly, imageFailed: imageFailed)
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
        baseFrame = DeckFrame(generation: frame.generation, revision: frame.revision, keys: bitmaps(visibleTiles),
                              holds: frame.holds)
        presentFrame()
    }

    private func finish() {
        baseFrame = nil
        if !usesD200Normally { shortcutFocus.stop() }
        displays.stop()
        feedback.clear()
        overlays.removeAll()
        lastDown = 0
        launcher.cancel()
        cancelOBS()
        cancelDiscord()
        resetKeys()
        // The list of a D200 goes on without an MK.2.
        if multiOwner == nil { multi = MultiProgress() } else { _ = multi.observe([]) }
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
        isPaired = false
        updateGeometry()
    }
}

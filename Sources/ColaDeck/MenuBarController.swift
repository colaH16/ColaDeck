import AppKit
import Combine

/// The menu bar icon. A click opens the editor, a secondary or control click opens the menu.
/// Creates nothing in the menu bar before `install(for:)`.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    enum Click {
        case editor, menu

        /// Anything that is not clearly a request for the menu, such as a VoiceOver press, opens the editor.
        init(type: NSEvent.EventType?, modifiers: NSEvent.ModifierFlags = []) {
            switch type {
            case .rightMouseDown, .rightMouseUp:
                self = .menu
            case .leftMouseDown, .leftMouseUp, .keyDown:
                self = modifiers.contains(.control) ? .menu : .editor
            default:
                self = .editor
            }
        }
    }

    struct Device: Equatable {
        var status = ""
        var isConnected = false
        var stopping = false
        var handingOff = false
        /// Lost the device and trying to get it back. Goes before the other two, which can change with every attempt.
        var recovering = false
        var isBoardBlocked = false
        /// Some profile is used on it. Without one it cannot be connected, only returned.
        var isAssigned = true
        var command: DeckUSBCommand { DeckUSBCommand(isConnected: isConnected, recovering: recovering) }
        var canPerform: Bool {
            !handingOff && (isAssigned || command != .connect)
                && command.isEnabled(stopping: stopping, isBoardBlocked: isBoardBlocked)
        }
    }

    /// Two devices of the same model that are used together.
    struct Pairs: Equatable {
        var isMK2Active = false
        var isD200Active = false
        var canConnectD200 = false
        /// The second D200, or why two could not be connected.
        var d200Status: String?
    }

    /// The latest action result of a D200 and whether it may be shown now.
    struct D200Result {
        var notice = ""
        var profile: ProfileID?
        /// In normal use, with the Mac unlocked.
        var isUsable = false
    }

    /// Drops a result from before a lock, a disconnect or a change of the profile.
    struct D200ResultFilter {
        private var profile: ProfileID?
        private var stale = ""

        mutating func text(_ result: D200Result) -> String? {
            if !result.isUsable || result.profile != profile {
                profile = result.profile
                stale = result.notice
            } else if result.notice != stale {
                // From now on, the same text is a new result.
                stale = ""
            }
            return result.notice == stale || result.notice.isEmpty ? nil : result.notice
        }
    }

    /// The app's own template icon, or nil when running outside the app bundle, such as with `swift run`.
    static let icon = loadIcon { Bundle.main.url(forResource: $0, withExtension: "png") }

    /// Combines the 1x and 2x files into one 18-point image, so each display gets its native pixels.
    static func loadIcon(locate: (String) -> URL?) -> NSImage? {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size)
        for name in ["ColaDeckTemplate", "ColaDeckTemplate@2x"] {
            guard let url = locate(name), let source = NSImage(contentsOf: url) else { continue }
            for representation in source.representations {
                representation.size = size
                image.addRepresentation(representation)
            }
        }
        guard !image.representations.isEmpty else { return nil }
        image.isTemplate = true
        image.accessibilityDescription = "ColaDeck"
        return image
    }

    let menu = NSMenu()
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let toggleLine = NSMenuItem(title: "", action: #selector(MenuBarController.toggleDevice), keyEquivalent: "")
    private let elgatoLine = NSMenuItem(title: "", action: #selector(MenuBarController.openElgato), keyEquivalent: "")
    private let d200StatusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let d200ToggleLine = NSMenuItem(title: "", action: #selector(MenuBarController.toggleD200), keyEquivalent: "")
    let d200DiagnosticLine = NSMenuItem(title: "", action: #selector(MenuBarController.diagnoseD200), keyEquivalent: "")
    let bothD200DiagnosticLine = NSMenuItem(title: "", action: #selector(MenuBarController.diagnoseBothD200),
                                            keyEquivalent: "")
    let bothMK2Line = NSMenuItem(title: "", action: #selector(MenuBarController.connectBothMK2), keyEquivalent: "")
    let bothD200Line = NSMenuItem(title: "", action: #selector(MenuBarController.toggleBothD200), keyEquivalent: "")
    let secondD200Line = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let d200ResultLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let profilesLine = NSMenuItem(title: "프로필 관리…", action: #selector(MenuBarController.openProfiles), keyEquivalent: "")
    private static let unassignedNote = "지정한 프로필 없음"
    private static let assignHint = "‘프로필 관리’에서 이 기기에 사용할 프로필을 지정하세요."
    private var showProfiles: @MainActor () -> Void = {}
    private var isD200Assigned: @MainActor () -> Bool = { true }
    private var d200Result: @MainActor () -> D200Result = { D200Result() }
    private var d200ResultFilter = D200ResultFilter()
    private var pairs: @MainActor () -> Pairs = { Pairs() }
    private var connectMK2Pair: @MainActor () -> Void = {}
    private var connectD200Pair: @MainActor (D200LinkMode) -> Void = { _ in }
    private var disconnectD200Pair: @MainActor () -> Void = {}
    private var displayedPairs = Pairs()
    private var d200: @MainActor () -> D200Link = { D200Link() }
    private var connectD200: @MainActor (D200LinkMode) -> Void = { _ in }
    private var disconnectD200: @MainActor () -> Void = {}
    private var confirmD200: @MainActor (D200LinkMode) -> Bool = { _ in false }
    private var displayedD200Command = D200Command.connect
    private var handoff: @MainActor () -> Void = {}
    private let activate: @MainActor () -> Bool
    private var showWindow: @MainActor () -> Void = {}
    private var device: @MainActor () -> Device = { Device() }
    private var toggle: @MainActor () -> Void = {}
    private var stopRecovery: @MainActor () -> Void = {}
    private var item: NSStatusItem?
    private var changes: AnyCancellable?
    private var lastEvent: TimeInterval?
    private var displayedCommand = DeckUSBCommand.connect
    weak var editorAnchor: NSView?

    /// `activate` brings the app forward and returns whether the editor may be shown now.
    init(activate: @escaping @MainActor () -> Bool = { MenuBarController.activateApp() }) {
        self.activate = activate
        super.init()
        let edit = NSMenuItem(title: "키 배치 편집…", action: #selector(openEditor), keyEquivalent: "e")
        edit.target = self
        toggleLine.target = self
        elgatoLine.target = self
        let note = NSMenuItem(title: ElgatoHandoff.notice, action: nil, keyEquivalent: "")
        note.isEnabled = false
        statusLine.isEnabled = false
        d200StatusLine.isEnabled = false
        d200ToggleLine.target = self
        d200DiagnosticLine.target = self
        // Without a target, this reaches the app through the responder chain.
        let quit = NSMenuItem(title: "ColaDeck 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.autoenablesItems = false
        menu.items = [edit, statusLine, toggleLine, elgatoLine, note, .separator(),
                      d200StatusLine, d200ToggleLine, d200DiagnosticLine, .separator(), quit]
        menu.delegate = self
        refresh()
    }

    /// The scene passes its `openWindow` here, which also works while the window is closed.
    func onOpenEditor(_ showWindow: @escaping @MainActor () -> Void) {
        self.showWindow = showWindow
    }

    /// Like `onOpenEditor`, for the window that assigns profiles to the decks. Adds its command below the editor's.
    func onOpenProfiles(_ showProfiles: @escaping @MainActor () -> Void) {
        self.showProfiles = showProfiles
        guard profilesLine.menu == nil else { return }
        profilesLine.target = self
        menu.insertItem(profilesLine, at: 1)
    }

    /// Without a profile, a D200 cannot be connected.
    func followD200Assignment(_ isAssigned: @escaping @MainActor () -> Bool) {
        isD200Assigned = isAssigned
        refresh()
    }

    func follow(_ device: @escaping @MainActor () -> Device, toggle: @escaping @MainActor () -> Void,
                stopRecovery: @escaping @MainActor () -> Void, handoff: @escaping @MainActor () -> Void = {}) {
        self.handoff = handoff
        self.device = device
        self.toggle = toggle
        self.stopRecovery = stopRecovery
        refresh()
    }

    /// `connect` is for normal use. `confirm` shows the warning before it and returns whether the user accepted it.
    /// The diagnostic connection has a warning of its own.
    func followD200(_ d200: @escaping @MainActor () -> D200Link, connect: @escaping @MainActor () -> Void,
                    disconnect: @escaping @MainActor () -> Void, confirm: @escaping @MainActor () -> Bool,
                    connectDiagnostic: @escaping @MainActor () -> Void = {},
                    confirmDiagnostic: @escaping @MainActor () -> Bool = { false }) {
        self.d200 = d200
        connectD200 = { mode in
            switch mode {
            case .normal: connect()
            case .diagnostic: connectDiagnostic()
            }
        }
        disconnectD200 = disconnect
        confirmD200 = { mode in
            switch mode {
            case .normal: confirm()
            case .diagnostic: confirmDiagnostic()
            }
        }
        refresh()
    }

    /// Adds the commands for two devices of the same model. The warnings are those of `followD200`.
    func followPairs(_ pairs: @escaping @MainActor () -> Pairs, connectMK2: @escaping @MainActor () -> Void,
                     connectD200: @escaping @MainActor () -> Void, disconnectD200: @escaping @MainActor () -> Void,
                     connectD200Diagnostic: @escaping @MainActor () -> Void = {}) {
        self.pairs = pairs
        connectMK2Pair = connectMK2
        connectD200Pair = { mode in
            switch mode {
            case .normal: connectD200()
            case .diagnostic: connectD200Diagnostic()
            }
        }
        disconnectD200Pair = disconnectD200
        if bothMK2Line.menu == nil {
            bothMK2Line.target = self
            bothD200Line.target = self
            bothD200DiagnosticLine.target = self
            secondD200Line.isEnabled = false
            menu.insertItem(bothMK2Line, at: menu.index(of: toggleLine) + 1)
            menu.insertItem(bothD200Line, at: menu.index(of: d200DiagnosticLine) + 1)
            menu.insertItem(bothD200DiagnosticLine, at: menu.index(of: bothD200Line) + 1)
            menu.insertItem(secondD200Line, at: menu.index(of: bothD200DiagnosticLine) + 1)
        }
        refresh()
    }

    /// Adds a line of its own below the connection status, which can hold a warning.
    func followD200Result(_ result: @escaping @MainActor () -> D200Result) {
        d200Result = result
        if d200ResultLine.menu == nil {
            d200ResultLine.isEnabled = false
            menu.insertItem(d200ResultLine, at: menu.index(of: d200StatusLine) + 1)
        }
        refresh()
    }

    func install(for controller: DeckController) {
        guard self.item == nil else { return }
        let d200Controller = controller.d200Controller
        let together = controller.d200Together
        followPairs({ [weak controller, weak together] in
            Pairs(isMK2Active: controller?.isPaired == true, isD200Active: together?.isActive == true,
                  canConnectD200: together?.canConnect == true, d200Status: together?.status)
        }, connectMK2: { [weak controller] in controller?.connectBoth() },
           connectD200: { [weak together] in together?.connectNormally() },
           disconnectD200: { [weak together] in together?.disconnect() },
           connectD200Diagnostic: { [weak together] in together?.connect() })
        followD200({ [weak d200Controller] in d200Controller.map { D200Link($0) } ?? D200Link() },
                   connect: { [weak d200Controller] in d200Controller?.connectNormally() },
                   disconnect: { [weak d200Controller] in d200Controller?.disconnect() },
                   confirm: { D200Notice.confirmConnection(.normal) },
                   connectDiagnostic: { [weak d200Controller] in d200Controller?.connect() },
                   confirmDiagnostic: { D200Notice.confirmConnection(.diagnostic) })
        follow({ [weak controller] in
            guard let controller else { return Device() }
            return Device(status: controller.status, isConnected: controller.isConnected,
                          stopping: controller.stopping, handingOff: controller.handingOff, recovering: controller.recovering,
                          isBoardBlocked: controller.editor.isProtected,
                          isAssigned: controller.workspace.assignment(on: .mk2) != nil)
        }, toggle: { [weak controller] in
            guard let controller else { return }
            controller.toggle(editor: controller.editor)
        }, stopRecovery: { [weak controller] in
            controller?.stopRecovery()
        }, handoff: { [weak controller] in controller?.openElgato() })
        followD200Assignment { [weak controller] in controller?.workspace.assignment(on: .d200) != nil }
        followD200Result { [weak controller] in
            guard let controller else { return D200Result() }
            let devices = [controller.d200Controller, controller.d200Together.second]
            return D200Result(notice: controller.d200Notice, profile: controller.workspace.assignment(on: .d200),
                              isUsable: ConsoleSession.current() == .unlocked
                                  && devices.contains { $0.isOwnConnected && $0.normalMode && $0.isShowing })
        }
        // Sent before the change, so read it one turn later. The main queue also runs while the menu is open.
        changes = Publishers.Merge4(controller.objectWillChange, d200Controller.objectWillChange,
                                    together.objectWillChange, together.second.objectWillChange)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.refresh()
            }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        guard let button = item.button else { return }
        let image = Self.icon
            ?? NSImage(systemSymbolName: "square.grid.3x3.fill", accessibilityDescription: "ColaDeck")
        image?.isTemplate = true
        button.image = image
        button.target = self
        button.action = #selector(clicked)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.setAccessibilityLabel("ColaDeck")
        button.setAccessibilityHelp("누르면 키 배치 편집이 열립니다. 다른 명령은 ‘메뉴 열기’를 선택하세요.")
        button.setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "메뉴 열기") { [weak self] in
            guard let self else { return false }
            // The menu blocks until it closes, so VoiceOver gets its answer first.
            self.perform(#selector(self.showMenu), with: nil, afterDelay: 0)
            return true
        }])
    }

    // MARK: Actions

    @objc private func clicked() {
        // A VoiceOver press is not an event, so the current one can still be that of an earlier click.
        let event = NSApp.currentEvent
        let isNew = event?.timestamp != lastEvent
        lastEvent = event?.timestamp
        handle(Click(type: isNew ? event?.type : nil, modifiers: event?.modifierFlags ?? []))
    }

    func handle(_ click: Click) {
        switch click {
        case .editor: openEditor()
        case .menu: showMenu()
        }
    }

    @objc func openEditor() {
        guard activate() else { return }
        if let window = editorAnchor?.window, window.isMiniaturized { window.deminiaturize(nil) }
        showWindow()
    }

    @objc func openProfiles() {
        guard activate() else { return }
        showProfiles()
    }

    @objc func openElgato() {
        let current = device()
        guard !current.stopping, !current.handingOff, displayedCommand == current.command else { return }
        handoff()
    }

    @objc func toggleDevice() {
        let current = device()
        // The menu label may be one queue turn behind the device. Never run a command other than the shown one.
        guard current.canPerform else { return }
        displayedCommand.perform(current: current.command, stopRecovery: stopRecovery, toggle: toggle)
    }

    /// Independent of the MK.2. Connecting asks first, disconnecting does not.
    @objc func toggleD200() {
        let current = d200(), shown = displayedD200Command
        guard current.canPerform, current.command == shown else { return }
        switch shown {
        case .disconnect:
            disconnectD200()
        case .connect:
            askToConnectD200(.normal)
        }
    }

    /// Only shows the page and recognizes keys. Never replaces a connection.
    @objc func diagnoseD200() {
        guard displayedD200Command == .connect else { return }
        askToConnectD200(.diagnostic)
    }

    private var canConnectD200: Bool { isD200Assigned() && d200().canConnect }

    private func askToConnectD200(_ mode: D200LinkMode) {
        guard canConnectD200, activate(), confirmD200(mode) else { return }
        // The device, its profile or the helper may have changed while the question was open.
        if canConnectD200 { connectD200(mode) }
    }

    /// Two devices are never connected without this command. Returning them works like returning one.
    @objc func connectBothMK2() {
        guard canConnectBothMK2, displayedCommand == .connect else { return }
        connectMK2Pair()
    }

    private var canConnectBothMK2: Bool {
        let current = device()
        return current.canPerform && current.command == .connect
    }

    @objc func toggleBothD200() {
        let current = pairs()
        // The label may be out of date.
        guard current.isD200Active == displayedPairs.isD200Active else { return }
        guard !current.isD200Active else { return disconnectD200Pair() }
        askToConnectBothD200(.normal)
    }

    @objc func diagnoseBothD200() {
        guard !displayedPairs.isD200Active else { return }
        askToConnectBothD200(.diagnostic)
    }

    private func askToConnectBothD200(_ mode: D200LinkMode) {
        let current = pairs()
        guard current.canConnectD200, !current.isD200Active, activate(), confirmD200(mode) else { return }
        let latest = pairs()
        if latest.canConnectD200, !latest.isD200Active { connectD200Pair(mode) }
    }

    /// The item has a menu only while it is open. Otherwise a primary click would open it, too.
    @objc private func showMenu() {
        refresh()
        guard let item, item.menu == nil else { return }
        item.menu = menu
        item.button?.performClick(nil)
    }

    func menuDidClose(_ menu: NSMenu) { item?.menu = nil }

    func refresh() {
        let current = device()
        displayedCommand = current.command
        // The status stays, because it can tell that USB was not returned.
        statusLine.title = current.isAssigned ? current.status : "\(current.status) · \(Self.unassignedNote)"
        toggleLine.title = displayedCommand.title
        toggleLine.isEnabled = current.canPerform
        toggleLine.toolTip = current.isAssigned ? nil : Self.assignHint
        elgatoLine.title = ElgatoHandoff.title(connected: current.isConnected || current.recovering)
        elgatoLine.isEnabled = !current.stopping && !current.handingOff
        let link = d200()
        displayedD200Command = link.command
        let hasD200Profile = isD200Assigned()
        d200StatusLine.title = hasD200Profile ? link.menuTitle : "\(link.menuTitle) · \(Self.unassignedNote)"
        let result = d200ResultFilter.text(d200Result())
        d200ResultLine.title = result.map { "D200 최근 동작 · \($0)" } ?? ""
        d200ResultLine.isHidden = result == nil
        d200ToggleLine.title = link.command.title
        d200ToggleLine.isEnabled = link.canPerform && (link.isConnected || hasD200Profile)
        d200ToggleLine.toolTip = !hasD200Profile ? Self.assignHint : link.isConnected || link.isHelperReady
            ? nil : "‘기기 설정’의 D200에서 헬퍼를 먼저 등록하고 승인하세요."
        d200DiagnosticLine.title = D200LinkMode.diagnostic.command()
        d200DiagnosticLine.isEnabled = hasD200Profile && link.canConnect
        d200DiagnosticLine.state = link.mode == .diagnostic ? .on : .off
        d200DiagnosticLine.toolTip = link.isConnected ? D200LinkMode.changeNote
            : d200ToggleLine.toolTip ?? D200LinkMode.diagnostic.note
        displayedPairs = pairs()
        bothMK2Line.title = displayedPairs.isMK2Active ? "MK.2 두 대 함께 사용 중" : "MK.2 두 대 함께 연결"
        bothMK2Line.state = displayedPairs.isMK2Active ? .on : .off
        bothMK2Line.isEnabled = canConnectBothMK2
        bothD200Line.title = displayedPairs.isD200Active ? "D200 두 대 연결 해제" : D200LinkMode.normal.command(pair: true)
        bothD200Line.isEnabled = displayedPairs.isD200Active || displayedPairs.canConnectD200
        bothD200DiagnosticLine.title = D200LinkMode.diagnostic.command(pair: true)
        bothD200DiagnosticLine.isEnabled = !displayedPairs.isD200Active && displayedPairs.canConnectD200
        bothD200DiagnosticLine.toolTip = displayedPairs.isD200Active
            ? D200LinkMode.changeNote : D200LinkMode.diagnostic.note
        secondD200Line.title = displayedPairs.d200Status.map { "두 번째 D200 · \($0)" } ?? ""
        secondD200Line.isHidden = displayedPairs.d200Status == nil
    }

    private static func activateApp() -> Bool {
        if NSApp.isHidden { NSApp.unhide(nil) }
        NSApp.activate(ignoringOtherApps: true)
        // An open alert, such as the one before quitting, has to be answered first.
        guard NSApp.modalWindow == nil else { return false }
        return true
    }
}

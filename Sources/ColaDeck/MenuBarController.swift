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
        var command: DeckUSBCommand { DeckUSBCommand(isConnected: isConnected, recovering: recovering) }
        var canPerform: Bool { !handingOff && command.isEnabled(stopping: stopping, isBoardBlocked: isBoardBlocked) }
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
    private var d200: @MainActor () -> D200Link = { D200Link() }
    private var connectD200: @MainActor () -> Void = {}
    private var disconnectD200: @MainActor () -> Void = {}
    private var confirmD200: @MainActor () -> Bool = { false }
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
        // Without a target, this reaches the app through the responder chain.
        let quit = NSMenuItem(title: "ColaDeck 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.autoenablesItems = false
        menu.items = [edit, statusLine, toggleLine, elgatoLine, note, .separator(),
                      d200StatusLine, d200ToggleLine, .separator(), quit]
        menu.delegate = self
        refresh()
    }

    /// The scene passes its `openWindow` here, which also works while the window is closed.
    func onOpenEditor(_ showWindow: @escaping @MainActor () -> Void) {
        self.showWindow = showWindow
    }

    func follow(_ device: @escaping @MainActor () -> Device, toggle: @escaping @MainActor () -> Void,
                stopRecovery: @escaping @MainActor () -> Void, handoff: @escaping @MainActor () -> Void = {}) {
        self.handoff = handoff
        self.device = device
        self.toggle = toggle
        self.stopRecovery = stopRecovery
        refresh()
    }

    /// `confirm` shows the warning before connecting and returns whether the user accepted it.
    func followD200(_ d200: @escaping @MainActor () -> D200Link, connect: @escaping @MainActor () -> Void,
                    disconnect: @escaping @MainActor () -> Void, confirm: @escaping @MainActor () -> Bool) {
        self.d200 = d200
        connectD200 = connect
        disconnectD200 = disconnect
        confirmD200 = confirm
        refresh()
    }

    func install(for controller: DeckController) {
        guard self.item == nil else { return }
        let d200Controller = controller.d200Controller
        followD200({ [weak d200Controller] in d200Controller.map { D200Link($0) } ?? D200Link() },
                   connect: { [weak d200Controller] in d200Controller?.connect() },
                   disconnect: { [weak d200Controller] in d200Controller?.disconnect() },
                   confirm: { D200Notice.confirmConnection() })
        follow({ [weak controller] in
            guard let controller else { return Device() }
            return Device(status: controller.status, isConnected: controller.isConnected,
                          stopping: controller.stopping, handingOff: controller.handingOff, recovering: controller.recovering,
                          isBoardBlocked: controller.editor.isProtected)
        }, toggle: { [weak controller] in
            guard let controller else { return }
            controller.toggle(editor: controller.editor)
        }, stopRecovery: { [weak controller] in
            controller?.stopRecovery()
        }, handoff: { [weak controller] in controller?.openElgato() })
        // Sent before the change, so read it one turn later. The main queue also runs while the menu is open.
        changes = Publishers.Merge(controller.objectWillChange, d200Controller.objectWillChange)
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
            guard activate(), confirmD200() else { return }
            // The device or the helper may have changed while the question was open.
            let latest = d200()
            if latest.canPerform, latest.command == .connect { connectD200() }
        }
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
        statusLine.title = current.status
        toggleLine.title = displayedCommand.title
        toggleLine.isEnabled = current.canPerform
        elgatoLine.title = ElgatoHandoff.title(connected: current.isConnected || current.recovering)
        elgatoLine.isEnabled = !current.stopping && !current.handingOff
        let link = d200()
        displayedD200Command = link.command
        d200StatusLine.title = link.menuTitle
        d200ToggleLine.title = link.command.title
        d200ToggleLine.isEnabled = link.canPerform
        d200ToggleLine.toolTip = link.isConnected || link.isHelperReady
            ? nil : "편집 화면의 ‘D200 설정’에서 도우미를 먼저 등록하고 승인하세요."
    }

    private static func activateApp() -> Bool {
        if NSApp.isHidden { NSApp.unhide(nil) }
        NSApp.activate(ignoringOtherApps: true)
        // An open alert, such as the one before quitting, has to be answered first.
        guard NSApp.modalWindow == nil else { return false }
        return true
    }
}

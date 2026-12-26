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
    }

    let menu = NSMenu()
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let toggleLine = NSMenuItem(title: "", action: #selector(MenuBarController.toggleDevice), keyEquivalent: "")
    private let activate: @MainActor () -> Bool
    private var showWindow: @MainActor () -> Void = {}
    private var device: @MainActor () -> Device = { Device() }
    private var toggle: @MainActor () -> Void = {}
    private var item: NSStatusItem?
    private var changes: AnyCancellable?
    private var lastEvent: TimeInterval?
    private var displayedConnection = false
    weak var editorAnchor: NSView?

    /// `activate` brings the app forward and returns whether the editor may be shown now.
    init(activate: @escaping @MainActor () -> Bool = { MenuBarController.activateApp() }) {
        self.activate = activate
        super.init()
        let edit = NSMenuItem(title: "키 배치 편집…", action: #selector(openEditor), keyEquivalent: "e")
        edit.target = self
        toggleLine.target = self
        statusLine.isEnabled = false
        // Without a target, this reaches the app through the responder chain.
        let quit = NSMenuItem(title: "ColaDeck 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.autoenablesItems = false
        menu.items = [edit, statusLine, toggleLine, .separator(), quit]
        menu.delegate = self
        refresh()
    }

    /// The scene passes its `openWindow` here, which also works while the window is closed.
    func onOpenEditor(_ showWindow: @escaping @MainActor () -> Void) {
        self.showWindow = showWindow
    }

    func follow(_ device: @escaping @MainActor () -> Device, toggle: @escaping @MainActor () -> Void) {
        self.device = device
        self.toggle = toggle
        refresh()
    }

    func install(for controller: DeckController) {
        guard self.item == nil else { return }
        follow({ [weak controller] in
            guard let controller else { return Device() }
            return Device(status: controller.status, isConnected: controller.isConnected,
                          stopping: controller.stopping)
        }, toggle: { [weak controller] in
            guard let controller else { return }
            controller.toggle(editor: controller.editor)
        })
        // Sent before the change, so read it one turn later. The main queue also runs while the menu is open.
        changes = controller.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refresh()
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        guard let button = item.button else { return }
        let image = NSImage(systemSymbolName: "square.grid.3x3.fill", accessibilityDescription: "ColaDeck")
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

    @objc func toggleDevice() {
        let current = device()
        // The menu label may be one queue turn behind a disconnect. Never invert the command.
        guard !current.stopping, current.isConnected == displayedConnection else { return }
        toggle()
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
        displayedConnection = current.isConnected
        statusLine.title = current.status
        toggleLine.title = current.isConnected ? "USB 반납" : "MK.2 연결"
        toggleLine.isEnabled = !current.stopping
    }

    private static func activateApp() -> Bool {
        if NSApp.isHidden { NSApp.unhide(nil) }
        NSApp.activate(ignoringOtherApps: true)
        // An open alert, such as the one before quitting, has to be answered first.
        guard NSApp.modalWindow == nil else { return false }
        return true
    }
}

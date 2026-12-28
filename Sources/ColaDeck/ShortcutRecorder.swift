import AppKit
import DeckCore
import SwiftUI

// MARK: - Recorder

/// Records one key press after an explicit click and reports it once.
/// Give it an `id` for the edited key, so that a recording never outlives its target.
struct ShortcutRecorder: View {
    private let chord: (ShortcutChord) -> Void
    @StateObject private var session = ShortcutSession()
    @Environment(\.isEnabled) private var isEnabled

    init(chord: @escaping (ShortcutChord) -> Void) { self.chord = chord }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if session.isRecording { session.cancel() } else { session.start() }
            } label: {
                Label(session.isRecording ? "입력 취소" : "직접 입력",
                      systemImage: session.isRecording ? "xmark.circle" : "keyboard")
            }
            .background(ShortcutField(session: session, chord: chord))
            if session.isRecording {
                note("키를 누르세요. Esc를 누르면 취소합니다.", .secondary)
            }
            if let notice = session.notice { note(notice.text, .orange) }
        }
        .onChange(of: isEnabled) { if !isEnabled { session.cancel() } }
        .onDisappear { session.cancel() }
        .task(id: session.isActive) {
            while session.isActive, !Task.isCancelled {
                session.checkLock()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func note(_ text: String, _ color: Color) -> some View {
        Text(text).font(.caption).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Events

struct ShortcutKeyEvent: Equatable {
    var keyCode: UInt16
    var modifiers: ShortcutModifiers = []
    var isDown = true
    var isRepeat = false
}

extension ShortcutKeyEvent {
    /// Nil for other events, which raise an exception when asked for a key code.
    init?(_ event: NSEvent) {
        guard event.type == .keyDown || event.type == .keyUp else { return nil }
        self.init(keyCode: event.keyCode, modifiers: Self.modifiers(event.modifierFlags),
                  isDown: event.type == .keyDown, isRepeat: event.isARepeat)
    }

    /// Drops fn, keypad and Caps Lock. macOS sets fn by itself for function and arrow keys.
    static func modifiers(_ flags: NSEvent.ModifierFlags) -> ShortcutModifiers {
        var result: ShortcutModifiers = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.shift) { result.insert(.shift) }
        return result
    }
}

// MARK: - Session

@MainActor
final class ShortcutSession: ObservableObject {
    enum Phase: Equatable {
        case idle, recording
        /// The accepted key is still down. Its repeats must not reach the menus, where a held ⌘Q would quit.
        case settling(UInt16)
    }

    enum Notice: Equatable {
        case unsupported, locked, noFocus

        var text: String {
            switch self {
            case .unsupported: "이 키는 쓸 수 없습니다. 다른 키를 누르세요."
            case .locked: "Mac 잠금을 해제한 뒤 다시 시도하세요."
            case .noFocus: "키 입력을 받을 수 없습니다. 이 창을 클릭한 뒤 다시 시도하세요."
            }
        }
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var notice: Notice?

    var onChord: (ShortcutChord) -> Void = { _ in }
    var takeFocus: () -> Bool = { false }
    var releaseFocus: () -> Void = {}

    private static let escape: UInt16 = 53
    private let isUnlocked: () -> Bool

    init(isUnlocked: @escaping () -> Bool = { ConsoleSession.current() == .unlocked }) {
        self.isUnlocked = isUnlocked
    }

    var isRecording: Bool { phase == .recording }
    var isActive: Bool { phase != .idle }

    func start() {
        guard !isRecording else { return }
        guard isUnlocked() else {
            cancel()
            notice = .locked
            return
        }
        notice = nil
        // The field accepts focus only while the session is active.
        phase = .recording
        guard takeFocus() else {
            cancel()
            notice = .noFocus
            return
        }
    }

    func cancel() {
        guard isActive else { return }
        focusLost()
        releaseFocus()
    }

    /// The field has already given up its focus.
    func focusLost() {
        guard isActive else { return }
        phase = .idle
        notice = nil
    }

    func checkLock() {
        if isActive, !isUnlocked() { cancel() }
    }

    /// Returns whether the event was consumed and must go nowhere else.
    func handle(_ event: ShortcutKeyEvent) -> Bool {
        switch phase {
        case .idle:
            return false
        case .settling(let held):
            if event.isDown {
                if event.isRepeat, event.keyCode == held { return true }
                // A new press belongs to the app again.
                cancel()
                return false
            }
            if event.keyCode == held { cancel() }
            return true
        case .recording:
            // A repeat comes from a key held since before the click.
            guard event.isDown, !event.isRepeat else { return true }
            record(event)
            return true
        }
    }

    private func record(_ event: ShortcutKeyEvent) {
        guard isUnlocked() else { return cancel() }
        if event.keyCode == Self.escape {
            notice = nil
            phase = .settling(event.keyCode)
            return
        }
        let chord = ShortcutChord(keyCode: event.keyCode, modifiers: event.modifiers)
        guard chord.isSupportedKey else {
            notice = .unsupported
            return
        }
        notice = nil
        phase = .settling(event.keyCode)
        onChord(chord)
    }
}

// MARK: - Field

private struct ShortcutField: NSViewRepresentable {
    let session: ShortcutSession
    let chord: (ShortcutChord) -> Void

    func makeNSView(context: Context) -> ShortcutFieldView { ShortcutFieldView(session: session) }
    func updateNSView(_ view: ShortcutFieldView, context: Context) { session.onChord = chord }
}

/// Invisible, and focusable only while its session is active.
class ShortcutFieldView: NSView {
    private let session: ShortcutSession
    private var monitor: Any?

    init(session: ShortcutSession) {
        self.session = session
        super.init(frame: .zero)
        session.takeFocus = { [weak self] in self?.takeFocus() ?? false }
        session.releaseFocus = { [weak self] in self?.releaseFocus() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var isFocused: Bool { window?.firstResponder === self }

    func takeFocus() -> Bool {
        guard let window, window.isKeyWindow, window.makeFirstResponder(self) else { return false }
        startMonitoring()
        return true
    }

    func releaseFocus() {
        stopMonitoring()
        if isFocused { window?.makeFirstResponder(nil) }
    }

    override var acceptsFirstResponder: Bool { session.isActive }
    override var canBecomeKeyView: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    static let finishedEditing = Notification.Name("ColaDeck.shortcutFinishedEditing")

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        stopMonitoring()
        session.focusLost()
        NotificationCenter.default.post(name: Self.finishedEditing, object: self)
        return true
    }

    override func keyDown(with event: NSEvent) {
        if !receive(event) { super.keyDown(with: event) }
    }

    override func keyUp(with event: NSEvent) {
        if !receive(event) { super.keyUp(with: event) }
    }

    /// AppKit offers key equivalents to every view in the window, focused or not.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isFocused, receive(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        session.cancel()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let newWindow {
            center.addObserver(self, selector: #selector(windowResignedKey),
                               name: NSWindow.didResignKeyNotification, object: newWindow)
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        session.cancel()
    }

    @objc private func windowResignedKey(_ notification: Notification) { session.cancel() }

    private func receive(_ event: NSEvent) -> Bool {
        guard let key = ShortcutKeyEvent(event) else { return false }
        return session.handle(key)
    }

    // MARK: Monitor

    /// Sees only events already sent to this app, and only while the field has the focus.
    /// Without it, a SwiftUI button in the same window could claim its shortcut first, such as ⌘S for saving,
    /// and AppKit would drop the release of a key while ⌘ is down.
    private func startMonitoring() {
        stopMonitoring()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self, self.isFocused, event.window === self.window, self.receive(event) else { return event }
            return nil
        }
    }

    private func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

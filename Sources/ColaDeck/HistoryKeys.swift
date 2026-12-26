import AppKit
import SwiftUI

enum HistoryCommand: Equatable {
    case undo, redo

    private static let zKey: UInt16 = 6

    /// ⌘Z and ⇧⌘Z, also on layouts that type no Latin letters.
    init?(_ event: NSEvent) {
        guard event.type == .keyDown else { return nil }
        let texts = [event.characters, event.charactersIgnoringModifiers].compactMap { $0?.lowercased() }
        let hasNoLatin = texts.allSatisfy { text in text.unicodeScalars.allSatisfy { !$0.isASCII } }
        guard texts.contains("z") || (event.keyCode == Self.zKey && hasNoLatin) else { return nil }
        let modifiers = ShortcutKeyEvent.modifiers(event.modifierFlags)
        if modifiers == [.command] {
            self = .undo
        } else if modifiers == [.command, .shift] {
            self = .redo
        } else {
            return nil
        }
    }
}

/// Takes ⌘Z and ⇧⌘Z in the editor window only. Sheets are windows of their own, so they never get here.
struct HistoryKeys: NSViewRepresentable {
    /// Returns whether there was anything to do.
    let onCommand: (HistoryCommand) -> Bool

    func makeNSView(context: Context) -> HistoryKeysView { HistoryKeysView(onCommand: onCommand) }
    func updateNSView(_ view: HistoryKeysView, context: Context) { view.onCommand = onCommand }
}

/// Invisible. A SwiftUI shortcut would also win over the undo of a text field that is being edited.
final class HistoryKeysView: NSView {
    var onCommand: (HistoryCommand) -> Bool

    init(onCommand: @escaping (HistoryCommand) -> Bool) {
        self.onCommand = onCommand
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    /// Text has its own undo, a composition must not be interrupted, and a recorder wants every key.
    static func yields(to responder: NSResponder?) -> Bool {
        responder is NSText || responder is ShortcutFieldView
            || (responder as? any NSTextInputClient)?.hasMarkedText() == true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let command = HistoryCommand(event), let window, window.isKeyWindow, window.attachedSheet == nil,
              !Self.yields(to: window.firstResponder) else { return super.performKeyEquivalent(with: event) }
        // Never passed on, or the menu would undo text in a field that is not being edited anymore.
        if !event.isARepeat, !onCommand(command) { NSSound.beep() }
        return true
    }
}

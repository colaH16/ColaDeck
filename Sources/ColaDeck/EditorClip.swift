import AppKit
import DeckCore
import SwiftUI

/// Stored by the editor, never exported to the macOS pasteboard.
enum EditorClip: Equatable {
    case key(EditorSlot, Entry, cut: Bool)
    case step(MultiAction, UUID, cut: Bool)
}

/// AC-072. Only copied keys cross editors. Keep all dependencies pinned to the saved graph
/// and identify this copy even when two different models have identical first-page UUIDs.
struct ForeignKeyClip {
    let id = UUID()
    let clip: EditorClip
    let source: Board
}

/// A move is pending only in the destination editor until it saves both lists together.
struct StepMove: Equatable {
    let original: MultiAction
    let stepID: UUID
    let inserted: [MultiStep]

    func remaining(afterSaving target: MultiAction, replacing previous: MultiAction?,
                   clip: EditorClip?, in board: Board) -> MultiAction? {
        guard case .step(original, stepID, _) = clip,
              board.multi(original.id) == original, original.id != target.id,
              let selected = original.steps.first(where: { $0.id == stepID }),
              let first = inserted.first, let last = inserted.last,
              let index = target.steps.firstIndex(where: { $0.id == first.id }),
              target.steps[index...].starts(with: inserted),
              previous?.steps.contains(where: { old in inserted.contains { $0.id == old.id } }) != true,
              last.continueOnFailure == selected.continueOnFailure else { return nil }
        if case .shortcut(let chord, let parent) = selected.command {
            guard inserted.count == 2, let opened = original.steps.first(where: { $0.id == parent }),
                  first.command == opened.command, first.continueOnFailure == opened.continueOnFailure,
                  last.command == .shortcut(chord, openedBy: first.id) else { return nil }
        } else {
            guard inserted.count == 1, first.command == selected.command else { return nil }
        }
        var remaining = original
        remaining.steps.removeAll { $0.id == stepID }
        return remaining.isValid ? remaining : nil
    }
}

enum ClipCommand: Equatable {
    case copy, cut, paste, move

    init?(_ event: NSEvent) {
        guard event.type == .keyDown else { return nil }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control, .function])
        let move = flags == [.command, .option]
        guard move || flags == .command || flags == .control else { return nil }
        let text = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let key: String
        if text.unicodeScalars.contains(where: { $0.isASCII && $0.value >= 32 }) {
            key = text
        } else {
            // Korean input and Control combinations may not produce a Latin letter.
            switch event.keyCode {
            case 8: key = "c"
            case 7: key = "x"
            case 9: key = "v"
            default: return nil
            }
        }
        switch key {
        case "c" where !move: self = .copy
        case "x" where !move: self = .cut
        case "v": self = move ? .move : .paste
        default: return nil
        }
    }
}

/// Local to the window containing the grid or list. Control keystrokes do not
/// always go through AppKit's menu key-equivalent dispatch.
struct ClipKeys: NSViewRepresentable {
    var enabled = true
    let onCommand: (ClipCommand) -> Void

    func makeNSView(context: Context) -> ClipKeysView { ClipKeysView(frame: .zero) }
    func updateNSView(_ view: ClipKeysView, context: Context) { view.onCommand = enabled ? onCommand : nil }
    static func dismantleNSView(_ view: ClipKeysView, coordinator: ()) { view.stop() }
}

final class ClipKeysView: NSView {
    var onCommand: ((ClipCommand) -> Void)?
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let onCommand, let window, event.window === window,
                  window.isKeyWindow, window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor,
                  !HistoryKeysView.yields(to: window.firstResponder),
                  let command = ClipCommand(event) else { return event }
            if !event.isARepeat { onCommand(command) }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

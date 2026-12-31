import Accessibility
import AppKit
import DeckCore
import SwiftUI

// MARK: - Keys

/// What a key press does while the grid itself has the focus. Text fields and recorders never get here.
enum GridCommand: Equatable {
    case select(MoveCommandDirection)
    /// Only aims at another slot. Nothing moves before `activate`.
    case move(MoveCommandDirection)
    /// Edits the key, or drops the one that is being moved.
    case activate
    case clear, cancel, save
    /// Opens the page or folder of the key, or returns from it.
    case open, back
    case previousPage, nextPage
    /// A key that is still held down. Swallowed, so that nothing happens twice.
    case held

    /// Nil for everything else, including the ⌃⌥ combinations of VoiceOver.
    init?(_ key: KeyEquivalent, modifiers: SwiftUI.EventModifiers, isRepeat: Bool) {
        let used = modifiers.intersection([.command, .option, .control, .shift])
        guard let command = Self.command(key.character, used) else { return nil }
        if isRepeat, case .select = command {
            self = command
        } else {
            self = isRepeat ? .held : command
        }
    }

    private static func command(_ key: Character, _ modifiers: SwiftUI.EventModifiers) -> GridCommand? {
        if let direction = direction(of: key) {
            if modifiers.isEmpty { return .select(direction) }
            if modifiers == .option { return .move(direction) }
            guard modifiers == .command else { return nil }
            switch direction {
            case .down: return .open
            case .up: return .back
            case .left: return .previousPage
            case .right: return .nextPage
            @unknown default: return nil
            }
        }
        // Reaches the grid only while the save button is disabled.
        if modifiers == .command { return ["s", "S", "ㄴ"].contains(key) ? .save : nil }
        guard modifiers.isEmpty else { return nil }
        switch key {
        case KeyEquivalent.return.character, KeyEquivalent.space.character, "\u{3}": return .activate
        // The delete key of a Mac types U+007F, not the character of `KeyEquivalent.delete`.
        case KeyEquivalent.delete.character, KeyEquivalent.deleteForward.character, "\u{7F}": return .clear
        case KeyEquivalent.escape.character: return .cancel
        default: return nil
        }
    }

    private static func direction(of key: Character) -> MoveCommandDirection? {
        switch key {
        case KeyEquivalent.leftArrow.character: return .left
        case KeyEquivalent.rightArrow.character: return .right
        case KeyEquivalent.upArrow.character: return .up
        case KeyEquivalent.downArrow.character: return .down
        default: return nil
        }
    }
}

// MARK: - Grid and inspector

/// What the grid asks of the inspector, and how the focus comes back.
struct GridLink: Equatable {
    enum Request: Hashable {
        case edit, clear, save, revert
    }

    var request: Request?
    /// Grows whenever the grid should take the focus back.
    private(set) var returns = 0

    mutating func returnToGrid() {
        request = nil
        returns += 1
    }
}

// MARK: - Moving

/// A move that is aimed with the keyboard and changes nothing yet.
struct GridMove: Equatable {
    /// Changes even when a device round trip returns to the same page and selected slot.
    private let dragNonce: String
    private let grid: DeckGrid
    let revision: Int
    let source: Int
    private(set) var target: Int

    /// Nil if the selected key cannot move, or at the edge.
    @MainActor init?(_ model: EditorModel, toward direction: MoveCommandDirection) {
        guard model.canMoveKey(at: model.selection),
              let target = DeckSpec.neighbor(of: model.selection, toward: direction, grid: model.displayGrid) else { return nil }
        grid = model.displayGrid
        dragNonce = model.dragNonce
        revision = model.slotRevision
        source = model.selection
        self.target = target
    }

    /// False at the edge.
    mutating func step(_ direction: MoveCommandDirection) -> Bool {
        guard let next = DeckSpec.neighbor(of: target, toward: direction, grid: grid) else { return false }
        target = next
        return true
    }

    /// Undo, reloading, another key or another page end the move.
    @MainActor func isCurrent(in model: EditorModel) -> Bool {
        dragNonce == model.dragNonce && grid == model.displayGrid && revision == model.slotRevision && source == model.selection
            && model.canMoveKey(at: source)
    }
}

// MARK: - Speech

@MainActor
enum GridVoice {
    /// Results outrank what VoiceOver says about the focus that moves at the same time.
    static func say(_ text: String, isResult: Bool = true) {
        var announcement = AttributedString(text)
        announcement.accessibilitySpeechAnnouncementPriority = isResult ? .high : .default
        AccessibilityNotification.Announcement(announcement).post()
    }

    static func refuse(_ reason: String) {
        NSSound.beep()
        say(reason)
    }
}

/// Everything about a slot that is not drawn as text.
struct GridSlotStatus: Equatable {
    private let grid: DeckGrid
    let index: Int
    let kind: KeyKind?
    let isPreview: Bool
    let hasDraft: Bool
    let isUnfinished: Bool
    /// Nil for an empty slot, and in the locked preview.
    let lockText: String?
    /// Why nothing can be edited.
    let block: String?

    /// `lockedSlots` are those of the current page, if they are known already.
    @MainActor init(_ model: EditorModel, at index: Int, lockedSlots: [Entry?]? = nil) {
        let entry = model.slots[index]
        self.index = index
        grid = model.displayGrid
        kind = entry?.kind
        isPreview = model.preview
        hasDraft = model.hasDraft(at: index)
        isUnfinished = !model.preview && model.hasIncompleteInput && model.selection == index
        block = model.editBlock
        if entry != nil, !model.preview, model.grid.position(of: index) == nil {
            // This profile never shows its last key while locked, on any deck.
            lockText = model.isStorage(index) ? nil : "잠금 중 숨김"
        } else if let entry, !model.preview {
            let locked = lockedSlots ?? model.layout.slots(model.page, locked: true)
            lockText = locked[index] != nil ? "잠금 중 표시"
                : entry.visible ? "잠금 중 페이지 숨김" : "잠금 중 숨김"
        } else {
            lockText = nil
        }
    }

    /// `key` is what the slot shows. In the locked preview, an empty slot and a hidden key sound the same.
    func text(for key: KeyPreview?) -> String {
        var parts: [String] = []
        if let key {
            if key.captionLines.isEmpty, key.quota == nil, let icon = KeyIconName.name(of: key.tile.symbol) {
                parts.append("\(icon) 아이콘")
            }
            parts.append(key.accessibilityText)
            if let kindText { parts.append(kindText) }
        } else {
            parts.append(isPreview ? "꺼짐" : "빈 칸")
        }
        if hasDraft { parts.append("저장 안 된 변경 있음") }
        if isUnfinished { parts.append("고르던 동작 있음") }
        if let lockText { parts.append(lockText) }
        if let position = grid.position(of: index) {
            parts.append("\(position.row + 1)행 \(position.column + 1)열")
        } else {
            parts.append("보관함 · D200에 표시되지 않음")
        }
        return parts.joined(separator: ", ")
    }

    var hint: String {
        if let block { return isPreview ? "" : block }
        switch kind {
        case nil: return "편집하면 키를 추가합니다."
        case .back?: return "옮기거나 비울 수 없습니다."
        default: return ""
        }
    }

    private var kindText: String? {
        switch kind {
        case .folder?: return "폴더 키"
        case .previous?: return "이전 페이지 키"
        case .next?: return "다음 페이지 키"
        case .back?: return "뒤로 키, 위치 고정"
        case .regular?, nil: return nil
        }
    }
}

extension EditorModel {
    /// Why no key can be changed right now, and what to do about it.
    var editBlock: String? {
        if isProtected { return (diagnostic == nil ? SaveBlock.conflict : SaveBlock.unavailable).text }
        return preview ? "잠금 미리보기에서는 바꿀 수 없습니다. 미리보기를 닫고 편집하세요." : nil
    }

    /// Nil exactly when the selected key can be cleared.
    var clearBlock: String? {
        guard !canClear else { return nil }
        if let editBlock { return editBlock }
        if selectedEntry?.kind == .back { return "뒤로 키는 비울 수 없습니다. 다른 키를 고르세요." }
        return isDirty ? "저장하지 않은 입력만 있는 칸입니다. ‘되돌리기’로 지우세요." : "이미 빈 칸입니다."
    }

    /// The saved face of the selected key. Live values are left to the key itself.
    var selectionText: String {
        let key = slots[selection].map { KeyPreview($0) }
        return "\(selection + 1)번 키, \(GridSlotStatus(self, at: selection).text(for: key))"
    }

    // MARK: Results

    /// Saves the selected key and tells what came of it. Nil while a sheet asks about the timing.
    func saveReport() -> String? {
        guard canSave else { return saveBlock(awaitsAction: false)?.text }
        saveDraft()
        return timingComparison == nil ? status.text : nil
    }

    func clearReport() -> String {
        if let clearBlock { return clearBlock }
        clearSelection()
        return status.text
    }

    func revertReport() -> String {
        if let editBlock { return editBlock }
        revertDraft()
        return "\(selection + 1)번 키의 저장하지 않은 변경을 되돌렸습니다."
    }
}

/// Offered by VoiceOver on the key itself.
struct GridSlotActions: View {
    @ObservedObject var model: EditorModel
    let index: Int
    let onRequest: (GridLink.Request) -> Void

    var body: some View {
        if !model.readOnly {
            Button("편집") { onRequest(.edit) }
            if model.hasDraft(at: index) {
                Button("저장") { onRequest(.save) }
                Button("되돌리기") { onRequest(.revert) }
            }
            if let entry = model.slots[index], entry.kind != .back {
                Button("비우기") { onRequest(.clear) }
            }
        }
    }
}

import DeckCore
import Foundation

/// The choices of the input tab. `KeyInputMode` only tells the two that run something apart.
enum InputChoice: CaseIterable, Hashable, Sendable {
    /// The key only shows something, and pressing it does nothing.
    case readOnly
    case press, hold

    init(_ mode: KeyInputMode) {
        self = mode == .hold ? .hold : .press
    }

    var title: String {
        switch self {
        case .readOnly: return "읽기 전용"
        case .press: return KeyInputMode.press.title
        case .hold: return KeyInputMode.hold.title
        }
    }
}

extension TileDraft {
    /// Never stored; it follows from the actions. A key without any is read only.
    var inputChoice: InputChoice {
        guard kind == .regular else { return .press }
        if isHoldKey { return .hold }
        return action == nil && longAction == nil ? .readOnly : .press
    }

    /// What a gesture does, including the short press built into folder and page keys.
    func shownAction(longPress: Bool) -> KeyAction? {
        switch kind {
        case .regular: return boundAction(longPress: longPress)
        case .folder: return longPress ? nil : child.map(KeyAction.folder)
        case .previous: return longPress ? nil : .previousPage
        case .next: return longPress ? nil : .nextPage
        case .back: return nil
        }
    }

    /// Turns a folder or page key into a regular key with the same short press, which can then be
    /// replaced or paired. Those keys show while locked on their own, but a regular key needs a
    /// permission nobody gave yet, so it starts hidden.
    mutating func becomeRegular() {
        guard kind != .regular, kind != .back else { return }
        action = shownAction(longPress: false)
        longAction = nil
        suppressDefaultLong = false
        cancelOverride = nil
        kind = .regular
        child = nil
        visible = false
    }

    /// Removes everything the key runs. Permissions to run while locked are part of the actions,
    /// so they go as well. Title, icon, display and visibility stay.
    mutating func removeInputs() {
        guard kind != .back else { return }
        becomeRegular()
        action = nil
        longAction = nil
        suppressDefaultLong = false
        cancelOverride = nil
    }
}

extension EditorModel {
    /// Read only empties the draft at once, but saves nothing, and going straight back brings the
    /// inputs back. The other choices leave every action in place until another one is picked.
    func chooseInput(_ choice: InputChoice, with modeSwitch: inout InputModeSwitch) {
        let current = draft
        guard !readOnly, current.kind != .back, choice != modeSwitch.choice(for: current) else { return }
        modeSwitch.request(choice, for: current)
        if choice == .readOnly { removeInputs() } else { restoreInputs(of: choice) }
    }

    /// Assigns a service that needs no target. The others are only opened, and leave the key as it
    /// is until their target is picked.
    func chooseService(_ service: ActionService, longPress: Bool, with modeSwitch: inout InputModeSwitch) {
        guard !readOnly, draft.kind != .back else { return }
        var pending: ActionService?
        var updated = draft
        switch service {
        case .unassigned:
            updated.bind(nil, longPress: longPress)
        case .standard:
            updated.longAction = nil
            updated.suppressDefaultLong = false
        case .previousPage:
            updated.bind(.previousPage, longPress: longPress)
            updated.suggest(title: "이전", symbol: "chevron.left")
        case .nextPage:
            updated.bind(.nextPage, longPress: longPress)
            updated.suggest(title: "다음", symbol: "chevron.right")
        case .ha, .discord, .obs, .folder, .local, .quota, .multi:
            pending = service
        }
        modeSwitch.open(pending, longPress: longPress)
        if updated != draft { draft = updated }
    }

    /// Whether saving the draft would leave a key that did something without any input.
    var removesSavedInputs: Bool {
        guard let entry = selectedEntry else { return false }
        return draft.inputChoice == .readOnly && TileDraft(entry: entry).inputChoice != .readOnly
    }

    /// Whether the draft is a former folder or page key that is no longer shown while locked.
    var hidesFormerNavigationKey: Bool {
        guard let entry = selectedEntry, entry.kind != .regular, entry.kind != .back else { return false }
        return draft.kind == .regular && !draft.visible
    }
}

// MARK: - Giving up inputs

/// A change of the input mode that waits for consent, because the key would lose what it does.
struct InputChange: Equatable {
    let choice: InputChoice
    /// Each gesture with the action it loses.
    let losses: [String]
    /// The key and input that were asked about.
    fileprivate let scope: ModeScope
    fileprivate let draft: TileDraft

    var title: String { "입력 방식을 ‘\(choice.title)’으로 바꿀까요?" }

    var message: String {
        let list = losses.map { "• \($0)" }.joined(separator: "\n")
        if choice == .readOnly { return "다음 입력을 제거합니다. 이름과 아이콘은 유지됩니다.\n\(list)" }
        return "새 동작을 고르면 다음 입력이 빠집니다. 그전까지는 유지됩니다.\n\(list)"
    }
}

extension EditorModel {
    /// Switches the input mode at once if no action is at stake. Otherwise changes nothing, and
    /// returns what the user has to confirm first.
    func requestInput(_ choice: InputChoice, with modeSwitch: inout InputModeSwitch,
                      showing tab: inout InspectorTab) -> InputChange? {
        guard !readOnly, draft.kind != .back, choice != modeSwitch.choice(for: draft) else { return nil }
        let losses = inputLosses(for: choice)
        guard losses.isEmpty else {
            return InputChange(choice: choice, losses: losses, scope: modeScope, draft: draft)
        }
        applyInput(choice, with: &modeSwitch, showing: &tab)
        return nil
    }

    /// Whether the key is still the one the user was asked about.
    func canConfirm(_ change: InputChange) -> Bool {
        !readOnly && change.scope == modeScope && change.draft == draft
    }

    /// Does nothing if the key changed since the question.
    func confirmInput(_ change: InputChange, with modeSwitch: inout InputModeSwitch, showing tab: inout InspectorTab) {
        guard canConfirm(change) else { return }
        applyInput(change.choice, with: &modeSwitch, showing: &tab)
    }

    /// All that is left to edit on a read-only key is its display.
    private func applyInput(_ choice: InputChoice, with modeSwitch: inout InputModeSwitch,
                            showing tab: inout InspectorTab) {
        chooseInput(choice, with: &modeSwitch)
        if choice == .readOnly { tab = .display }
    }

    /// What the draft does now and would not do anymore with `choice`, including built-in actions.
    /// Going back to the mode the draft still has loses nothing.
    func inputLosses(for choice: InputChoice) -> [String] {
        let current = draft
        guard current.kind != .back, choice != current.inputChoice else { return [] }
        var losses: [String] = []
        if let action = current.shownAction(longPress: false) {
            losses.append("\(current.isHoldKey ? "누르는 동안" : "짧게 누르기"): \(lossTitle(of: action))")
        } else if current.kind == .folder {
            losses.append("짧게 누르기: 새 폴더 열기") // Created when the key is saved.
        }
        if let action = current.shownAction(longPress: true) {
            losses.append("길게 누르기: \(lossTitle(of: action))")
        } else if current.kind == .regular, !current.isHoldKey, offersDefaultLong, !current.suppressDefaultLong {
            losses.append("길게 누르기: 기본 동작(\(defaultLongTitle(of: current)))")
        }
        return losses
    }

    /// Names the device, because the summary only names the service.
    private func lossTitle(of action: KeyAction) -> String {
        guard case .ha(let binding) = action else { return summary(of: action) }
        return "\(summary(of: action)) ‘\(binding.entityID)’"
    }

    private func defaultLongTitle(of draft: TileDraft) -> String {
        switch draft.obs {
        case .record?: return "녹화 종료"
        case .buffer?: return "리플레이 종료"
        default: return "에어컨 프리셋 폴더 열기"
        }
    }
}

// MARK: - Following the selected key

enum InspectorTab: Hashable { case display, input }

/// An unfinished input mode switch ends when any of these change.
struct ModeScope: Hashable {
    let page: UUID
    let index: Int
    let profile: Profile
    let isProtected: Bool
    /// Another key may take the selected slot without a new selection.
    let slotRevision: Int
}

struct TargetPickScope: Equatable, Sendable {
    let key: ModeScope
    let generation: Int
}

/// Observed as one value, so that selecting another key is never taken for an edit.
struct InputState: Equatable {
    let scope: ModeScope
    let choice: InputChoice
    let isUnfinished: Bool
    let isOccupied: Bool
}

extension EditorModel {
    var modeScope: ModeScope {
        ModeScope(page: page, index: selection, profile: profile, isProtected: isProtected, slotRevision: slotRevision)
    }

    func inputState(with modeSwitch: InputModeSwitch) -> InputState {
        InputState(scope: modeScope, choice: draft.inputChoice, isUnfinished: modeSwitch.isUnfinished(for: draft),
                   isOccupied: isSelectionOccupied)
    }

    /// A free slot nobody entered anything for.
    private var isUntouchedSlot: Bool { !readOnly && !isSelectionOccupied && !isDirty }

    /// Naming or styling a key before assigning its first action must not hide the two click editors.
    private var isNewWithoutAction: Bool {
        !readOnly && !isSelectionOccupied && draft.kind == .regular && draft.inputChoice == .readOnly
    }

    /// A new key starts with both clicks to choose from. Any other key starts with the mode it has.
    var openingSwitch: InputModeSwitch {
        var modeSwitch = InputModeSwitch()
        if isNewWithoutAction { modeSwitch.request(.press, for: draft) }
        return modeSwitch
    }

    /// Read-only and Back keys have no input to edit.
    var openingTab: InspectorTab {
        isUntouchedSlot || (draft.kind != .back && draft.inputChoice != .readOnly) ? .input : .display
    }

    /// Keeps the inspector in step with the selected key. `old` equals `new` when it just appeared.
    func followInput(from old: InputState, to new: InputState, with modeSwitch: inout InputModeSwitch,
                     showing tab: inout InspectorTab) {
        if old.scope != new.scope || (old.isOccupied && !new.isOccupied) {
            modeSwitch = openingSwitch
            // Undo, drops, reloads and conflicts leave the user where they were working.
            if old.scope.slotRevision == new.scope.slotRevision, old.scope.isProtected == new.scope.isProtected {
                tab = openingTab
            }
            return
        }
        modeSwitch.settle(from: old.choice, to: new.choice, isEdited: isDirty)
        let isUnfinished = modeSwitch.isUnfinished(for: draft)
        if old == new {
            // An unfinished choice outlives the window it was made in.
            if modeSwitch.requested == nil, !isUnfinished { modeSwitch = openingSwitch }
            tab = modeSwitch.requested != nil || isUnfinished ? .input : openingTab
        } else if !old.isOccupied, new.isOccupied, !isUnfinished {
            modeSwitch.reset() // A key added without any action is read only.
        } else if tab == .input, modeSwitch.requested == nil, isNewWithoutAction {
            modeSwitch = openingSwitch
        }
    }
}

import DeckCore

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
            // An empty tap in a climate folder shows the preset editor unless the user chose none.
            if !longPress { pending = .unassigned }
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

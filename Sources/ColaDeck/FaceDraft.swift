import DeckCore

/// How an unsaved key came to its title and icon. Only decides what a later edit may fill in,
/// so it never makes two drafts different.
struct FaceBasis: Equatable, Sendable {
    /// The saved key has no title, or the user cleared it. Picking an action must not name the key again.
    var keepsBlankTitle = false
    /// The icon given to a key without one while it shows dynamic information.
    var filledSymbol: String?
    /// The name a preset keeps while its key has no title.
    var presetName = ""

    static func == (_: FaceBasis, _: FaceBasis) -> Bool { true }
}

extension Tile {
    /// Names the key in lists and messages.
    var listName: String { firstCaption ?? "이름 없는 키" }
}

extension TileDraft {
    /// Makes the icon the user's own, even if it is the one the key had only borrowed.
    mutating func chooseIcon(_ icon: String, isNew: Bool) {
        symbol = icon
        faceBasis.filledSymbol = nil
        pickedDefaultIcon = isNew && icon == Self.blank.symbol
    }

    /// Whether the key has neither a caption nor an icon. The default icon of a new key does not count,
    /// so that a stray edit cannot add an empty key, unless it stands in for dynamic information.
    func lacksFace(isNew: Bool) -> Bool {
        guard trimmedTitle.isEmpty, trimmedSubtitle.isEmpty else { return false }
        return symbol.isEmpty || (isNew && !pickedDefaultIcon && symbol == Self.blank.symbol && displayInformation == nil)
    }

    /// Fills in a blank title, unless the user wants none.
    mutating func suggestTitle(_ newTitle: String) {
        guard trimmedTitle.isEmpty, !faceBasis.keepsBlankTitle else { return }
        title = String(newTitle.prefix(DeckSpec.maxTitleLength))
    }

    /// Completes an edit of `old`. Only the title of a saved key can be cleared for good: a new key is
    /// still being named, and a title that disappears together with a new action was only a suggestion.
    mutating func settleTitle(replacing old: TileDraft, isSaved: Bool) {
        let isCleared = !old.trimmedTitle.isEmpty && action == old.action && longAction == old.longAction
        faceBasis.keepsBlankTitle = isSaved && trimmedTitle.isEmpty
            && (old.faceBasis.keepsBlankTitle || isCleared)
    }

    /// The name to store in `preset`. Never blank, even if the key has no title.
    func presetName(for preset: ClimatePreset) -> String {
        guard trimmedTitle.isEmpty else { return title }
        return Tile(title: faceBasis.presetName, symbol: "", colorIndex: 0).firstCaption
            ?? Tile(title: preset.item.title, symbol: "", colorIndex: 0).firstCaption ?? "프리셋"
    }

    /// Dynamic information needs an icon to fall back on. A key without one gets it for that long only.
    /// Call after the display is settled.
    mutating func settleIcon() {
        if let fallback = fallbackSymbol {
            guard symbol.isEmpty || symbol == faceBasis.filledSymbol else { return }
            symbol = fallback
            faceBasis.filledSymbol = fallback
        } else if let filled = faceBasis.filledSymbol {
            if symbol == filled, !(trimmedTitle.isEmpty && trimmedSubtitle.isEmpty) { symbol = "" }
            faceBasis.filledSymbol = nil
        }
    }

    /// Nil for a static icon.
    private var fallbackSymbol: String? {
        display?.kind.readoutSymbol ?? effectiveService?.editorSymbol
    }
}

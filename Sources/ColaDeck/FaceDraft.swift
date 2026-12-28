import DeckCore

/// The title and icon that describe an action. The title is nil if its target has no known name.
struct FaceSuggestion: Equatable, Sendable {
    let title: String?
    let symbol: String

    init(title: String?, symbol: String) {
        let text = title.map { String($0.prefix(DeckSpec.maxTitleLength)) }
        self.title = text?.contains { !$0.isWhitespace } == true ? text : nil
        self.symbol = symbol
    }
}

/// How an unsaved key came to its title and icon. Only decides what a later edit may fill in,
/// so it never makes two drafts different.
struct FaceBasis: Equatable, Sendable {
    /// The key is on the board already. Its title and icon change only by hand.
    var isSaved = false
    /// The user typed, applied or cleared the title of a new key, so no action names it anymore.
    var ownsTitle = false
    /// The user picked the icon of a new key, or none.
    var ownsSymbol = false
    /// The icon given to a key without one while it shows dynamic information.
    var filledSymbol: String?
    /// The name a preset keeps while its key has no title.
    var presetName = ""

    static func == (_: FaceBasis, _: FaceBasis) -> Bool { true }

    func hasSameOwner(as other: FaceBasis) -> Bool {
        ownsTitle == other.ownsTitle && ownsSymbol == other.ownsSymbol
    }
}

extension Tile {
    /// Names the key in lists and messages.
    var listName: String { firstCaption ?? "이름 없는 키" }
}

extension TileDraft {
    /// Makes the icon the user's own, even if it is the one the key had only borrowed or was suggested.
    mutating func chooseIcon(_ icon: String, isNew: Bool) {
        appIcon = nil
        symbol = icon
        faceBasis.filledSymbol = nil
        faceBasis.ownsSymbol = isNew
        pickedDefaultIcon = isNew && icon == Self.blank.symbol
    }

    mutating func chooseAppIcon(_ icon: AppIcon, isNew: Bool) {
        chooseIcon("app.fill", isNew: isNew)
        appIcon = icon
        if isNew && trimmedTitle.isEmpty { faceBasis.ownsTitle = true }
    }

    /// Whether the key has neither a caption nor an icon. The default icon of a new key does not count,
    /// so that a stray edit cannot add an empty key, unless it stands in for dynamic information.
    func lacksFace(isNew: Bool) -> Bool {
        guard trimmedTitle.isEmpty, trimmedSubtitle.isEmpty else { return false }
        return symbol.isEmpty || (isNew && !pickedDefaultIcon && symbol == Self.blank.symbol && displayInformation == nil)
    }

    // MARK: Suggestions

    private var acceptsTitle: Bool { !faceBasis.isSaved && !faceBasis.ownsTitle }
    private var acceptsSymbol: Bool { appIcon == nil && !faceBasis.isSaved && !faceBasis.ownsSymbol }

    /// Fills in the blank title of a new key, unless the user wants none.
    mutating func suggestTitle(_ newTitle: String) {
        guard acceptsTitle, trimmedTitle.isEmpty else { return }
        title = String(newTitle.prefix(DeckSpec.maxTitleLength))
    }

    /// Fills in what a new key does not have yet. Everything else is the user's, and so is the lack of it.
    mutating func suggest(title newTitle: String, symbol newSymbol: String) {
        suggestTitle(newTitle)
        if acceptsSymbol, symbol == Self.blank.symbol { symbol = newSymbol }
    }

    /// Describes `action`, before it is bound. Also renews what was suggested for the action it replaces,
    /// where a long press counts only if there is no tap.
    mutating func suggest(_ new: FaceSuggestion, for action: KeyAction, replacing old: FaceSuggestion?,
                          longPress: Bool) {
        if let old, !longPress || shownAction(longPress: false) == nil, followsState(of: action) {
            renew(from: old, to: new)
        }
        suggest(title: new.title ?? "", symbol: new.symbol)
    }

    /// Replaces only what is still `old`, unless it also describes the `other` gesture.
    mutating func renew(from old: FaceSuggestion, to new: FaceSuggestion, besides other: FaceSuggestion? = nil) {
        if acceptsTitle, let next = new.title, title == old.title, title != other?.title { title = next }
        if acceptsSymbol, symbol == old.symbol, symbol != other?.symbol { symbol = new.symbol }
    }

    /// Whether an action helper may replace the title it suggested for the previous tap.
    func followsTap(_ action: KeyAction) -> Bool { acceptsTitle && followsState(of: action) }

    /// Completes an edit of `old`. An edit of nothing but the title or icon is the user's own choice,
    /// while a title or icon that arrives together with another input or display is a suggestion.
    mutating func settleFace(replacing old: TileDraft, isSaved: Bool) {
        faceBasis.isSaved = isSaved
        guard !isSaved else {
            faceBasis.ownsTitle = false
            faceBasis.ownsSymbol = false
            return
        }
        guard kind == old.kind, child == old.child, action == old.action, longAction == old.longAction,
              display == old.display, serviceDisplay == old.serviceDisplay else { return }
        if title != old.title {
            // An entirely empty draft goes away in storeDraft. A remaining icon or subtitle still owns its blank.
            faceBasis.ownsTitle = true
        }
        if symbol != old.symbol { faceBasis.ownsSymbol = symbol != Self.blank.symbol || pickedDefaultIcon }
    }

    // MARK: Fallbacks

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
        battery?.icon == true ? "battery.100" : display?.kind.readoutSymbol ?? effectiveService?.editorSymbol
    }
}

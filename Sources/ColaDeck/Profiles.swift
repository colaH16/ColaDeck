import DeckCore
import Foundation

/// The stable slot that stores a profile. It uses the raw values of the former device models, so existing
/// boards, backups and credentials stay where they are. It never tells which deck uses the profile.
typealias ProfileID = DeckGrid

/// A physical deck. `instance` tells several of one kind apart by a local token, never by a serial number.
struct DeckID: Hashable, Sendable {
    let kind: DeckGrid
    var instance: String?

    static let mk2 = DeckID(kind: .mk2)
    static let d200 = DeckID(kind: .d200)

    fileprivate var key: String { kind.rawValue + (instance.map { ":\($0)" } ?? "") }
}

/// Choices of this Mac about profiles. Not part of a board or a backup. Without `defaults`, nothing is kept.
struct ProfilePreferences {
    private static let selectedKey = "profile.selected"
    private static let maxNameLength = 32
    private let defaults: UserDefaults?

    init(_ defaults: UserDefaults?) { self.defaults = defaults }

    static var standard: ProfilePreferences { ProfilePreferences(.standard) }

    static func defaultName(_ id: ProfileID) -> String { id == .mk2 ? "프로필 1" : "프로필 2" }

    /// Nil if nothing usable is left.
    static func cleaned(_ name: String) -> String? {
        let line = name.components(separatedBy: .controlCharacters).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : String(line.prefix(maxNameLength))
    }

    func name(_ id: ProfileID) -> String {
        defaults?.string(forKey: "profile.name.\(id.rawValue)").flatMap(Self.cleaned) ?? Self.defaultName(id)
    }

    func setName(_ name: String, for id: ProfileID) {
        defaults?.set(name, forKey: "profile.name.\(id.rawValue)")
    }

    /// The last profile that was successfully selected in the editor.
    var selected: ProfileID? { defaults?.string(forKey: Self.selectedKey).flatMap(ProfileID.init) }

    func setSelected(_ id: ProfileID) { defaults?.set(id.rawValue, forKey: Self.selectedKey) }

    enum DeckChoice: Equatable {
        case profile(ProfileID)
        /// The user took every profile off the deck. Not the same as no choice at all.
        case unassigned
    }

    private static let deckPrefix = "profile.deck."
    private static let unassignedValue = "none"
    private static let managedKey = "profile.managed"

    /// Nil if nothing usable was ever kept for the deck.
    func choice(on deck: DeckID) -> DeckChoice? {
        guard let value = defaults?.string(forKey: Self.deckPrefix + deck.key) else { return nil }
        return value == Self.unassignedValue ? .unassigned : ProfileID(rawValue: value).map(DeckChoice.profile)
    }

    /// The active profile of a deck.
    func profile(on deck: DeckID) -> ProfileID? {
        guard case .profile(let id)? = choice(on: deck) else { return nil }
        return id
    }

    func setProfile(_ id: ProfileID, on deck: DeckID) {
        defaults?.set(id.rawValue, forKey: Self.deckPrefix + deck.key)
    }

    /// For all decks of the kind. An older choice of a single instance must not return with a later profile.
    func setUnassigned(_ kind: DeckGrid) {
        forgetInstances(of: [kind])
        defaults?.set(Self.unassignedValue, forKey: Self.deckPrefix + kind.rawValue)
    }

    /// The user assigned all decks at once. From then on, a deck keeps its profile even before that is saved.
    var isManaged: Bool { defaults?.bool(forKey: Self.managedKey) == true }

    func setManaged() { defaults?.set(true, forKey: Self.managedKey) }

    /// Removes the choices of single instances, so that they follow their kind. False if there were none.
    @discardableResult
    func forgetInstances(of kinds: [DeckGrid] = DeckGrid.allCases) -> Bool {
        guard let defaults else { return false }
        let prefixes = kinds.map { "\(Self.deckPrefix)\($0.rawValue):" }
        let keys = defaults.dictionaryRepresentation().keys.filter { key in prefixes.contains { key.hasPrefix($0) } }
        for key in keys { defaults.removeObject(forKey: key) }
        return !keys.isEmpty
    }
}

extension Board {
    /// What every deck runs, whichever slot stores the profile. Unlocked, all fifteen positions count, and a
    /// deck with fewer keys leaves out the last one. While locked, the saved board decides alone: the last key
    /// of a `.d200` slot was never reviewed for the lock screen, so no deck may show it there.
    func deckBoard(locked: Bool) -> Board {
        guard !locked, grid != .mk2 else { return self }
        return (try? forGrid(.mk2)) ?? self
    }
}

/// The screen of a deck that joins the navigation of its profile. With `shared`, it is always the screen of
/// the other deck. Otherwise it moves alone. Its keys only open pages and folders.
struct DeckFollower {
    private struct View: Equatable {
        let profile: ProfileID
        let session: ConsoleSession
        let place: DeviceScreen.Place?
        let entries: [Entry?]
    }

    private(set) var screen = DeviceScreen()
    /// Changes whenever a key may mean something else. A key counts only on a frame drawn for the current one,
    /// so two keys pressed on two decks at once cannot move the profile twice.
    private(set) var token = 0
    private var view: View?
    private var hold = HAKeys()
    private var holdToken: Int?

    /// Call before drawing, before reading `token` and before `input`. `session` is the current one, `board` is
    /// what decks run in it, and `shared` has to be in it, too. Another session starts at its first page.
    mutating func update(_ profile: ProfileID, board: Board, session: ConsoleSession = .unlocked,
                         shared: DeviceScreen? = nil) {
        // First pages of different profiles can have the same ID.
        if let view, view.profile != profile { reset() }
        if let shared, shared.session == session {
            screen = shared
        } else if screen.session != session {
            screen.transition(to: session, board: board)
        } else {
            screen.refresh(board)
        }
        let next = View(profile: profile, session: session, place: screen.place, entries: screen.entries)
        guard next != view else { return }
        view = next
        token &+= 1
    }

    mutating func move(to next: DeviceScreen) { screen = next }

    /// Starts over at the first page.
    mutating func reset() {
        screen = DeviceScreen()
        hold.cancel()
        holdToken = nil
    }

    /// Where the key leads, or nil. Changes nothing itself. A key with a long press decides on release.
    mutating func input(_ key: Int, down: Bool, held: Set<Int>, board: Board, now: TimeInterval) -> DeviceScreen? {
        var next = screen
        guard !down else {
            hold.cancel()
            holdToken = token
            if next.press([key], physical: held, board: board) { return next }
            _ = hold.input(down: [key], held: [key], physical: held, entries: screen.entries,
                           commonTiming: board.usesCommonTiming, settings: board.timing, generation: 0,
                           outputs: OBSKeys.Targets(), now: now)
            return nil
        }
        guard holdToken == token else {
            hold.cancel()
            return nil
        }
        let outcome = hold.input(down: [], held: held, physical: held, entries: screen.entries,
                                 commonTiming: board.usesCommonTiming, settings: board.timing, generation: 0,
                                 outputs: OBSKeys.Targets(), now: now)
        guard case .run(let press, let longPress) = outcome,
              next.open(press.key, longPress: longPress, board: board) else { return nil }
        return next
    }
}

import Combine
import DeckCore
import SwiftUI

/// The app retains all profiles even when no editor window is open. Selecting one only routes the window and
/// its settings. Which profile a deck uses is a separate choice.
@MainActor
final class EditorWorkspace: ObservableObject {
    let mk2: EditorModel
    let d200: EditorModel
    let mk2Session = EditorSession()
    let d200Session = EditorSession()
    /// The profile being edited. Only a placeholder while `needsChoice`.
    @Published private(set) var selected: ProfileID
    /// Several profiles are saved, but none was ever selected on this Mac. No editor may be shown until
    /// `select` succeeds.
    @Published private(set) var needsChoice: Bool
    /// When the profiles were last saved, only for the first choice.
    let savedDates: [ProfileID: Date]
    /// Everything saved on this Mac, even if it is damaged, and what the user has opened since the launch.
    @Published private(set) var profiles: [ProfileID]
    private struct Decks: Equatable {
        /// Has both kinds after the launch. An unassigned deck keeps its last profile here as the fallback.
        var profiles: [DeckID: ProfileID] = [:]
        var unassigned: Set<DeckGrid> = []
    }

    /// Always replaced as a whole, so that nobody sees a part of a change.
    @Published private var decks = Decks()
    /// The decks last reported to `showGeometry`.
    private var connected: [DeckID] = []
    /// Called after another profile became active on a deck, or a deck was left without one.
    var onActivation: (() -> Void)?
    private let preferences: ProfilePreferences
    /// An editor was on screen since the launch.
    private var wasShown = false
    private var changes: Set<AnyCancellable> = []

    init(root: URL, preferences: ProfilePreferences = ProfilePreferences(nil),
         confirmPageExposure: @escaping ([String]) -> Bool = { _ in false }) {
        self.preferences = preferences
        let stores = [ProfileID.mk2: BoardStore(url: root.appending(path: "board.json")),
                      .d200: BoardStore(url: root.appending(path: "D200/board.json"), grid: .d200)]
        // Before anything is loaded. The initial board in memory is no saved profile.
        let saved = ProfileID.allCases.filter { stores[$0]?.hasStoredFile == true }
        func usable(_ id: ProfileID?) -> ProfileID? { id.flatMap { saved.contains($0) ? $0 : nil } }
        let remembered = usable(preferences.selected)
        let first = remembered ?? saved.first ?? .mk2
        let isOpen = remembered == nil && saved.count > 1
        selected = first
        needsChoice = isOpen
        profiles = saved.isEmpty ? [first] : saved
        // Also before loading, which can convert an older file and so change its date.
        let files = [ProfileID.mk2: ["board.json", "layout.json"], .d200: ["D200/board.json"]]
        savedDates = !isOpen ? [:] : files.compactMapValues { names in
            ProfileSummary.modificationDate(of: names.map { root.appending(path: $0) })
        }
        mk2 = EditorModel(store: stores[.mk2]!, confirmPageExposure: confirmPageExposure)
        d200 = EditorModel(store: stores[.d200]!, confirmPageExposure: confirmPageExposure)
        // Two saved profiles stay with the deck each was made for. A single one is used everywhere.
        var launched = Decks()
        for deck in [DeckID.mk2, .d200] {
            let choice = preferences.choice(on: deck)
            guard choice != .unassigned else {
                launched.unassigned.insert(deck.kind)
                launched.profiles[deck] = usable(deck.kind) ?? first
                continue
            }
            let kept = preferences.profile(on: deck)
            let active = (preferences.isManaged ? kept : usable(kept)) ?? usable(deck.kind) ?? first
            launched.profiles[deck] = active
            // An assigned profile that was never saved still exists.
            reveal(active)
            // Kept from now on, so that a second profile saved later does not take over a deck by itself.
            // Nothing is kept before the first choice.
            if !saved.isEmpty, !isOpen { preferences.setProfile(active, on: deck) }
        }
        decks = launched
        showGeometry(of: [])
        mk2.linkClipboard(with: d200)
        for model in models {
            model.profileName = preferences.name(model.grid)
            // A recovery can also save a profile that was not there before.
            model.$layout.dropFirst().sink { [weak self, weak model] _ in
                guard let self, let model, model.store.hasStoredFile else { return }
                reveal(model.grid)
                keepDecks()
                // The first save of a new profile.
                if model.diagnostic == nil { rememberShown(model.grid) }
            }
            .store(in: &changes)
            // Published before the new value is stored, but after the board that was read again.
            model.$diagnostic.dropFirst().sink { [weak self, weak model] failure in
                guard failure == nil, let self, let model else { return }
                rememberShown(model.grid)
            }
            .store(in: &changes)
        }
    }

    /// Nothing was kept at a launch without a saved profile. From the first save on, a second profile saved in
    /// the same session must not take over a deck at the next launch either.
    private func keepDecks() {
        guard !needsChoice else { return }
        for deck in [DeckID.mk2, .d200] where preferences.choice(on: deck) == nil {
            if let active = assignment(on: deck) { preferences.setProfile(active, on: deck) }
        }
    }

    /// Call when an editor appears. A profile that opened without a question stays the selected one, even if
    /// another is saved later.
    func editorDidAppear() {
        guard !needsChoice else { return }
        wasShown = true
        if current.diagnostic == nil { rememberShown(selected) }
    }

    /// Only for the profile on screen, and only once it is saved. The initial board does not count.
    private func rememberShown(_ id: ProfileID) {
        guard wasShown, !needsChoice, id == selected, preferences.selected != id,
              model(id).store.hasStoredFile else { return }
        preferences.setSelected(id)
    }

    var models: [EditorModel] { [mk2, d200] }
    var current: EditorModel { model(selected) }
    var session: EditorSession { session(for: selected) }

    func model(_ id: ProfileID) -> EditorModel { id == .mk2 ? mk2 : d200 }
    func session(for id: ProfileID) -> EditorSession { id == .mk2 ? mk2Session : d200Session }

    /// Returns false, with everything as it was, while an open sheet or unfinished typing needs the editor.
    /// A damaged board never keeps the other one from being shown. Also answers the first choice.
    @discardableResult
    func select(_ id: ProfileID) -> Bool {
        guard needsChoice || selected != id else { return true }
        guard session.sheet(for: current) == nil else { return false }
        switch current.navigationInput() {
        case .composing, .recording: return false
        case .text: guard current.finishTextInput() else { return false }
        case .idle: break
        }
        // An undo still checking its targets must not be applied, or ask, behind the other editor.
        current.cancelHistory()
        current.retireEditorInteractions()
        reveal(id)
        selected = id
        needsChoice = false
        preferences.setSelected(id)
        return true
    }

    private func reveal(_ id: ProfileID) {
        guard !profiles.contains(id) else { return }
        profiles = ProfileID.allCases.filter { $0 == id || profiles.contains($0) }
    }

    /// False if the name is empty or belongs to another profile.
    @discardableResult
    func rename(_ id: ProfileID, to name: String) -> Bool {
        guard let name = ProfilePreferences.cleaned(name),
              !models.contains(where: { $0.grid != id && $0.profileName == name }) else { return false }
        model(id).profileName = name
        preferences.setName(name, for: id)
        return true
    }

    // MARK: Decks

    /// The profile that a deck may run, or nil if the user took every profile off its kind.
    func assignment(on deck: DeckID) -> ProfileID? {
        decks.unassigned.contains(deck.kind) ? nil : profile(on: deck)
    }

    /// The kinds of decks that use the profile, connected or not.
    func assignedKinds(to id: ProfileID) -> [DeckGrid] {
        DeckGrid.allCases.filter { assignment(on: DeckID(kind: $0)) == id }
    }

    /// The active profile of a deck. An unknown instance uses that of its kind. An unassigned deck still has a
    /// fallback here, so ask `assignment` before anything runs.
    func profile(on deck: DeckID) -> ProfileID {
        if deck.instance != nil, !decks.unassigned.contains(deck.kind) {
            if let active = decks.profiles[deck] { return active }
            // Instances are not known at launch, so their choice is looked up here.
            if let kept = preferences.profile(on: deck), profiles.contains(kept) { return kept }
        }
        return decks.profiles[DeckID(kind: deck.kind)] ?? selected
    }

    func model(on deck: DeckID) -> EditorModel { model(profile(on: deck)) }

    private func canActivate(_ id: ProfileID) -> Bool { !model(id).isProtected && model(id).diagnostic == nil }

    /// Shows the profile on these decks from now on, connected or not. Never connects one.
    @discardableResult
    func activate(_ id: ProfileID, on targets: [DeckID]) -> Bool {
        guard canActivate(id) else { return false }
        // An instance cannot be in use while its kind is not, so that gets the profile instead.
        let changed = targets.map { decks.unassigned.contains($0.kind) ? DeckID(kind: $0.kind) : $0 }
            .filter { assignment(on: $0) != id }
        guard !changed.isEmpty else { return true }
        var next = decks
        for deck in changed {
            next.profiles[deck] = id
            next.unassigned.remove(deck.kind)
            preferences.setProfile(id, on: deck)
        }
        replaceDecks(with: next)
        onActivation?()
        return true
    }

    @discardableResult
    func activate(_ id: ProfileID, on deck: DeckID) -> Bool { activate(id, on: [deck]) }

    /// Applies the names of all visible profiles and the profiles of all decks at once. A kind that is missing
    /// in `assignments` is left without a profile, and all decks of a kind share one. Never connects a deck,
    /// writes a board or touches unsaved input.
    ///
    /// Returns false, with everything as it was, if `names` is not about exactly the visible profiles, a name
    /// is empty or used twice, or a deck would newly get a profile that is unknown or has no usable board.
    @discardableResult
    func applyManagement(names: [ProfileID: String], assignments: [DeckID: ProfileID]) -> Bool {
        let cleaned = names.compactMapValues(ProfilePreferences.cleaned)
        guard Set(names.keys) == Set(profiles), cleaned.count == names.count else { return false }
        // Like `rename`, also compares with a profile that is not visible yet.
        guard Set(models.map { cleaned[$0.grid] ?? $0.profileName }).count == models.count else { return false }
        guard assignments.allSatisfy({ deck, id in
            deck.instance == nil && profiles.contains(id) && (assignment(on: deck) == id || canActivate(id))
        }) else { return false }

        let hadInstances = preferences.forgetInstances()
        var next = Decks()
        for deck in [DeckID.mk2, .d200] {
            next.profiles[deck] = assignments[deck] ?? profile(on: deck)
            if let id = assignments[deck] {
                preferences.setProfile(id, on: deck)
            } else {
                next.unassigned.insert(deck.kind)
                preferences.setUnassigned(deck.kind)
            }
        }
        preferences.setManaged()
        for (id, name) in cleaned where model(id).profileName != name {
            model(id).profileName = name
            preferences.setName(name, for: id)
        }
        guard next != decks || hadInstances else { return true }
        replaceDecks(with: next)
        onActivation?()
        return true
    }

    private func replaceDecks(with next: Decks) {
        let before = models.map { assignedKinds(to: $0.grid) }
        decks = next
        for (model, kinds) in zip(models, before) {
            // Without a single answer, a changed profile looks as it will after a restart.
            let fallback = assignedKinds(to: model.grid) == kinds ? model.geometry : model.grid
            arrange(model, as: deckGeometry(of: model.grid) ?? fallback)
        }
    }

    /// Draws each profile like the connected decks that use it. The one with all fifteen keys wins. While none
    /// is connected, the only kind it is assigned to decides, and otherwise it keeps its last look.
    func showGeometry(of connected: [DeckID]) {
        self.connected = connected
        for model in models { arrange(model, as: deckGeometry(of: model.grid) ?? model.geometry) }
    }

    private func deckGeometry(of id: ProfileID) -> DeckGrid? {
        let active = connected.filter { assignment(on: $0) == id }.map(\.kind)
        if let first = active.first { return active.contains(.mk2) ? .mk2 : first }
        let assigned = assignedKinds(to: id)
        return assigned.count == 1 ? assigned.first : nil
    }

    private func arrange(_ model: EditorModel, as kind: DeckGrid) {
        if model.geometry != kind { model.geometry = kind }
    }
}

extension EditorModel {
    func isStorage(_ index: Int) -> Bool { displayGrid == .d200 && index == displayGrid.keyCount }

    /// Whether the slot that stores this profile leaves the key out while locked. Unlike `isStorage`, this does
    /// not depend on the deck that the profile is drawn as.
    func isNeverLocked(_ index: Int) -> Bool { grid.position(of: index) == nil }

    /// On every page and folder, even while it is empty. The lock screen has no storage.
    var showsStorage: Bool { displayGrid == .d200 && !preview }
}

extension DeckGrid {
    func editorWidth(of index: Int, side: CGFloat, gap: CGFloat) -> CGFloat {
        let span = CGFloat(position(of: index)?.span ?? 1)
        return side * span + gap * (span - 1)
    }
}

struct EditorWindow: View {
    @ObservedObject var workspace: EditorWorkspace
    let device: DeckController

    var body: some View {
        if workspace.needsChoice {
            // Without an editor there are no settings either, so nothing can be edited or restored.
            FirstProfileChoice(workspace: workspace)
        } else {
            Editor(model: workspace.current, device: device, session: workspace.session)
                .environment(\.multiTester, device.multiTest)
                .onAppear { workspace.editorDidAppear() }
                // Never reuse a field, responder or pending sheet for another profile's first page.
                .id(workspace.selected)
        }
    }
}

// MARK: - Choosing a profile

/// Chooses the profile to edit. Names and the decks that use a profile are managed in a window of their own.
struct ProfileMenu: View {
    @ObservedObject var workspace: EditorWorkspace
    @ObservedObject var model: EditorModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Menu {
            ForEach(workspace.profiles, id: \.self) { id in
                Toggle(workspace.model(id).profileName, isOn: Binding(get: { workspace.selected == id }, set: { _ in
                    select(id)
                }))
            }
            Divider()
            if let hidden = ProfileID.allCases.first(where: { !workspace.profiles.contains($0) }) {
                Button("프로필 추가") { select(hidden) }
            }
            Button("프로필 관리…") { ProfileManagementWindow.open(with: openWindow) }
        } label: {
            Label(model.profileName, systemImage: "square.stack.3d.up")
        }
        .frame(width: 140)
        .help("\(model.profileName) · \(usage)\n편집할 프로필을 고릅니다. 이름과 사용할 기기는 ‘프로필 관리’에서 바꿉니다.")
        .accessibilityLabel("프로필")
        .accessibilityValue("\(model.profileName), \(usage)")
        .accessibilityIdentifier("editor.profile")
    }

    private var usage: String {
        let decks = ProfileManagementDraft.decks.filter { workspace.assignment(on: $0) == model.grid }
        if decks.count == ProfileManagementDraft.decks.count { return "모든 기기에서 사용" }
        return decks.first.map { "\($0.kind.managedTitle)에서 사용" } ?? "사용하는 기기 없음"
    }

    private func select(_ id: ProfileID) {
        guard !workspace.select(id) else { return }
        GridVoice.refuse("입력 중인 내용이나 열린 확인을 마친 뒤 프로필을 바꾸세요.")
    }
}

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
    @Published private var decks: [DeckID: ProfileID] = [:]
    /// Called after another profile became active on a deck.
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
        for deck in [DeckID.mk2, .d200] {
            let active = usable(preferences.profile(on: deck)) ?? usable(deck.kind) ?? first
            decks[deck] = active
            // Kept from now on, so that a second profile saved later does not take over a deck by itself.
            // Nothing is kept before the first choice.
            if !saved.isEmpty, !isOpen { preferences.setProfile(active, on: deck) }
        }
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
        for deck in [DeckID.mk2, .d200] where preferences.profile(on: deck) == nil {
            preferences.setProfile(profile(on: deck), on: deck)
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

    /// The active profile of a deck. An unknown instance uses that of its kind.
    func profile(on deck: DeckID) -> ProfileID {
        if let active = decks[deck] { return active }
        // Instances are not known at launch, so their choice is looked up here.
        if deck.instance != nil, let kept = preferences.profile(on: deck), profiles.contains(kept) { return kept }
        return decks[DeckID(kind: deck.kind)] ?? selected
    }

    func model(on deck: DeckID) -> EditorModel { model(profile(on: deck)) }

    /// Shows the profile on these decks from now on, connected or not. Never connects one.
    @discardableResult
    func activate(_ id: ProfileID, on targets: [DeckID]) -> Bool {
        guard !model(id).isProtected, model(id).diagnostic == nil else { return false }
        let changed = targets.filter { profile(on: $0) != id }
        for deck in changed {
            decks[deck] = id
            preferences.setProfile(id, on: deck)
        }
        if !changed.isEmpty { onActivation?() }
        return true
    }

    @discardableResult
    func activate(_ id: ProfileID, on deck: DeckID) -> Bool { activate(id, on: [deck]) }

    /// Draws each profile like the connected decks that use it. The one with all fifteen keys wins, and a
    /// profile keeps its last look once no deck is left.
    func showGeometry(of connected: [DeckID]) {
        for model in models {
            let kinds = connected.filter { profile(on: $0) == model.grid }.map(\.kind)
            guard let kind = kinds.contains(.mk2) ? DeckGrid.mk2 : kinds.first else { continue }
            if model.geometry != kind { model.geometry = kind }
        }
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

/// Chooses the profile to edit and the decks that use it. Neither depends on what is connected.
struct ProfileMenu: View {
    @ObservedObject var workspace: EditorWorkspace
    @ObservedObject var model: EditorModel
    @State private var renaming = false
    @State private var name = ""

    var body: some View {
        Menu {
            ForEach(workspace.profiles, id: \.self) { id in
                Toggle(workspace.model(id).profileName, isOn: Binding(get: { workspace.selected == id }, set: { _ in
                    select(id)
                }))
            }
            Divider()
            Button("이 프로필을 모든 기기에서 사용") { activate([.mk2, .d200]) }
                .disabled(model.isProtected || (isActive(on: .mk2) && isActive(on: .d200)))
            Menu("기기마다 따로 지정") {
                use("Stream Deck에서 사용", on: .mk2)
                use("D200에서 사용", on: .d200)
            }
            Divider()
            Button("프로필 이름 바꾸기…") {
                name = model.profileName
                renaming = true
            }
            if let hidden = ProfileID.allCases.first(where: { !workspace.profiles.contains($0) }) {
                Button("프로필 추가") { select(hidden) }
            }
        } label: {
            Label(model.profileName, systemImage: "square.stack.3d.up")
        }
        .frame(width: 140)
        .help("\(model.profileName) · \(usage)\n편집할 프로필과 그 프로필을 쓸 기기를 고릅니다. 고르는 것만으로는 기기에 연결하지 않습니다.")
        .accessibilityLabel("프로필")
        .accessibilityValue("\(model.profileName), \(usage)")
        .accessibilityIdentifier("editor.profile")
        .alert("프로필 이름", isPresented: $renaming) {
            TextField("이름", text: $name)
            Button("저장") {
                if !workspace.rename(model.grid, to: name) {
                    GridVoice.refuse("이름이 비어 있거나 다른 프로필과 같아 바꾸지 않았습니다.")
                }
            }
            Button("취소", role: .cancel) {}
        }
    }

    private var usage: String {
        let decks = [(DeckID.mk2, "Stream Deck"), (.d200, "D200")].filter { isActive(on: $0.0) }.map(\.1)
        if decks.count == 2 { return "모든 기기에서 사용" }
        return decks.first.map { "\($0)에서 사용" } ?? "사용하는 기기 없음"
    }

    private func isActive(on deck: DeckID) -> Bool { workspace.profile(on: deck) == model.grid }

    /// Only switches on. Another profile takes its place there in the same way.
    private func use(_ title: String, on deck: DeckID) -> some View {
        Toggle(title, isOn: Binding(get: { isActive(on: deck) }, set: { if $0 { activate([deck]) } }))
            .disabled(model.isProtected || isActive(on: deck))
    }

    private func select(_ id: ProfileID) {
        guard !workspace.select(id) else { return }
        GridVoice.refuse("입력 중인 내용이나 열린 확인을 마친 뒤 프로필을 바꾸세요.")
    }

    private func activate(_ decks: [DeckID]) {
        if !workspace.activate(model.grid, on: decks) {
            GridVoice.refuse("이 프로필의 배치를 먼저 불러오세요.")
        }
    }
}

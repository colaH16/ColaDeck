import SwiftUI
import DeckCore

// MARK: - Model types

/// `action`, `ha`, `discord`, `obs` and `preset` describe the tap; `longAction` is separate.
struct TileDraft: Equatable, Sendable {
    /// Optional. Blank text is stored as none.
    var title: String
    /// The optional second caption. Blank text is stored as none.
    var subtitle: String = ""
    /// Empty for a key that shows only its captions.
    var symbol: String
    var colorIndex: Int
    var appIcon: AppIcon?
    var appBackground: AppBackground?
    var battery: BatteryRule?

    var kind: KeyKind = .regular
    var visible = false
    /// The folder opened by a `.folder` key. Nil keeps the saved folder, or creates one.
    var child: UUID?
    var action: KeyAction?
    var longAction: KeyAction?
    var suppressDefaultLong = false
    /// Whether holding too long cancels this key. Nil follows the common setting.
    var cancelOverride: Bool?
    /// Shows a Home Assistant value on the key. Nil shows only the static icon.
    /// An empty entity ID means that the source is not chosen yet, which cannot be saved.
    var display: KeyDisplay? = nil
    /// The Discord or OBS state, or the AI usage, to show. Nil follows the action, and `.fixed` never shows one.
    /// Always nil together with `display`.
    var serviceDisplay: ServiceDisplay? = nil
    /// Shows the chosen state while locked. Independent of any permission to control.
    var serviceLocked = false
    /// Shows the own state of the tap's Home Assistant entity while locked. No permission to control it.
    var homeStatusLocked = false
    /// The same for the long press.
    var longHomeStatusLocked = false
    /// Captions the key with its ordinary status, unless there is a second caption.
    var showStatus = true
    var serviceBasis = ServiceBasis()
    var faceBasis = FaceBasis()
    var pickedDefaultIcon = false
    var ha: HABinding? {
        get { if case .ha(let binding) = action { binding } else { nil } }
        set { if newValue != nil || ha != nil { action = newValue.map(KeyAction.ha) } }
    }
    var discord: DiscordBinding? {
        get { if case .discord(let binding) = action { binding } else { nil } }
        set { if newValue != nil || discord != nil { action = newValue.map(KeyAction.discord) } }
    }
    var preset: ClimatePreset? {
        get { if case .preset(let preset) = action { preset } else { nil } }
        set { if newValue != nil || preset != nil { action = newValue.map(KeyAction.preset) } }
    }
    var obs: OBSAction? {
        if case .obs(let value) = action { value } else { nil }
    }

    static let blank = TileDraft(title: "", symbol: "star.fill", colorIndex: 0)

    init(title: String, symbol: String, colorIndex: Int) {
        self.title = title
        self.symbol = symbol
        self.colorIndex = colorIndex
    }

    init(entry: Entry) {
        let tile = entry.tile
        self.init(title: tile.title, symbol: tile.symbol, colorIndex: tile.colorIndex)
        appIcon = tile.appIcon
        appBackground = entry.appBackground
        battery = entry.battery
        kind = entry.kind
        visible = entry.visible
        child = entry.child
        action = entry.action
        longAction = entry.longAction
        suppressDefaultLong = entry.suppressDefaultLong
        // Older saves may have left a setting behind after the long press was removed.
        cancelOverride = entry.hasLongPress ? entry.cancelOverride : nil
        display = entry.display
        subtitle = tile.subtitle ?? ""
        serviceDisplay = entry.serviceDisplay
        serviceLocked = entry.serviceLocked == true
        homeStatusLocked = entry.homeStatusLocked
        longHomeStatusLocked = entry.longHomeStatusLocked
        showStatus = entry.showStatus ?? true
        faceBasis.isSaved = true
        faceBasis.presetName = preset?.item.title ?? ""
    }

    var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedSubtitle: String {
        subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the draft could be stored. A new key also needs more than its default icon; see `lacksFace`.
    var isValid: Bool {
        guard !lacksFace(isNew: false) else { return false }
        guard trimmedTitle.utf8.count <= Tile.maxTitleBytes,
              trimmedTitle.count <= DeckSpec.maxTitleLength else { return false }
        guard trimmedSubtitle.utf8.count <= Tile.maxTitleBytes,
              trimmedSubtitle.count <= DeckSpec.maxTitleLength else { return false }
        guard colorIndex >= 0, colorIndex < DeckSpec.colorCount else { return false }
        guard hasValidLocalActions else { return false }
        guard battery?.isValid(service: serviceDisplay, hasDisplay: display != nil,
                               hasAppBackground: appBackground != nil) ?? true else { return false }
        guard display?.isReadyToSave ?? true else { return false }
        return symbol.count <= DeckSpec.maxSymbolLength
    }

    /// The key to store. A preset always carries the visibility of its key, and the title if there is one.
    /// `EditorModel.apply` preserves the saved key's unresolved import issue and repair draft together.
    fileprivate var entry: Entry {
        var tile = Tile(title: trimmedTitle, symbol: symbol, colorIndex: colorIndex)
        tile.appIcon = appIcon
        tile.subtitle = trimmedSubtitle.isEmpty ? nil : trimmedSubtitle
        var entry = Entry(tile: tile, kind: kind, visible: visible)
        entry.appBackground = appBackground
        entry.battery = battery
        entry.display = display
        if display == nil {
            entry.serviceDisplay = serviceDisplay
            entry.serviceLocked = serviceLocked ? true : nil
        }
        // Keys without a chosen state stay as they were stored before there was a choice.
        entry.showStatus = showStatus && entry.serviceDisplay == nil ? nil : showStatus
        switch kind {
        case .regular:
            entry.action = action
            entry.longAction = longAction
            entry.suppressDefaultLong = suppressDefaultLong
            entry.cancelOverride = cancelOverride
            if var preset {
                preset.item.title = tile.title.isEmpty ? presetName(for: preset) : tile.title
                preset.item.visible = visible
                entry.action = .preset(preset)
            }
            entry.homeStatusLocked = homeStatusLocked && visible && entry.action?.isHome == true
            entry.longHomeStatusLocked = longHomeStatusLocked && visible && entry.longAction?.isHome == true
        case .folder:
            entry.child = child
        case .next, .previous, .back:
            break
        }
        return entry
    }
}

private extension Entry {
    var hasLongPress: Bool { longAction != nil || integratedOBS != nil }
}

private extension KeyAction {
    /// Whether the action is about a Home Assistant entity with a state of its own.
    var isHome: Bool {
        switch self {
        case .ha, .preset: true
        default: false
        }
    }
}

struct EditorStatus: Equatable, Sendable {
    enum Kind: Sendable {
        case info, success, warning, failure
    }

    var kind: Kind
    var text: String
}

enum DeckSpec {
    static let grid = DeckGrid.mk2
    static let columns = grid.columns
    static let rows = grid.rows
    static let slotCount = grid.keyCount
    static let colorCount = 6
    static let maxTitleLength = 16
    static let maxSymbolLength = 64
}

// MARK: - Model

@MainActor
final class EditorModel: ObservableObject {
    private typealias SlotKey = EditorSlot

    /// One step from a panel into a folder.
    private struct Step {
        enum Origin: Equatable {
            case key(longPress: Bool)
            /// Opened from the folder manager, which is only possible while editing.
            case manager
        }

        var page: UUID
        /// The key that was followed, or the selection to restore for `.manager`.
        var index: Int
        var origin: Origin
    }

    private struct KeySave {
        var slot: SlotKey
        var draft: TileDraft
    }

    /// Saves of one or all keys that wait for the user to accept the new timing.
    private struct PendingSave {
        var saves: [KeySave]
        var board: Board
    }

    /// One key of a save, between the boards without and with it.
    private struct StagedSave {
        var slot: SlotKey
        var before: Board
        var after: Board
    }

    private struct StageFailure: Error {
        var slot: SlotKey
        var cause: any Error
    }

    /// An undo or redo that waits for consent, and the state it was asked for.
    private struct PendingHistory {
        var isUndo: Bool
        var serial: Int
        var targets: [String] = []
        var board: Board
        var drafts: [SlotKey: TileDraft]
    }

    /// What a saved edit does to the unsaved input of the keys it is about.
    private enum InputEffect {
        case none
        /// The key has no input, but its earlier input no longer fits it.
        case replaces(SlotKey)
        /// The same for all `changed` keys. The given one is shown after undo and redo.
        case permits(SlotKey?, changed: [SlotKey])
        case discards(SlotKey)
        case exchanges(SlotKey, SlotKey)
    }

    /// The selected draft from before read only emptied it.
    private struct RemovedInputs {
        let draft: TileDraft
        /// False once visibility or display changed, so that no permission returns unasked.
        var keepsPermissions = true
    }

    /// Unsaved input set aside when a save found the file unusable, and the board it belongs to.
    private struct PreservedInput {
        let board: Board
        let drafts: [SlotKey: TileDraft]
    }

    private enum ReadResult {
        case loaded(Board)
        case failed(BoardDiagnostic)
    }

    /// Set while no valid board is loaded. Nothing may run or be saved until it clears.
    @Published private(set) var diagnostic: BoardDiagnostic?
    @Published private(set) var layout: Board { didSet { cachedDeckLayout = nil } }
    private var cachedDeckLayout: Board?
    /// The saved board as unlocked decks run it.
    var deckLayout: Board {
        if let cachedDeckLayout { return cachedDeckLayout }
        let board = layout.deckBoard(locked: false)
        cachedDeckLayout = board
        return board
    }
    /// A label only. `grid` identifies the profile.
    @Published var profileName: String
    /// How the keys are arranged. Follows the decks in use and changes nothing that is saved.
    @Published var geometry: DeckGrid
    /// The locked preview keeps the arrangement that the lock settings were made for, so it hides no key.
    var displayGrid: DeckGrid { preview ? grid : geometry }
    @Published private(set) var profile: Profile = .normal
    @Published private(set) var page: UUID
    @Published private(set) var selection: Int = 0
    @Published private(set) var status: EditorStatus
    @Published private(set) var isProtected: Bool
    /// Changes when a drop or reload may put another key into the slot that stays selected.
    @Published private(set) var slotRevision = 0

    /// Retire outstanding Finder and panel selections across a session break, even if the
    /// same key is still selected on return. Keep the draft and undo history intact.
    @Published private var pickGeneration = 0
    func invalidateTargetPicks() {
        pickGeneration &+= 1
        clipboard = nil
        dismissPaste()
    }
    var pickScope: TargetPickScope { TargetPickScope(key: modeScope, generation: pickGeneration) }

    /// Set when saving needs consent to common timing. Nothing is saved until it is confirmed.
    @Published var timingComparison: String?

    /// A wider lock grant or an unavailable restore target requires confirmation.
    @Published var historyWarning: String?
    @Published private(set) var historyTargetCheck: Task<Void, Never>?
    var historyHasTargetWarnings: Bool { pendingHistory?.targets.isEmpty == false }

    /// Unsaved input is kept per slot, so changing the selection never discards it.
    /// A shared folder has the same drafts, whichever key opened it.
    @Published private var drafts: [SlotKey: TileDraft] = [:]

    private weak var clipboardPeer: EditorModel?
    @Published private var localClip: EditorClip?
    @Published private var foreignClip: ForeignKeyClip?
    var hasForeignClip: Bool { foreignClip != nil }
    var clipboard: EditorClip? {
        get { foreignClip?.clip ?? localClip }
        set {
            dismissPaste()
            foreignClip = nil
            localClip = newValue
            guard let peer = clipboardPeer else { return }
            peer.dismissPaste()
            peer.localClip = nil
            if case .key(_, _, false)? = newValue, let newValue {
                peer.foreignClip = ForeignKeyClip(clip: newValue, source: layout)
            } else {
                peer.foreignClip = nil
            }
        }
    }

    func linkClipboard(with peer: EditorModel) {
        guard grid != peer.grid, clipboardPeer !== peer else { return }
        clipboard = nil
        peer.clipboard = nil
        clipboardPeer = peer
        peer.clipboardPeer = self
    }

    /// AC-070. Switching editors ends outstanding UI interactions, retaining input and the copy.
    func retireEditorInteractions() {
        dragNonce = UUID().uuidString
        pickGeneration &+= 1
        dismissPaste()
        cancelNavigation()
        trackingMenus.removeAllObjects()
    }

    @Published private(set) var pasteQuestion: String?
    private var pendingPaste: KeyPaste?
    private let clipboardSession: () -> ConsoleSession

    /// Only set while blocked. Kept in memory and apart from the empty board; only its count is shown.
    @Published private var preservedInput: PreservedInput?

    /// Rotated on every committed edit, navigation and profile change to invalidate drags in flight.
    @Published private(set) var dragNonce: String = UUID().uuidString

    /// The route from a root page to `page`, which itself is not included.
    @Published private var path: [Step] = []

    @Published private var history = EditorHistory()
    /// The selected key while an input is opened but not chosen yet. Ends with the selection.
    @Published private var incompleteSlot: SlotKey?
    var hasIncompleteInput: Bool { incompleteSlot != nil }

    private struct EntityKey: Hashable {
        var server: UUID
        var id: String
    }

    /// Names of Home Assistant entities the editor has shown. Kept in memory only, to suggest titles.
    @Published private var entityTitles: [EntityKey: String] = [:]

    private var pendingHistory: PendingHistory?
    private var pendingSave: PendingSave?
    /// Dropped with every commit, revert, selection, navigation and profile change.
    private var removedInputs: RemovedInputs?
    var onStored: ((Board) -> Void)?
    /// Called synchronously once a protected board is usable again, before it can be edited.
    var onRecovered: (() -> Void)?
    /// Whether the editor and the device follow each other to pages and folders. The controller keeps it.
    @Published var navigationLinked = true {
        didSet { if oldValue && !navigationLinked { cancelNavigation() } }
    }
    /// Called after the user moved to a page or folder while linked and editing.
    var onBrowse: ((DeviceScreen.Place) -> Void)?
    var isEditingNavigationTarget: () -> Bool = { false }
    var isChoosingAction: () -> Bool = { false }
    var navigationInput: () -> NavigationInput = { .idle }
    var finishTextInput: () -> Bool = { false }

    enum NavigationPause: String {
        case composition = "글자 조합 중"
        case text = "입력 확인 중"
        case recording = "단축키 기록 중"
        case menu = "메뉴 사용 중"
        case action = "동작 선택 중"
        case sheet = "설정 또는 편집 창 사용 중"
    }

    /// A device request never stores the route. A manual request belongs to just this view of the board.
    private enum Browse {
        case device(selection: Int?)
        case page(UUID), back, follow(Int, Bool), select(Int)
    }

    private var deferredBrowse: Browse?
    @Published private(set) var navigationPause: NavigationPause?
    var needsDeviceLocation: Bool {
        if case .device = deferredBrowse { return true }
        return false
    }

    var pendingGridSelection: Int? {
        switch deferredBrowse {
        case .select(let index): index
        case .device(let selection): selection
        default: nil
        }
    }

    var canSendBrowse: Bool { navigationLinked && !readOnly }

    // Menu actions can refer to a slot by index. Keep its page stable until tracking ends.
    private let trackingMenus = NSHashTable<NSObject>.weakObjects()

    func trackNavigationMenu(_ menu: NSObject, active: Bool) {
        if active { trackingMenus.add(menu) } else { trackingMenus.remove(menu) }
    }

    private func cancelNavigation() {
        deferredBrowse = nil
        if navigationPause != nil { navigationPause = nil }
    }

    private func cancelManualBrowse() {
        if needsDeviceLocation { deferredBrowse = .device(selection: nil) }
        else { cancelNavigation() }
    }

    private func prepareBrowse(_ request: Browse) -> Bool {
        func pause(_ reason: NavigationPause) -> Bool {
            // A first click can still become a double click. It does not supersede a device move.
            if case .select(let index) = request, needsDeviceLocation {
                deferredBrowse = .device(selection: index)
            } else {
                deferredBrowse = request
            }
            if navigationPause != reason { navigationPause = reason }
            return false
        }
        if case .device = request {
            if trackingMenus.anyObject != nil { return pause(.menu) }
            if hasIncompleteInput || isChoosingAction() { return pause(.action) }
            if isEditingNavigationTarget() { return pause(.sheet) }
        }
        switch navigationInput() {
        case .composing: return pause(.composition)
        case .recording: return pause(.recording)
        case .text:
            // AppKit delivers the last edit to the original binding before we change the slot.
            guard finishTextInput() else { return pause(.text) }
        case .idle: break
        }
        if case .select = request { cancelManualBrowse() } else { cancelNavigation() }
        return true
    }

    func finishGridInput(for index: Int) -> Bool {
        prepareBrowse(.select(index))
    }

    /// True only when a deferred single click selected a key and the grid should take focus.
    @discardableResult
    func resumeNavigation(refreshDevice: () -> Void) -> Bool {
        if needsDeviceLocation { refreshDevice() }
        guard let deferredBrowse, !needsDeviceLocation else { return false }
        if trackingMenus.anyObject != nil { navigationPause = .menu; return false }
        if isEditingNavigationTarget() { navigationPause = .sheet; return false }
        cancelNavigation()
        switch deferredBrowse {
        case .device: break
        case .page(let id): browsePage(id)
        case .back: goBack()
        case .follow(let index, let longPress): follow(index, longPress: longPress)
        case .select(let index): return selectGridSlot(index, nonce: dragNonce)
        }
        return false
    }

    /// An ordinary device page turn has no effect on a local edit while unlinked.
    /// Lock and disconnect events still invalidate both kinds of navigation directly.
    func deviceDidBrowse(refreshDevice: () -> Void) {
        if navigationLinked { refreshDevice() }
    }

    /// Never queue a route. The controller will read the current session and saved route again
    /// once the editor is free. A disconnection, lock or a newer manual choice cancels the request.
    func receiveDevicePlace(_ place: DeviceScreen.Place?) {
        guard !readOnly, let place, place.session == .unlocked else {
            cancelNavigation()
            return
        }
        guard navigationLinked else { return }
        guard place != navigationPlace else {
            // A report of the current page only resolves the device request, never a manual move.
            if case .device(let selection) = deferredBrowse {
                if let selection { deferredBrowse = .select(selection) } else { cancelNavigation() }
            }
            return
        }
        guard prepareBrowse(.device(selection: pendingGridSelection)) else { return }
        followDevice(place)
    }

    /// Identifies the profile by the slot that stores it. See `ProfileID`.
    var grid: DeckGrid { store.grid }
    let store: BoardStore
    private let load: () throws -> Board
    /// Gets the names of the pages that a save would newly open to the lock screen.
    private let confirmPageExposure: ([String]) -> Bool
    /// The question may keep the main run loop going, so other edits can arrive before its answer.
    private var isConfirmingExposure = false

    private static let conflictStatus = EditorStatus(
        kind: .failure,
        text: "다른 곳에서 파일이 바뀌어 저장을 중단했습니다."
    )
    private static let blockedStatus = EditorStatus(
        kind: .failure,
        text: "배치를 열지 못해 이 배치의 모든 키 동작과 저장을 중지했습니다."
    )
    private var protectedStatus: EditorStatus {
        diagnostic == nil ? Self.conflictStatus : Self.blockedStatus
    }

    /// Without `confirmPageExposure`, no save may open more pages to the lock screen.
    /// Tests may replace `load` to simulate migration failures.
    init(store: BoardStore, confirmPageExposure: @escaping ([String]) -> Bool = { _ in false },
         clipboardSession: @escaping () -> ConsoleSession = ConsoleSession.current,
         load: (() throws -> Board)? = nil) {
        let load = load ?? { try store.load() }
        self.store = store
        self.load = load
        self.confirmPageExposure = confirmPageExposure
        self.clipboardSession = clipboardSession
        profileName = ProfilePreferences.defaultName(store.grid)
        geometry = store.grid
        switch Self.read(load) {
        case .loaded(let saved):
            page = saved.normalStart
            layout = saved
            isProtected = false
            status = EditorStatus(kind: .info, text: "편집할 키를 선택하세요.")
        case .failed(let failure):
            let empty = Board(first: [], grid: store.grid)
            page = empty.normalStart
            layout = empty
            isProtected = true
            status = Self.blockedStatus
            diagnostic = failure
        }
    }

    // MARK: Derived state

    var activeProfile: Profile {
        get { profile }
        set { selectProfile(newValue) }
    }

    var draft: TileDraft {
        get { preview ? storedDraft(at: selection) : drafts[key(selection)] ?? storedDraft(at: selection) }
        set { editDraft(newValue) }
    }

    /// Changes a caption from its text field. `session` stands for one field while it keeps the focus:
    /// typing with the same one in a row is a single step to undo. Nil is always a step of its own.
    func typeCaption(_ text: String, into caption: WritableKeyPath<TileDraft, String>, session: UUID?,
                     scope: ModeScope? = nil) {
        if let scope, scope != modeScope { return }
        var updated = draft
        updated[keyPath: caption] = text
        if caption == \.title, selectedEntry == nil {
            updated.faceBasis.ownsTitle = true
        }
        editDraft(updated, typing: session)
    }

    private func editDraft(_ newValue: TileDraft, typing: UUID? = nil) {
        guard !readOnly else { return }
        let old = draft
        let updated = normalized(newValue, replacing: old)
        if updated.inputChoice != .readOnly {
            removedInputs = nil
        } else if updated.visible != old.visible || updated.display != old.display
                    || updated.serviceDisplay != old.serviceDisplay || updated.serviceLocked != old.serviceLocked
                    || updated.serviceBasis.origin != old.serviceBasis.origin {
            removedInputs?.keepsPermissions = false
        }
        storeDraft(updated, typing: typing)
    }

    private func storeDraft(_ updated: TileDraft, typing: UUID? = nil) {
        let slot = key(selection)
        setDraft(updated == storedDraft(at: selection) ? nil : updated, at: slot, title: "\(slot.index + 1)번 키 편집",
                 typing: typing)
    }

    /// Changes unsaved input as one step that can be undone, or as a part of the same typing.
    private func setDraft(_ updated: TileDraft?, at slot: SlotKey, title: String, typing: UUID? = nil) {
        let old = drafts[slot]
        drafts[slot] = updated
        // Picking the icon a new key has already changes nothing to see, but redo has to bring it back too.
        var changesOwner = false
        if let updated, let old { changesOwner = !updated.faceBasis.hasSameOwner(as: old.faceBasis) }
        guard updated != old || changesOwner else { return }
        dropPendingHistory()
        history.record(title, .draft(slot, EditorHistory.DraftChange(before: old, after: updated)), typing: typing)
    }

    var preview: Bool { profile == .locked }
    var readOnly: Bool { isProtected || preview }
    var selectedEntry: Entry? { slots[selection] }
    var slots: [Entry?] { layout.slots(page, locked: preview) }
    var pageLabel: String { label(for: page) }
    var canGoBack: Bool { !path.isEmpty }
    var isSelectionOccupied: Bool { tile(at: selection) != nil }
    var isDirty: Bool { hasDraft(at: selection) }
    var canSave: Bool {
        !readOnly && isDirty && isReady(draft, at: key(selection))
    }
    var canClear: Bool { !readOnly && isSelectionOccupied && selectedEntry?.kind != .back }

    var occupiedCount: Int {
        slots.filter { $0 != nil }.count
    }

    /// Counts real keys only. The D200 storage slot is listed separately, and not in the locked preview.
    var occupancyText: String {
        let grid = displayGrid
        let used = slots.prefix(grid.keyCount).filter { $0 != nil }.count
        let active = "\(used)/\(grid.keyCount)칸 사용"
        guard showsStorage else { return active }
        return "\(active) · 보관함 \(slots[grid.keyCount] == nil ? 0 : 1)/1"
    }

    /// Whether this gesture of the draft runs a multi-action that is not in the library.
    func runsMissingMulti(longPress: Bool) -> Bool {
        runsMissingMulti(draft, longPress: longPress)
    }

    private func runsMissingMulti(_ draft: TileDraft, longPress: Bool) -> Bool {
        guard case .multi(let id)? = draft.boundAction(longPress: longPress) else { return false }
        return layout.multi(id) == nil
    }

    private func isReady(_ draft: TileDraft, at slot: SlotKey) -> Bool {
        draft.isValid && !draft.lacksFace(isNew: layout.slots(slot.page)[slot.index] == nil)
            && !runsMissingMulti(draft, longPress: false) && !runsMissingMulti(draft, longPress: true)
    }

    /// Unsaved input of every page and folder, in the order of the board.
    var draftEntries: [(page: UUID, index: Int, draft: TileDraft)] {
        ordered(Set(drafts.keys)).compactMap { slot in
            drafts[slot].map { (page: slot.page, index: slot.index, draft: $0) }
        }
    }

    /// Where input is not saved, including a key whose input is not chosen yet.
    var unsavedLocations: [String] {
        var slots = Set(drafts.keys)
        if let incompleteSlot { slots.insert(incompleteSlot) }
        return ordered(slots).map { location($0) }
    }

    private func ordered(_ slots: Set<SlotKey>) -> [SlotKey] {
        (layout.pages + layout.folderIDs).flatMap { page in
            slots.filter { $0.page == page }.sorted { $0.index < $1.index }
        }
    }

    private func location(_ slot: SlotKey) -> String {
        BoardPlace.location(of: slot.index, on: slot.page, in: layout)
    }

    /// The name of a page or folder.
    func label(for id: UUID) -> String {
        Self.label(for: id, in: layout)
    }

    private static func label(for id: UUID, in board: Board) -> String {
        BoardPlace.label(for: id, in: board)
    }

    func tile(at index: Int) -> Tile? {
        let tiles = slots
        guard tiles.indices.contains(index) else { return nil }
        return tiles[index]?.tile
    }

    func hasDraft(at index: Int) -> Bool {
        !preview && drafts[key(index)] != nil
    }

    /// Nil until `rememberTitle` was called for the entity.
    func entityTitle(of id: String, on server: UUID) -> String? {
        entityTitles[EntityKey(server: server, id: id)]
    }

    func rememberTitle(_ title: String, of id: String, on server: UUID) {
        let key = EntityKey(server: server, id: id)
        if entityTitles[key] != title { entityTitles[key] = title }
    }

    // MARK: Selection

    func select(_ index: Int) {
        guard isSlot(index), index != selection else { return }
        cancelManualBrowse()
        removedInputs = nil
        incompleteSlot = nil
        selection = index
    }

    /// Marks the selected key while an input is opened but not chosen yet, which blocks saving it.
    /// Leaving the key only ends the mark. Its unsaved input stays.
    func setIncomplete(_ incomplete: Bool) {
        let slot = incomplete && !readOnly ? key(selection) : nil
        if incompleteSlot != slot { incompleteSlot = slot }
    }

    func moveSelection(_ direction: MoveCommandDirection) {
        if let next = DeckSpec.neighbor(of: selection, toward: direction, grid: displayGrid) { select(next) }
    }

    private func selectProfile(_ newProfile: Profile) {
        guard newProfile != profile else { return }
        cancelNavigation()
        profile = newProfile
        incompleteSlot = nil
        dropPendingSave()
        dropPendingHistory()
        showStart()
        if !isProtected {
            status = EditorStatus(kind: .info, text: preview ? "잠금 미리보기 · 편집하려면 일반으로 돌아가세요." : "편집할 키를 선택하세요.")
        }
    }

    // MARK: Navigation

    /// Opens a page, or any folder while editing, even one that no key opens.
    /// The locked preview opens only pages that can be reached while locked, and folders only through `follow`.
    func navigate(to id: UUID) {
        if layout.pages.contains(id) {
            guard !preview || layout.reachableLockedPages.contains(id) else {
                _ = reject("잠금 화면에서 갈 수 없는 페이지입니다.")
                return
            }
            path = []
            show(id)
        } else if id == path.last?.page {
            returnToPrevious()
        } else if !readOnly, layout.contains(id), id != page {
            // Browsing in the manager keeps the place to return to.
            if path.last?.origin != .manager {
                path.append(Step(page: page, index: selection, origin: .manager))
            }
            show(id)
        }
    }

    /// Where the saved key leads from the current view, given the route that led here.
    private func linkDestination(_ index: Int, longPress: Bool) -> UUID? {
        guard isSlot(index) else { return nil }
        // The last key works wherever it is drawn as a normal one.
        return (displayGrid == .mk2 && !preview ? deckLayout : layout).destination(
            from: page, index: index, locked: preview, longPress: longPress, path: path.map(\.page)
        )
    }

    /// Whether the saved key leads anywhere in the current view, including the locked preview.
    func linkOpens(_ index: Int, longPress: Bool) -> Bool {
        linkDestination(index, longPress: longPress) != nil
    }

    /// Does what the saved key does on the device, if it leads to another page or folder.
    func follow(_ index: Int, longPress: Bool = false) {
        guard let destination = linkDestination(index, longPress: longPress),
              prepareBrowse(.follow(index, longPress)) else { return }
        if slots[index]?.kind == .back {
            returnToPrevious()
        } else if layout.pages.contains(destination) {
            path = []
            show(destination)
        } else {
            path.append(Step(page: page, index: index, origin: .key(longPress: longPress)))
            show(destination)
        }
        announceBrowse()
    }

    func goBack() {
        if canGoBack, prepareBrowse(.back), returnToPrevious() { announceBrowse() }
    }

    @discardableResult
    private func returnToPrevious() -> Bool {
        guard let step = path.popLast() else { return false }
        show(step.page, selecting: step.index)
        return true
    }

    /// A jump that the user chose, as from the page menu or the folder manager.
    func browsePage(_ id: UUID) {
        guard prepareBrowse(.page(id)) else { return }
        navigate(to: id)
        if page == id { announceBrowse() }
    }

    var canCyclePage: Bool { neighborPage(forward: true) != nil }

    func cyclePage(forward: Bool) {
        if let id = neighborPage(forward: forward) { browsePage(id) }
    }

    /// Next to the current page in `menuPages`, or to the page that the current folder was entered from.
    private func neighborPage(forward: Bool) -> UUID? {
        let ring = menuPages
        guard ring.count > 1, let index = ring.firstIndex(of: path.first?.page ?? page) else { return nil }
        return ring[(index + (forward ? 1 : ring.count - 1)) % ring.count]
    }

    /// Both tap gestures belong to the grid that drew the key, even if a new page is already showing.
    func selectGridSlot(_ index: Int, nonce: String) -> Bool {
        guard nonce == dragNonce, isSlot(index), finishGridInput(for: index), nonce == dragNonce else { return false }
        select(index)
        return true
    }

    /// Only direct links on the saved key count. A tap takes precedence even in a one-page layout.
    func browseOnDoubleClick(_ index: Int, nonce: String) {
        guard !readOnly, nonce == dragNonce, (pendingGridSelection ?? selection) == index,
              isSlot(index), let entry = slots[index] else { return }
        for longPress in [false, true] {
            guard let destination = linkDestination(index, longPress: longPress) else { continue }
            if entry.kind != .back, layout.pages.contains(destination), !canCyclePage { return }
            follow(index, longPress: longPress)
            return
        }
    }

    /// The shown page or folder as a place on the unlocked device. Nil while nothing can be edited.
    var navigationPlace: DeviceScreen.Place? {
        guard !readOnly else { return nil }
        let steps = path.map { step -> DeviceScreen.Step in
            switch step.origin {
            case .key(let longPress):
                DeviceScreen.Step(page: step.page, index: step.index, longPress: longPress)
            case .manager:
                DeviceScreen.Step(page: step.page, index: step.index, longPress: false, manager: true)
            }
        }
        return DeviceScreen.Place(session: .unlocked, page: page, path: steps)
    }

    /// Shows where the device went. Only the view moves: no key runs, input stays and `onBrowse` is not called.
    func followDevice(_ place: DeviceScreen.Place) {
        guard navigationLinked, !hasIncompleteInput, let current = navigationPlace, place != current else { return }
        var screen = DeviceScreen()
        screen.transition(to: .unlocked, board: deckLayout)
        guard screen.restore(place, board: deckLayout) else { return }
        // Going back selects the key that was used to enter.
        let depth = place.path.count
        let isReturn = depth < path.count && path[depth].page == place.page && current.path.starts(with: place.path)
        let index = isReturn ? path[depth].index : 0
        path = place.path.map {
            Step(page: $0.page, index: $0.index, origin: $0.manager ? .manager : .key(longPress: $0.longPress))
        }
        show(place.page, selecting: index)
    }

    private func announceBrowse() {
        guard navigationLinked, let place = navigationPlace else { return }
        cancelNavigation()
        onBrowse?(place)
    }

    private func show(_ id: UUID, selecting index: Int = 0) {
        // Reopening the same slot leaves the inspector's unfinished choice in place.
        if id != page || index != selection { incompleteSlot = nil }
        page = id
        selection = index
        rotateDragNonce()
    }

    /// Selects a key on any page or in any folder, keeping the place to return to.
    private func reveal(_ slot: SlotKey) {
        guard layout.contains(slot.page), isSlot(slot.index) else { return }
        if slot.page != page { navigate(to: slot.page) }
        if slot.page == page { select(slot.index) }
    }

    private func showStart() {
        path = []
        show(start(of: layout))
    }

    /// Without an active locked start, the preview stays on the inert one, whose locked slots are blank.
    private func start(of board: Board) -> UUID {
        preview ? board.activeLockedStart ?? board.lockedStart : board.normalStart
    }

    /// Returns to the last panel that can still be reached the way it was reached before.
    private func revalidatePath() {
        // A deck may have led here by the last key, even if it is drawn as storage.
        let board = preview ? layout : deckLayout
        for (depth, step) in path.enumerated() {
            let next = depth + 1 < path.count ? path[depth + 1].page : page
            let isOpen: Bool
            switch step.origin {
            case .manager:
                // The page to return to can be deleted as well.
                isOpen = !preview && layout.contains(step.page) && layout.contains(next)
            case .key(let longPress):
                isOpen = board.destination(from: step.page, index: step.index, locked: preview, longPress: longPress,
                                           path: path[..<depth].map(\.page)) == next
                    || listOpens(next, from: step, longPress: longPress)
            }
            guard isOpen else {
                path.removeSubrange(depth...)
                show(step.page, selecting: step.index)
                break
            }
        }
        if !layout.contains(page) { showStart() }
    }

    /// Whether the key runs a list that ends in this folder, which is how the device may have entered it.
    private func listOpens(_ folder: UUID, from step: Step, longPress: Bool) -> Bool {
        guard !preview, let entry = layout.slots(step.page)[step.index], entry.kind == .regular,
              case .multi(let id)? = longPress ? entry.longAction : entry.action else { return false }
        return layout.folderName(folder) != nil && layout.multi(id)?.steps.last?.command == .folder(folder)
    }

    // MARK: Pages and folders

    func addPage() {
        var id: UUID?
        if commit("페이지 추가", { id = try $0.addPage() }), let id { navigate(to: id) }
    }

    func setStart(_ id: UUID, locked: Bool) {
        if commit("기본 페이지 변경", failure: locked ? Self.lockedStartFailure : nil,
                  { try $0.setStart(id, locked: locked) }) {
            status = EditorStatus(kind: .success, text: "기본 페이지를 저장했습니다.")
        }
    }

    private static let lockedStartFailure = "잠금 표시가 켜져 있고 보이는 키가 있는 페이지만 잠금 시작으로 고를 수 있습니다."

    @discardableResult
    func renamePage(_ id: UUID, to name: String) -> Bool {
        changePages("페이지 이름 변경", failure: "페이지 이름을 확인하세요. 너무 길 수 있습니다.",
                    done: "페이지 이름을 저장했습니다.") { try $0.renamePage(id, to: name) }
    }

    /// `index` is the position after the move, starting at zero.
    @discardableResult
    func movePage(_ id: UUID, to index: Int) -> Bool {
        changePages("페이지 순서 변경", failure: "페이지를 옮길 수 없습니다. 목록을 다시 확인하세요.",
                    done: "페이지 순서를 저장했습니다.") { try $0.movePage(id, to: index) }
    }

    /// Replacing the locked start and hiding the old one are a single commit and undo step.
    @discardableResult
    func hideLockedStart(_ id: UUID, replacement: UUID?) -> Bool {
        guard layout.activeLockedStart == id, replacement != id else { return false }
        return changePages("잠금 시작 페이지 숨기기", failure: "대신 표시할 페이지를 다시 확인하세요.",
                           done: replacement == nil ? "잠금 중 모든 페이지를 숨겼습니다." : "잠금 시작 페이지를 바꿨습니다.") {
            try $0.setLockedStart(replacement)
            try $0.setPageLocked(id, enabled: false)
        }
    }

    @discardableResult
    func setPageLocked(_ id: UUID, enabled: Bool) -> Bool {
        let failure = enabled && layout.lockableKeyCount(id) == 0
            ? "잠금 중에 보이는 키가 없습니다. 키를 먼저 잠금 중에 보이게 하세요." : "페이지의 잠금 표시를 바꿀 수 없습니다."
        let hadStart = layout.activeLockedStart != nil
        guard changePages(enabled ? "페이지 잠금 표시 켜기" : "페이지 잠금 표시 끄기", failure: failure,
                          done: enabled ? "페이지의 잠금 표시를 켰습니다." : "페이지의 잠금 표시를 껐습니다.",
                          { try $0.setPageLocked(id, enabled: enabled) }) else { return false }
        if hadStart, layout.activeLockedStart == nil {
            status = EditorStatus(kind: .success, text: "잠금 시작 페이지를 껐습니다. 잠금 화면은 비어 있습니다.")
        }
        return true
    }

    /// Nil leaves the lock screen blank, and keeps which pages may be shown.
    @discardableResult
    func setLockedStart(_ id: UUID?) -> Bool {
        changePages("잠금 시작 페이지 변경", failure: Self.lockedStartFailure,
                    done: id == nil ? "잠금 화면을 비웠습니다." : "잠금 시작 페이지를 저장했습니다.") {
            try $0.setLockedStart(id)
        }
    }

    /// Deletes a reviewed page, only if the board is still `expected` and nothing needs the page.
    @discardableResult
    func deletePage(_ id: UUID, expected: Board) -> Bool {
        guard canChangePages() else { return false }
        guard layout == expected else {
            return reject("배치가 바뀌어 삭제하지 않았습니다. 다시 확인하세요.")
        }
        let name = label(for: id), blocks = pageDeletionBlocks(id)
        guard blocks.isEmpty else {
            return reject("페이지를 삭제할 수 없습니다.\n\(blocks.joined(separator: "\n"))")
        }
        return changePages("페이지 삭제", failure: "페이지를 삭제할 수 없습니다.",
                           done: "‘\(name)’ 페이지를 삭제했습니다.") { try $0.deletePage(id) }
    }

    /// Everything that keeps the page from being deleted, with the places that use it. Empty if nothing does.
    func pageDeletionBlocks(_ id: UUID) -> [String] {
        guard layout.pages.contains(id) else { return ["페이지를 찾을 수 없습니다."] }
        var blocks: [String] = []
        if layout.pages.count == 1 { blocks.append("마지막 페이지입니다.") }
        if layout.normalStart == id { blocks.append("일반 시작 페이지입니다. 다른 페이지를 먼저 고르세요.") }
        if layout.activeLockedStart == id { blocks.append("잠금 시작 페이지입니다. 다른 페이지를 고르거나 끄세요.") }

        let unsaved = draftEntries
        func place(_ page: UUID, _ index: Int, isLong: Bool) -> String {
            "\(location(SlotKey(page: page, index: index))) · \(isLong ? "길게 누르기" : "짧게 누르기")"
        }
        for list in layout.multis {
            guard let step = list.steps.firstIndex(where: { $0.command == .page(id) }) else { continue }
            var uses = layout.multiReferences(to: list.id).map { place($0.page, $0.index, isLong: $0.isLong) }
            if uses.isEmpty { uses = ["할당된 키 없음"] }
            for item in unsaved {
                for isLong in [false, true] where item.draft.shownAction(longPress: isLong) == .multi(list.id) {
                    uses.append("저장 안 됨 · \(place(item.page, item.index, isLong: isLong))")
                }
            }
            blocks += uses.map { "다중 동작 ‘\(list.name)’ \(step + 1)단계 · \($0)" }
        }
        for item in unsaved where item.page == id {
            blocks.append("저장 안 됨 · \(location(SlotKey(page: id, index: item.index)))")
        }
        if let incompleteSlot, incompleteSlot.page == id {
            blocks.append("고르던 동작 있음 · \(location(incompleteSlot))")
        }
        return blocks
    }

    private func canChangePages() -> Bool {
        if isProtected {
            status = protectedStatus
            return false
        }
        return preview ? reject("잠금 미리보기에서는 바꿀 수 없습니다. ‘배치 편집’으로 돌아가세요.") : true
    }

    private func changePages(_ title: String, failure: String, done: String,
                             _ change: (inout Board) throws -> Void) -> Bool {
        guard canChangePages() else { return false }
        let previous = layout
        guard commit(title, failure: failure, change) else { return false }
        status = layout == previous ? EditorStatus(kind: .info, text: "바뀐 내용이 없습니다.")
            : EditorStatus(kind: .success, text: done)
        return true
    }

    // MARK: Lock permissions

    private static let lockedSessionText = "Mac이 잠겨 있거나 잠금 상태를 확인할 수 없어 저장하지 않았습니다."

    /// Saves a lock plan that the user confirmed in full, as one step to undo, so newly opened pages are
    /// not asked about again. The plan must still be exactly what the policy makes of the current board,
    /// and `unlocked` is asked again right before writing.
    @discardableResult
    func applyLockPlan(_ plan: LockPlan, unlocked: () -> Bool) -> Bool {
        guard canChangePages() else { return false }
        guard unlocked() else { return reject(Self.lockedSessionText) }
        guard !hasUnsavedInput, incompleteSlot == nil else {
            return reject("저장하지 않은 입력이 있습니다. 먼저 저장하거나 되돌리세요.")
        }
        guard pendingHistory == nil, historyWarning == nil, !isConfirmingExposure else {
            return reject("먼저 열려 있는 확인에 답하세요.")
        }
        guard layout == plan.before else {
            return reject("배치가 바뀌어 저장하지 않았습니다. 다시 확인하고 적용하세요.")
        }
        let next: Board
        do {
            let current = try LockPolicy.plan(plan.change, in: layout)
            next = try current.after.validated()
            guard current.before == plan.before, current.after == plan.after, current.change == plan.change,
                  current.details == plan.details, next == plan.after else {
                return reject("확인한 내용과 달라져 저장하지 않았습니다. 다시 확인하고 적용하세요.")
            }
        } catch {
            let text = (error as? any LocalizedError)?.errorDescription ?? Self.message(for: error)
            status = EditorStatus(kind: .failure, text: text)
            return false
        }
        guard next != layout else {
            return reject("바뀐 내용이 없습니다.")
        }

        let effect = InputEffect.permits(slot(of: plan.change), changed: changedSlots(in: next))
        var refusal: String?
        let saved = commit("잠금 권한 변경", input: effect, isReviewed: true) { board in
            guard unlocked() else {
                refusal = Self.lockedSessionText
                throw CancellationError()
            }
            // Nothing else may have changed while the session was checked.
            guard canTravel, layout == plan.before, drafts.isEmpty, incompleteSlot == nil else {
                refusal = "확인하는 동안 내용이 바뀌어 저장하지 않았습니다. 다시 시도하세요."
                throw CancellationError()
            }
            board = next
        }
        guard saved else { return refusal.map { reject($0) } ?? false }
        status = EditorStatus(kind: .success, text: "잠금 권한을 저장했습니다.")
        return true
    }

    /// The key to show after undo, or nil for a change of a whole page.
    private func slot(of change: LockChange) -> SlotKey? {
        switch change {
        case .execute(let inputs, _):
            return ordered(Set(inputs.map { SlotKey(page: $0.page, index: $0.index) })).first
        case .visible(let page, let index, _), .sensor(let page, let index, _), .service(let page, let index, _),
             .appBackground(let page, let index, _), .battery(let page, let index, _):
            return SlotKey(page: page, index: index)
        case .home(let input, _):
            return SlotKey(page: input.page, index: input.index)
        case .page:
            return nil
        }
    }

    private func changedSlots(in next: Board) -> [SlotKey] {
        (layout.pages + layout.folderIDs).flatMap { page in
            zip(layout.slots(page), next.slots(page)).enumerated().compactMap { index, entries in
                entries.0 == entries.1 ? nil : SlotKey(page: page, index: index)
            }
        }
    }

    /// Asks once before a save lets the lock screen reach more pages, whatever kind of edit does so.
    /// Fails if anything the save was based on changed before the answer.
    private func allowsExposure(of next: Board, checking slots: [SlotKey] = []) -> Bool {
        guard !isConfirmingExposure else { return reject("먼저 열려 있는 확인에 답하세요.") }
        var exposed = next.reachableLockedPages.subtracting(layout.reachableLockedPages)
        if !slots.isEmpty { exposed.formUnion(exposure(in: next, checking: slots)) }
        let labels = (next.pages + next.folderIDs).filter { exposed.contains($0) }.map { next.pageLabel($0) }
        guard !labels.isEmpty else { return true }

        // The nonce changes with every commit, reload, navigation and profile change.
        let nonce = dragNonce, input = drafts, slot = key(selection), incomplete = incompleteSlot
        isConfirmingExposure = true
        let isAllowed = confirmPageExposure(labels)
        isConfirmingExposure = false
        guard !isProtected else {
            status = protectedStatus
            return false
        }
        guard isAllowed else {
            status = EditorStatus(kind: .info, text: "저장을 취소했습니다. 잠금 화면은 그대로입니다.")
            return false
        }
        guard !preview, dragNonce == nonce, drafts == input, key(selection) == slot, incompleteSlot == incomplete else {
            return reject("확인하는 동안 내용이 바뀌어 저장하지 않았습니다. 다시 시도하세요.")
        }
        return true
    }

    /// Saves a new folder that no key opens yet. With `climate`, it can hold that climate's presets.
    func createFolder(name: String, climate: HABinding? = nil) -> UUID? {
        var id: UUID?
        guard commit("폴더 만들기", { id = try $0.createFolder(name: name, climate: climate) }), let id else { return nil }
        status = EditorStatus(kind: .success, text: "‘\(label(for: id))’ 폴더를 만들었습니다.")
        return id
    }

    func renameFolder(_ id: UUID, name: String) {
        guard commit("폴더 이름 변경", { try $0.renameFolder(id, name: name) }) else { return }
        status = EditorStatus(kind: .success, text: "폴더 이름을 ‘\(label(for: id))’(으)로 바꿨습니다.")
    }

    /// Fails while a key, saved or not, still opens the folder, or while a key in it has unsaved input.
    func deleteFolder(_ id: UUID) {
        let name = label(for: id)
        if !readOnly {
            guard !hasDraftReference(to: id) else {
                _ = reject("저장하지 않은 키가 ‘\(name)’ 폴더를 사용합니다. 먼저 저장하거나 되돌리세요.")
                return
            }
            guard !drafts.keys.contains(where: { $0.page == id }) else {
                _ = reject("‘\(name)’ 폴더 안에 저장하지 않은 키가 있습니다. 먼저 저장하거나 되돌리세요.")
                return
            }
        }
        guard commit("폴더 삭제", { try $0.deleteFolder(id) }) else { return }
        status = EditorStatus(kind: .success, text: "‘\(name)’ 폴더를 삭제했습니다.")
    }

    /// Saves reviewed folder links, only if the board is still `expected` and no input is unsaved.
    func applyFolderLinks(expected: Board, change: (inout Board) throws -> Void) -> Bool {
        guard !readOnly else {
            if isProtected { status = protectedStatus }
            return false
        }
        guard drafts.isEmpty, pendingSave == nil, timingComparison == nil else {
            return reject("저장하지 않은 입력이 있습니다. 먼저 저장하거나 되돌리세요.")
        }
        guard layout == expected else {
            return reject("배치가 바뀌어 저장하지 않았습니다. 다시 확인하고 고르세요.")
        }
        guard commit("폴더 연결 변경", change) else { return false }
        showStart()
        status = EditorStatus(kind: .success, text: "폴더 연결을 바꿨습니다.")
        return true
    }

    /// Saves reviewed press timing for the whole board, only if the board is still `expected`.
    /// Keys keep their own settings, and unsaved input stays as it is. A setting is no step to undo.
    @discardableResult
    func applyTiming(_ settings: LongPressSettings, expected: Board) -> Bool {
        guard !readOnly else {
            if isProtected { status = protectedStatus }
            return false
        }
        guard settings.isValid else {
            return reject("누르기 시간을 확인하세요. 취소 시간은 길게 인식 시간보다 길어야 합니다.")
        }
        guard pendingSave == nil, timingComparison == nil else {
            return reject("확인을 기다리는 키가 있습니다. 먼저 저장하거나 취소하세요.")
        }
        guard layout == expected else {
            return reject("배치가 바뀌어 저장하지 않았습니다. 다시 확인하고 적용하세요.")
        }
        guard !layout.usesCommonTiming || layout.timing != settings else {
            status = EditorStatus(kind: .info, text: "누르기 시간이 이미 같습니다.")
            return true
        }
        let saved = commit(nil) { next in
            next.timing = settings
            next.usesCommonTiming = true
        }
        guard saved else { return false }
        history.keepTiming(settings)
        status = EditorStatus(kind: .success, text: "누르기 시간을 저장했습니다.")
        return true
    }

    /// Whether any key, on any page, has input that is not saved or waits for consent.
    var hasUnsavedInput: Bool { !drafts.isEmpty || pendingSave != nil || timingComparison != nil }

    /// Saves reviewed Elgato pages at once and opens the first of them, only if the board is still
    /// `expected` and no input is unsaved. `change` may only add reviewed lists, pages and folders.
    func applyElgatoImport(expected: Board, change: (Board) throws -> Board) -> Bool {
        guard !isProtected else {
            status = protectedStatus
            return false
        }
        guard !preview else {
            return reject("잠금 미리보기에서는 가져올 수 없습니다. ‘배치 편집’으로 돌아가세요.")
        }
        guard !hasUnsavedInput else {
            return reject("저장하지 않은 입력이 있습니다. 먼저 저장하거나 되돌리세요.")
        }
        guard layout == expected else {
            return reject("배치가 바뀌어 가져오지 않았습니다. 다시 확인하고 적용하세요.")
        }
        let next: Board, first: UUID
        do {
            next = try change(expected).validated()
            first = try ElgatoAppend.firstPage(of: next, after: expected)
        } catch {
            let isBoardError = error is BoardError || error is DeckError || error is HABindingError
            status = EditorStatus(kind: .failure,
                                  text: isBoardError ? Self.message(for: error) : ElgatoText.message(for: error))
            return false
        }
        guard commit("Elgato 가져오기", { $0 = next }) else { return false }
        navigate(to: first)
        status = EditorStatus(kind: .success, text: "Elgato 설정을 새 페이지로 가져왔습니다.")
        return true
    }

    // MARK: Imported keys

    private func isCurrent(_ key: UnresolvedImport) -> Bool {
        layout.slots(key.slot.page)[key.slot.index] == key.entry
    }

    /// Selects a listed key for editing, on any page or in any folder. Changes no key and no unsaved input.
    @discardableResult
    func openImportedKey(_ key: UnresolvedImport) -> Bool {
        guard !isProtected else {
            status = protectedStatus
            return false
        }
        guard isCurrent(key) else { return reject("그사이 키가 바뀌었습니다. 목록에서 다시 고르세요.") }
        if preview { selectProfile(.normal) }
        reveal(key.slot)
        guard page == key.slot.page, selection == key.slot.index else { return reject("키를 열 수 없습니다.") }
        status = EditorStatus(kind: .info, text: "\(location(key.slot)): ‘입력’ 탭에서 동작을 정하고 저장하세요.")
        return true
    }

    /// Accepts that a listed key only shows something, as one step to undo. Only its import issue goes;
    /// the rest of the key and all unsaved input stay.
    @discardableResult
    func resolveImportedKey(_ key: UnresolvedImport) -> Bool {
        guard canChangePages() else { return false }
        guard isCurrent(key) else { return reject("그사이 키가 바뀌었습니다. 목록에서 다시 고르세요.") }
        let slot = key.slot, place = location(slot)
        var entry = key.entry
        entry.importIssue = nil
        // Without changed keys, this effect only tells undo and redo which key to show.
        let saved = commit("\(slot.index + 1)번 키 표시 전용으로 해결", input: .permits(slot, changed: [])) { next in
            try next.set(entry, at: slot.index, on: slot.page)
        }
        guard saved else { return false }
        status = EditorStatus(kind: .success, text: "\(place) 키를 표시 전용으로 해결했습니다.")
        return true
    }

    /// AC-056. Completing the review is one board transaction, including a fresh independent list.
    /// A draft can also be saved without attaching any action or creating a runnable list.
    func saveImportDraft(_ draft: ImportDraft, for key: UnresolvedImport, approve: Bool) async -> Bool {
        guard let original = key.entry.importDraft, draft.isValid, draft.matchesShape(of: original) else {
            return reject("가져온 단계와 일치하지 않습니다. 다시 확인하세요.")
        }
        let expected = layout
        guard canChangePages(), isCurrent(key), !hasUnsavedInput else {
            return reject("키나 편집 상태가 바뀌었습니다. 저장 후 다시 확인하세요.")
        }
        if approve {
            let checked = await Task.detached(priority: .userInitiated) { draft.validatesTargets() }.value
            guard checked else { return reject("확인하지 못한 단계나 대상이 있습니다. 다시 지정하세요.") }
        }
        guard !Task.isCancelled, canChangePages(), expected == layout, !hasUnsavedInput else { return false }
        let slot = key.slot
        var entry = key.entry
        var list: MultiAction?
        if approve {
            let name: String
            switch draft {
            case .media(let action?):
                name = "미디어 키"
                entry.action = .local(.media(action))
            case .media(nil):
                return false
            case .multi:
                name = "다중 동작"
                guard let action = draft.multiAction(name: entry.tile.title) else { return false }
                list = action
                entry.action = .multi(action.id)
            }
            if entry.tile.subtitle == "미승인: \(name)" || entry.tile.subtitle == "미지원: \(name)" { entry.tile.subtitle = nil }
            if ["hourglass", "nosign"].contains(entry.tile.symbol) {
                entry.tile.symbol = list == nil ? "music.note" : "list.number"
            }
            entry.importIssue = nil
            entry.importDraft = nil
        } else {
            entry.importDraft = draft
            entry.importIssue = draft.isComplete ? .unapproved : .unsupported
            let name = switch draft { case .media: "미디어 키"; case .multi: "다중 동작" }
            if entry.tile.subtitle == "미승인: \(name)" || entry.tile.subtitle == "미지원: \(name)" {
                entry.tile.subtitle = draft.isComplete ? "미승인: \(name)" : "미지원: \(name)"
            }
        }
        let title = approve ? "가져온 키 승인" : "가져온 키 초안 저장"
        guard commit(title, { next in
            if let list { try next.saveMulti(list) }
            try next.set(entry, at: slot.index, on: slot.page)
        }) else { return false }
        status = EditorStatus(kind: .success, text: approve ? "동작을 승인하고 저장했습니다." : "실행하지 않는 초안으로 저장했습니다.")
        return true
    }

    /// Gives the selected key its own copy of the folder it opens. Other keys keep the original.
    func copyHere(longPress: Bool) {
        guard !readOnly else { return }
        guard !isDirty else {
            _ = reject("먼저 이 키를 저장하거나 되돌린 뒤 폴더를 복사하세요.")
            return
        }
        guard var entry = selectedEntry, let source = Self.folder(of: entry, longPress: longPress) else {
            _ = reject("복사할 폴더 연결이 없습니다.")
            return
        }
        let slot = key(selection)
        let name = Self.copyName(for: label(for: source), avoiding: layout.folderIDs.compactMap(layout.folderName))
        let saved = commit("폴더 복사", input: .replaces(slot)) { next in
            let copy = try next.duplicateFolder(source, name: name)
            if longPress {
                entry.longAction = .folder(copy)
            } else if entry.kind == .folder {
                entry.child = copy
            } else {
                entry.action = .folder(copy)
            }
            try next.set(entry, at: slot.index, on: slot.page)
        }
        if saved { status = EditorStatus(kind: .success, text: "이 키만 여는 ‘\(name)’ 폴더로 복사했습니다.") }
    }

    private static func folder(of entry: Entry, longPress: Bool) -> UUID? {
        if entry.kind == .folder { return longPress ? nil : entry.child }
        if case .folder(let id)? = longPress ? entry.longAction : entry.action { return id }
        return nil
    }

    private static func copyName(for name: String, avoiding names: [String]) -> String {
        var number = 1
        while true {
            let suffix = number == 1 ? " 복사" : " 복사 \(number)"
            var base = String(name.prefix(48)) // Names of folders and multi-actions hold up to 64 characters.
            while (base + suffix).utf8.count > Tile.maxTitleBytes { base.removeLast() }
            if !names.contains(base + suffix) { return base + suffix }
            number += 1
        }
    }

    // MARK: Multi-actions

    /// Adds a multi-action, or replaces `original` for every key that runs it. Keys hold only its ID,
    /// so none of them changes. Fails if the stored one is not `original` anymore.
    @discardableResult
    func saveMulti(_ list: MultiAction, replacing original: MultiAction?, moving: StepMove? = nil) -> Bool {
        guard !readOnly else {
            if isProtected { status = protectedStatus }
            return false
        }
        guard layout.multi(list.id) == original else {
            return reject("그사이 다중 동작이 바뀌어 저장하지 않았습니다. 닫고 다시 여세요.")
        }
        var remaining: MultiAction?
        if let moving {
            guard canUseClipboard,
                  let source = moving.remaining(afterSaving: list, replacing: original, clip: clipboard, in: layout) else {
                return reject("이동할 단계나 목록이 바뀌었습니다. 원본을 유지하고 다시 시도하세요.")
            }
            remaining = source
        }
        guard list != original else {
            status = EditorStatus(kind: .info, text: "다중 동작에 바뀐 내용이 없습니다.")
            return true
        }
        let failure = "다중 동작의 이름과 단계를 확인하세요. 이동할 폴더 안의 키가 이 다중 동작을 쓰면 저장할 수 없습니다."
        let title = moving != nil ? "다중 동작 단계 이동" : (original == nil ? "다중 동작 만들기" : "다중 동작 저장")
        let clip = clipboard
        guard commit(title, failure: failure, stillAllowed: {
            moving == nil || (canUseClipboard && clipboard == clip)
        }, { board in
            try board.saveMulti(list, alsoUpdating: remaining)
            // A saved list can also be used by a key whose link still exists only in a draft.
            if !drafts.isEmpty, case .folder(let folder)? = list.steps.last?.command,
               FolderLinks.panels(leadingTo: folder, in: board, drafts: draftEntries, requireEdge: true).contains(folder) {
                throw BoardError.invalidStructure
            }
        }) else { return false }
        if moving != nil { clipboard = nil }
        let count = layout.multiReferences(to: list.id).count
        let verb = original == nil ? "만들었습니다" : "저장했습니다"
        let scope = count == 0 ? "" : " 연결된 \(count)곳에 모두 적용됩니다."
        status = EditorStatus(kind: .success, text: "‘\(list.name)’ 다중 동작을 \(verb).\(scope)")
        return true
    }

    /// Fails while a saved key still runs it. Unsaved links to it are dropped.
    func deleteMulti(_ id: UUID) {
        guard let list = layout.multi(id), commit("다중 동작 삭제", { try $0.deleteMulti(id) }) else { return }
        status = EditorStatus(kind: .success, text: "‘\(list.name)’ 다중 동작을 삭제했습니다.")
    }

    /// Gives one gesture of the selected key its own copy of the multi-action it runs, in a single save.
    /// Other keys, and the other gesture, keep the original.
    func copyMultiHere(longPress: Bool) {
        guard !readOnly else { return }
        guard !isDirty else {
            _ = reject("먼저 이 키를 저장하거나 되돌린 뒤 다중 동작을 복사하세요.")
            return
        }
        guard var entry = selectedEntry, case .multi(let id)? = longPress ? entry.longAction : entry.action,
              let source = layout.multi(id) else {
            _ = reject("복사할 다중 동작 연결이 없습니다.")
            return
        }
        let slot = key(selection)
        // Step IDs only have to be unique within a list, and shortcuts refer to them.
        var copy = MultiAction(name: Self.copyName(for: source.name, avoiding: layout.multis.map(\.name)),
                               steps: source.steps)
        copy.requiresTargetPreflight = source.requiresTargetPreflight
        if longPress { entry.longAction = .multi(copy.id) } else { entry.action = .multi(copy.id) }
        let saved = commit("다중 동작 복사", input: .replaces(slot)) { next in
            try next.saveMulti(copy)
            try next.set(entry, at: slot.index, on: slot.page)
        }
        if saved { status = EditorStatus(kind: .success, text: "이 키만 쓰는 ‘\(copy.name)’ 다중 동작으로 복사했습니다.") }
    }

    // MARK: Editing

    func chooseKind(_ kind: KeyKind) {
        guard !readOnly, kind != .back, selectedEntry?.kind != .back else { return }
        var updated = draft
        updated.kind = kind
        updated.child = kind == .folder ? selectedEntry?.child : nil
        updated.action = nil
        updated.longAction = nil
        updated.suppressDefaultLong = false
        updated.cancelOverride = nil
        updated.visible = false
        // Only a new key is named, and only where the user has not chosen anything.
        func name(_ title: String, _ symbol: String) {
            guard selectedEntry == nil else { return }
            if !updated.faceBasis.ownsTitle { updated.title = title }
            if !updated.faceBasis.ownsSymbol, !updated.symbol.isEmpty,
               updated.symbol != updated.faceBasis.filledSymbol { updated.symbol = symbol }
        }
        switch kind {
        case .regular: break
        case .folder: name("폴더", "folder.fill")
        case .previous: name("이전", "chevron.left")
        case .next: name("다음", "chevron.right")
        case .back: return
        }
        draft = updated
    }

    /// Empties the draft for read only, and remembers its inputs until the next commit or selection.
    func removeInputs() {
        guard !readOnly else { return }
        let old = draft
        var updated = old
        updated.removeInputs()
        guard updated != old else { return }
        draft = updated
        if old.inputChoice != .readOnly { removedInputs = RemovedInputs(draft: old) }
    }

    /// Undoes `removeInputs` when the user returns to the input mode from before.
    /// Changes made to the title, icon and display since then stay.
    func restoreInputs(of choice: InputChoice) {
        guard !readOnly, let removed = removedInputs, removed.draft.inputChoice == choice else { return }
        let old = removed.draft
        var restored = draft
        restored.kind = old.kind
        restored.child = old.child
        restored.action = old.action
        restored.longAction = old.longAction
        restored.suppressDefaultLong = old.suppressDefaultLong
        restored.cancelOverride = old.cancelOverride
        if old.kind != .regular { restored.visible = old.visible }
        if !removed.keepsPermissions {
            restored.action = Self.restricted(old.action, replacing: nil, visible: false)
            restored.longAction = Self.restricted(old.longAction, replacing: nil, visible: false)
        }
        restored = normalized(restored, replacing: draft)
        // Returning to a folder or page key counts as another key, which withdraws the permission.
        if removed.keepsPermissions {
            restored.display = old.display
            restored.restoreService(of: old)
            restored.homeStatusLocked = old.homeStatusLocked
            restored.longHomeStatusLocked = old.longHomeStatusLocked
            Self.settleHomeStatus(of: &restored, replacing: old)
            restored.settleIcon()
        }
        removedInputs = nil
        storeDraft(restored)
    }

    /// Never lets an edit carry a permission over to another target or to a hidden key.
    private func normalized(_ value: TileDraft, replacing old: TileDraft) -> TileDraft {
        var new = value
        new.settleFace(replacing: old, isSaved: selectedEntry != nil)
        new.action = Self.restricted(value.action, replacing: old.action, visible: value.visible)
        new.longAction = Self.restricted(value.longAction, replacing: old.longAction, visible: value.visible)
        new.display = restrictedDisplay(value, replacing: old)
        if new.kind != old.kind || (new.kind == .regular && !new.visible)
            || new.appBackground?.target != old.appBackground?.target {
            new.appBackground?.showLocked = false
        }
        if new.kind != old.kind || (new.kind == .regular && !new.visible)
            || new.battery?.target == nil || new.battery?.target != old.battery?.target {
            new.battery?.showLocked = false
        }
        renewSuggestions(in: &new, replacing: old)
        if var preset = new.preset {
            if !Self.sameTarget(new.action, old.action) {
                new.suggestTitle(preset.item.title)
                new.faceBasis.presetName = preset.item.title
            }
            preset.item.title = new.presetName(for: preset)
            preset.item.visible = new.visible
            new.preset = preset
        }
        // The preset folder of the previous climate does not belong to the new target.
        if let ha = old.ha, !Self.sameTarget(new.action, old.action),
           new.longAction == old.longAction, opensPresets(of: ha, new.longAction) {
            new.longAction = nil
        }
        // A hold key drops the preset folder too, but that was the default and not a custom choice.
        if new.isHoldKey, let ha = old.ha, opensPresets(of: ha, old.longAction) {
            new.suppressDefaultLong = old.suppressDefaultLong
        }
        // Choosing the saved climate again brings its saved folder back.
        if let ha = new.ha, let saved = selectedEntry, Self.sameTarget(new.action, saved.action),
           !Self.sameTarget(new.action, old.action), new.longAction == nil, !new.suppressDefaultLong,
           opensPresets(of: ha, saved.longAction) {
            new.longAction = saved.longAction
        }
        // A later long press must not inherit the setting of a removed one.
        if !keepsLongPress(new, replacing: selectedEntry) { new.cancelOverride = nil }
        Self.settleHomeStatus(of: &new, replacing: old)
        new.settleService(replacing: old)
        new.settleIcon()
        return new
    }

    /// Showing an entity's own state while locked is a permission for one gesture with one target on a
    /// visible key. It has to be given after the target was chosen, and never follows from another one.
    private static func settleHomeStatus(of new: inout TileDraft, replacing old: TileDraft) {
        let isShown = new.kind == .regular && new.visible
        new.homeStatusLocked = new.homeStatusLocked && isShown && sameTarget(new.action, old.action)
        new.longHomeStatusLocked = new.longHomeStatusLocked && isShown && sameTarget(new.longAction, old.longAction)
    }

    /// Showing the value while locked is a permission for exactly one source on a visible key.
    /// It has to be given after the source was chosen.
    private func restrictedDisplay(_ new: TileDraft, replacing old: TileDraft) -> KeyDisplay? {
        guard var display = new.display else { return nil }
        let isShown = new.kind != .regular || new.visible
        let isSameSource = new.kind == old.kind && old.display?.hasSameSource(as: display) == true
        display.showLocked = display.showLocked && isShown && isSameSource
        return display
    }

    private static func restricted(_ action: KeyAction?, replacing old: KeyAction?, visible: Bool) -> KeyAction? {
        switch action {
        case .ha(let binding)?:
            var isRetargeted = false
            if case .ha? = old { isRetargeted = !sameTarget(action, old) }
            // Presets are keys of their own, so an embedded copy is never kept.
            return .ha(HABinding(serverID: binding.serverID, entityID: binding.entityID,
                                 controlLocked: binding.controlLocked && visible && !isRetargeted,
                                 power: binding.power))
        case .preset(var preset)?:
            var isRetargeted = false
            if case .preset? = old { isRetargeted = !sameTarget(action, old) }
            preset.item.controlLocked = preset.item.controlLocked && visible && !isRetargeted
            return .preset(preset)
        case .discord(var binding)?:
            if !visible { binding.muteWhileLocked = false }
            return .discord(binding)
        case .quota(var binding)?:
            var isRetargeted = false
            if case .quota(let previous)? = old { isRetargeted = previous.target != binding.target }
            binding.allowLocked = binding.allowLocked && visible && !isRetargeted
            return .quota(binding)
        default:
            return action
        }
    }

    /// Compares only which Home Assistant entity is controlled.
    private static func sameTarget(_ first: KeyAction?, _ second: KeyAction?) -> Bool {
        switch (first, second) {
        case (.ha(let a)?, .ha(let b)?):
            return a.serverID == b.serverID && a.entityID == b.entityID
        case (.preset(let a)?, .preset(let b)?):
            return a.serverID == b.serverID && a.climateID == b.climateID && a.item.entityID == b.item.entityID
        default:
            return false
        }
    }

    /// Whether the action opens a preset folder of this climate.
    private func opensPresets(of ha: HABinding, _ action: KeyAction?) -> Bool {
        guard case .folder(let id)? = action, let source = layout.climateSource(id) else { return false }
        return source.serverID == ha.serverID && source.entityID == ha.entityID
    }

    func saveDraft() {
        guard canSave else { return }
        let slot = key(selection)
        guard incompleteSlot != slot else {
            _ = rejectIncomplete(slot)
            return
        }
        dropPendingSave()
        let current = draft
        if mixesHoldAndLong(current) {
            _ = reject(Self.holdMessage)
            return
        }
        save([KeySave(slot: slot, draft: current)])
    }

    /// Saves the unsaved input of every page and folder at once, or none of it. False while anything
    /// is left unsaved, also when only the new timing still has to be confirmed.
    @discardableResult
    func saveAll() -> Bool {
        guard diagnostic == nil, pendingSave == nil, timingComparison == nil, historyWarning == nil else { return false }
        guard !drafts.isEmpty || incompleteSlot != nil else { return true }
        guard !readOnly else {
            if isProtected {
                status = protectedStatus
                return false
            }
            return reject("잠금 미리보기에서는 저장할 수 없습니다. ‘배치 편집’으로 돌아가세요.")
        }
        if let incompleteSlot { return rejectIncomplete(incompleteSlot) }

        if let problem = firstProblem {
            reveal(problem.slot)
            return reject("\(location(problem.slot)): \(problem.reason) 아무 키도 저장하지 않았습니다.")
        }
        return save(allSaves, isAll: true)
    }

    private struct PreviewFailure: LocalizedError {
        let errorDescription: String?
    }

    /// The board that `saveAll` would write, including a switch to common timing it would ask about.
    /// Only reads the model, so nothing is saved, asked or shown, and also works in the locked preview.
    func lockPreviewDraft() throws -> Board {
        guard !isProtected else { throw PreviewFailure(errorDescription: protectedStatus.text) }
        if let incompleteSlot { throw PreviewFailure(errorDescription: incompleteText(incompleteSlot)) }
        if let problem = firstProblem {
            throw PreviewFailure(errorDescription: "\(location(problem.slot)): \(problem.reason)")
        }
        let saves = allSaves
        do {
            return try stage(saves, switchingTiming: !savesNeedingTiming(saves).isEmpty).last?.after ?? layout
        } catch {
            let failure = error as? StageFailure
            let text = Self.message(for: failure?.cause ?? error)
            throw PreviewFailure(errorDescription: failure.map { "\(location($0.slot)): \(text)" } ?? text)
        }
    }

    /// All unsaved input in the order it is saved. The key edited last is saved last, so it is also the
    /// first one to be undone.
    private var allSaves: [KeySave] {
        let saves = ordered(Set(drafts.keys)).compactMap { slot in
            drafts[slot].map { KeySave(slot: slot, draft: $0) }
        }
        return saves.enumerated().sorted { first, second in
            (history.lastEdit(of: first.element.slot), first.offset)
                < (history.lastEdit(of: second.element.slot), second.offset)
        }.map { $0.element }
    }

    /// The first key, in the order of the board, whose input cannot be saved, and why.
    private var firstProblem: (slot: SlotKey, reason: String)? {
        for slot in ordered(Set(drafts.keys)) {
            guard let draft = drafts[slot] else { continue }
            if mixesHoldAndLong(draft) { return (slot, Self.holdMessage) }
            if !isReady(draft, at: slot) { return (slot, blockReason(of: draft, at: slot)) }
        }
        return nil
    }

    /// `saveBlock` explains the selected key only, so a model of its own selects this one. It gets the
    /// board from memory and never uses the store.
    private func blockReason(of draft: TileDraft, at slot: SlotKey) -> String {
        let board = layout
        let probe = EditorModel(store: store, load: { board })
        probe.page = slot.page
        probe.selection = slot.index
        probe.drafts = [slot: draft]
        return probe.saveBlock(awaitsAction: false)?.text ?? "설정을 확인하세요."
    }

    private static let holdMessage = "누르는 동안만 적용되는 Discord 키에는 길게 동작을 함께 쓸 수 없습니다."

    private func mixesHoldAndLong(_ draft: TileDraft) -> Bool {
        draft.kind == .regular && draft.discord?.action.temporary == true && draft.longAction != nil
    }

    private func rejectIncomplete(_ slot: SlotKey) -> Bool {
        reject(incompleteText(slot))
    }

    private func incompleteText(_ slot: SlotKey) -> String {
        "\(location(slot)): 고르던 동작을 마저 정하거나 되돌린 뒤 저장하세요."
    }

    /// The keys that make a board with the old delays switch to common timing.
    private func savesNeedingTiming(_ saves: [KeySave]) -> [KeySave] {
        layout.usesCommonTiming ? [] : saves.filter {
            needsCommonTiming($0.draft, replacing: layout.slots($0.slot.page)[$0.slot.index])
        }
    }

    /// Asks for consent first if the board has to switch to common timing.
    @discardableResult
    private func save(_ saves: [KeySave], isAll: Bool = false) -> Bool {
        let timed = savesNeedingTiming(saves)
        guard let steps = staged(saves, switchingTiming: !timed.isEmpty, isAll: isAll) else { return false }
        guard let shown = timed.last, let next = steps.last?.after else { return write(steps) }
        pendingSave = PendingSave(saves: saves, board: layout)
        timingComparison = comparison(for: shown.slot, saving: next, with: saves)
        status = EditorStatus(kind: .info, text: "바뀌는 누르기 시간을 확인하세요. 아직 저장하지 않았습니다.")
        return false
    }

    /// Compares in full for one key, and names the others that are saved with it.
    private func comparison(for slot: SlotKey, saving next: Board, with saves: [KeySave]) -> String {
        let text = TimingComparison.text(board: layout, saving: next, at: slot.index, on: slot.page)
        let others = saves.map(\.slot).filter { $0 != slot }
        guard !others.isEmpty else { return text }
        let lines = others.map { other in
            let entry = next.slots(other.page)[other.index]
            let note = entry?.cancelOverride.map { " · 초과 취소: 이 키만 \($0 ? "사용" : "사용 안 함")" } ?? ""
            return "\(location(other)) ‘\(entry?.tile.listName ?? "")’\(note)"
        }
        return "\(text)\n\n함께 저장할 키 \(others.count)개\n\n\(lines.joined(separator: "\n"))"
    }

    /// What came of accepting the new timing.
    enum TimingConfirmation {
        case saved
        /// The comparison no longer fits the input, so the timing has to be compared again.
        case outdated
        /// The save failed or was cancelled, as `status` tells. Comparing again would not help.
        case stopped
    }

    /// Saves the reviewed drafts together with the switch to common timing.
    @discardableResult
    func confirmTimingChange() -> TimingConfirmation {
        guard let pending = pendingSave else { return .outdated }
        dropPendingSave()
        guard !readOnly, pending.board == layout, pending.saves.allSatisfy({ drafts[$0.slot] == $0.draft }) else {
            _ = reject("확인하는 동안 내용이 바뀌어 저장하지 않았습니다. 다시 저장하세요.")
            return .outdated
        }
        guard let steps = staged(pending.saves, switchingTiming: true, isAll: pending.saves.count > 1),
              write(steps) else { return .stopped }
        return .saved
    }

    /// The draft stays unsaved.
    func cancelTimingChange() {
        guard pendingSave != nil || timingComparison != nil else { return }
        dropPendingSave()
        status = EditorStatus(kind: .info, text: "저장을 취소했습니다. 입력한 내용은 그대로 있습니다.")
    }

    private func dropPendingSave() {
        pendingSave = nil
        if timingComparison != nil { timingComparison = nil }
    }

    /// Whether a board with the old delays must switch before this key can work as entered.
    private func needsCommonTiming(_ draft: TileDraft, replacing old: Entry?) -> Bool {
        if hasCustomLong(draft) { return true }
        guard keepsLongPress(draft, replacing: old) else { return false }
        // The old delays ignore the key's own cancellation setting.
        return draft.cancelOverride != old.flatMap { TileDraft(entry: $0).cancelOverride }
    }

    /// Whether the key has a long press once saved, including defaults that saving fills in.
    private func keepsLongPress(_ draft: TileDraft, replacing old: Entry?) -> Bool {
        let resolved = resolvingDefaultLong(draft, replacing: old)
        return resolved.entry.hasLongPress || climateNeedingFolder(resolved, replacing: old) != nil
    }

    /// The preset folder of a climate key already had its own delay before common timing.
    private func hasCustomLong(_ draft: TileDraft) -> Bool {
        guard draft.kind == .regular, let action = draft.longAction else { return false }
        return !(draft.ha.map { opensPresets(of: $0, action) } ?? false)
    }

    /// The default of an unchanged climate is the preset folder it already opens.
    private func resolvingDefaultLong(_ draft: TileDraft, replacing old: Entry?) -> TileDraft {
        guard let ha = defaultLongClimate(draft), Self.sameTarget(old?.action, draft.action),
              opensPresets(of: ha, old?.longAction) else { return draft }
        var resolved = draft
        resolved.longAction = old?.longAction
        return resolved
    }

    /// Stores the draft in a copy of `layout`, with the preset folder it needs.
    private func apply(_ draft: TileDraft, at slot: SlotKey, switchingTiming: Bool, to board: inout Board) throws {
        let old = board.slots(slot.page)[slot.index]
        let resolved = resolvingDefaultLong(draft, replacing: old)
        var entry = resolved.entry
        if let climate = climateNeedingFolder(resolved, replacing: old) {
            entry.longAction = .folder(try board.createFolder(name: entry.tile.firstCaption ?? "에어컨",
                                                                climate: climate))
        }
        if !entry.hasLongPress { entry.cancelOverride = nil }
        // Read from the saved key, so older input never brings back an issue that was resolved.
        if entry.kind == .regular, entry.action == nil, entry.longAction == nil {
            entry.importIssue = old?.importIssue
            entry.importDraft = old?.importDraft
        }
        if switchingTiming { board.usesCommonTiming = true }
        try board.set(entry, at: slot.index, on: slot.page)
    }

    /// Applies the drafts one after another to copies of the board, and explains why if that fails.
    private func staged(_ saves: [KeySave], switchingTiming: Bool, isAll: Bool) -> [StagedSave]? {
        do {
            return try stage(saves, switchingTiming: switchingTiming)
        } catch {
            let failure = error as? StageFailure
            var text = Self.message(for: failure?.cause ?? error)
            if isAll, let slot = failure?.slot {
                reveal(slot)
                text = "\(location(slot)): \(text) 아무 키도 저장하지 않았습니다."
            }
            status = EditorStatus(kind: .failure, text: text)
            return nil
        }
    }

    /// Keeps the given order, except that a key which only fits after another one waits for it.
    private func stage(_ saves: [KeySave], switchingTiming: Bool) throws -> [StagedSave] {
        var waiting = saves, board = layout
        var steps: [StagedSave] = []
        while !waiting.isEmpty {
            var failure: StageFailure?
            var fitting: (position: Int, board: Board)?
            for (position, save) in waiting.enumerated() {
                var next = board
                do {
                    try apply(save.draft, at: save.slot, switchingTiming: switchingTiming, to: &next)
                    // A page may be without visible keys only until the next key of the same save. Done for
                    // every step, so that undoing a later one does not switch the page off again.
                    try next.keepLockedPages(of: layout)
                    fitting = (position, next)
                    break
                } catch {
                    failure = failure ?? StageFailure(slot: save.slot, cause: error)
                }
            }
            guard let applied = fitting else {
                if let failure { throw failure }
                break
            }
            let previous = board
            board = applied.board
            steps.append(StagedSave(slot: waiting.remove(at: applied.position).slot, before: previous, after: board))
            // Saved one by one, the first key could withdraw a permission from the next one as well.
            for index in waiting.indices {
                let save = waiting[index]
                waiting[index].draft = Self.settled(save.draft, at: save.slot, from: previous, to: board) ?? save.draft
            }
        }
        return steps
    }

    /// Saves all steps at once. Each of them can be undone on its own, without its unsaved input.
    @discardableResult
    private func write(_ steps: [StagedSave]) -> Bool {
        guard let first = steps.first, let last = steps.last,
              allowsExposure(of: last.after), persist(last.after) else { return false }
        let wasOccupied = layout.slots(first.slot.page)[first.slot.index] != nil
        let input = drafts
        publish(last.after)
        for step in steps {
            drafts[step.slot] = nil
            history.removeDrafts(at: step.slot)
        }
        let saved = Set(steps.map(\.slot))
        let effects = draftChanges(since: input).filter { !saved.contains($0.key) }
        history.dropRedo()
        for step in steps where step.before != step.after {
            var change = EditorHistory.BoardChange(before: step.before, after: step.after, slot: step.slot)
            if step.slot == last.slot { change.drafts = effects }
            history.record("\(step.slot.index + 1)번 키 저장", .board(change))
        }
        let text = steps.count > 1 ? "키 \(steps.count)개를 모두 저장했습니다."
            : "\(first.slot.index + 1)번 키를 \(wasOccupied ? "저장했습니다" : "추가했습니다")."
        status = EditorStatus(kind: .success, text: text)
        return true
    }

    /// The climate of a key whose long press is left at the default.
    private func defaultLongClimate(_ draft: TileDraft) -> HABinding? {
        guard draft.kind == .regular, draft.longAction == nil, !draft.suppressDefaultLong else { return nil }
        return draft.climateBinding
    }

    /// A newly chosen climate opens its presets by default, and so does a saved one whose long press
    /// was changed back to the default. A climate saved without either never gets a folder unasked.
    private func climateNeedingFolder(_ draft: TileDraft, replacing old: Entry?) -> HABinding? {
        guard let ha = defaultLongClimate(draft),
              !Self.sameTarget(old?.action, draft.action)
                || old?.longAction != nil || old?.suppressDefaultLong == true else { return nil }
        return HABinding(serverID: ha.serverID, entityID: ha.entityID)
    }

    func clearSelection() {
        guard canClear else { return }
        let slot = key(selection)
        let saved = commit("\(slot.index + 1)번 키 비우기", input: .discards(slot)) { next in
            try next.set(nil, at: slot.index, on: slot.page)
        }
        guard saved else { return }
        incompleteSlot = nil
        status = EditorStatus(kind: .success, text: "\(slot.index + 1)번 키를 비웠습니다.")
    }

    func revertDraft() {
        guard !readOnly else { return }
        removedInputs = nil
        incompleteSlot = nil
        let slot = key(selection)
        setDraft(nil, at: slot, title: "\(slot.index + 1)번 키 입력 취소")
    }

    /// Reads the board again and gives up all unsaved input, including preserved input.
    func reload() {
        switch Self.read(load) {
        case .loaded(let saved):
            replaceLayout(saved, message: "저장된 배치를 다시 불러왔습니다.")
        case .failed(let failure):
            block(failure)
        }
    }

    /// How many keys have input that waits for the board to become readable again.
    var preservedInputCount: Int { preservedInput?.drafts.count ?? 0 }

    /// Tries to leave the blocked state without giving up preserved input.
    func retryLoad() {
        guard diagnostic != nil else { return }
        guard let input = preservedInput else { return reload() }
        switch Self.read(load) {
        case .loaded(let saved):
            restore(input, isCurrent: saved == input.board)
        case .failed(let failure):
            block(failure, keeping: input)
        }
    }

    /// Brings preserved input back with its own board. If the file now holds another board, this is
    /// the same conflict as any other outside change: nothing can be saved until the user reloads.
    private func restore(_ input: PreservedInput, isCurrent: Bool) {
        replaceLayout(input.board, drafts: input.drafts, isProtected: !isCurrent, status: isCurrent
            ? EditorStatus(kind: .info, text: "배치를 다시 불러오고 저장하지 않은 입력 \(input.drafts.count)곳을 되살렸습니다.")
            : Self.conflictStatus)
    }

    // MARK: Undo and redo

    /// What undo would take back, or nil while it is unavailable.
    var undoTitle: String? { canTravel ? history.nextUndo?.title : nil }
    var redoTitle: String? { canTravel ? history.nextRedo?.title : nil }

    private var canTravel: Bool {
        !readOnly && pendingSave == nil && timingComparison == nil && historyWarning == nil
            && historyTargetCheck == nil && !isConfirmingExposure
    }

    /// Takes back the last change of unsaved input, or else the last saved edit. Never runs or reverses
    /// what a key did.
    func undo() { travel(isUndo: true) }

    func redo() { travel(isUndo: false) }

    func confirmHistory() {
        guard historyWarning != nil, let pending = pendingHistory else { return dropPendingHistory() }
        dropPendingHistory()
        let step = pending.isUndo ? history.nextUndo : history.nextRedo
        guard step?.serial == pending.serial, pending.board == layout, pending.drafts == drafts else {
            _ = reject("확인하는 동안 내용이 바뀌어 적용하지 않았습니다. 다시 시도하세요.")
            return
        }
        travel(isUndo: pending.isUndo, confirmed: pending)
    }

    func cancelHistory() {
        guard pendingHistory != nil || historyWarning != nil else { return }
        dropPendingHistory()
        status = EditorStatus(kind: .info, text: "취소했습니다. 배치와 입력은 그대로입니다.")
    }

    private func dropPendingHistory() {
        historyTargetCheck?.cancel()
        historyTargetCheck = nil
        pendingHistory = nil
        if historyWarning != nil { historyWarning = nil }
    }

    /// Only probe the board that would return. Never replay any command. Re-check after
    /// a confirmation too, so accepting a warning cannot authorize another target.
    private func checkHistoryTargets(_ board: Board, step: EditorHistory.Step, isUndo: Bool, confirmed: PendingHistory?) {
        let pending = PendingHistory(isUndo: isUndo, serial: step.serial, board: layout, drafts: drafts)
        pendingHistory = pending
        let incomplete = incompleteSlot
        historyTargetCheck = Task { [weak self] in
            let targets = await Task.detached(priority: .userInitiated) {
                BackupTargetCheck.warnings(in: board)
            }.value
            guard let self, !Task.isCancelled else { return }
            historyTargetCheck = nil
            pendingHistory = nil
            let next = isUndo ? history.nextUndo : history.nextRedo
            guard next?.serial == pending.serial, layout == pending.board, drafts == pending.drafts,
                  incomplete == incompleteSlot, confirmed == nil || confirmed?.targets == targets else {
                _ = reject("확인하는 동안 배치나 실행 대상이 바뀌어 적용하지 않았습니다. 다시 시도하세요.")
                return
            }
            travel(isUndo: isUndo, confirmed: confirmed, checked: targets)
        }
    }

    private func travel(isUndo: Bool, confirmed: PendingHistory? = nil, checked: [String]? = nil) {
        let isConfirmed = confirmed != nil
        guard canTravel else {
            if isProtected { status = protectedStatus }
            return
        }
        guard let step = isUndo ? history.nextUndo : history.nextRedo else { return }
        let target: SlotKey?
        switch step.change {
        case .draft(let slot, let change):
            let (current, restored) = isUndo ? (change.after, change.before) : (change.before, change.after)
            guard layout.contains(slot.page), drafts[slot] == current else {
                if isUndo { history.removeDrafts(at: slot) } else { history.dropRedo() }
                _ = reject("그사이 입력이 바뀌어 적용하지 않았습니다.")
                return
            }
            if !isConfirmed, let restored, widensLock(restored, replacing: current, stored: storedEntry(slot, in: layout)) {
                return askForHistory(step, isUndo: isUndo, widening: [slot.page], in: layout)
            }
            drafts[slot] = restored
            target = slot
        case .board(let change):
            let (current, restored) = isUndo ? (change.after, change.before) : (change.before, change.after)
            guard layout == current else {
                history = EditorHistory()
                _ = reject("배치가 바뀌어 이전 단계를 적용할 수 없습니다.")
                return
            }
            let input = restoredInput(change, isUndo: isUndo)
            // Unsaved input is never dropped just because its page or link would be gone.
            let blocked = input.filter {
                Self.missesTarget($0.value, at: $0.key, in: restored) && !Self.missesTarget($0.value, at: $0.key, in: layout)
            }
            if let slot = ordered(Set(blocked.keys)).first {
                _ = reject("\(location(slot))의 저장하지 않은 입력이 필요로 하는 항목입니다. 먼저 저장하거나 되돌리세요.")
                return
            }
            if let slot = incompleteSlot, !restored.contains(slot.page) {
                _ = reject("\(location(slot))에서 고르던 동작이 있습니다. 먼저 정하거나 되돌리세요.")
                return
            }
            if change.isRestore, checked == nil, restored.hasHistoryDiskTargets {
                return checkHistoryTargets(restored, step: step, isUndo: isUndo, confirmed: confirmed)
            }
            if !isConfirmed {
                let widened = widenedPanels(change, to: restored, isUndo: isUndo)
                let targets = checked ?? []
                if !widened.isEmpty || !targets.isEmpty {
                    return askForHistory(step, isUndo: isUndo, widening: widened, in: restored, targets: targets)
                }
            }
            guard persist(restored) else { return }
            drafts = input
            publish(restored)
            target = isUndo ? change.slot : change.destination ?? change.slot
        }
        if isUndo { history.finishUndo() } else { history.finishRedo() }
        removedInputs = nil
        incompleteSlot = nil
        if let target { reveal(target) }
        slotRevision += 1
        status = EditorStatus(kind: .success, text: "\(isUndo ? "실행 취소" : "다시 실행"): \(step.title)")
    }

    /// Names the pages and folders where `board` would allow more.
    private func askForHistory(_ step: EditorHistory.Step, isUndo: Bool, widening panels: Set<UUID>,
                               in board: Board, targets: [String] = []) {
        pendingHistory = PendingHistory(isUndo: isUndo, serial: step.serial, targets: targets, board: layout, drafts: drafts)
        var lines = ["‘\(step.title)’ 단계를 \(isUndo ? "되돌리면" : "다시 실행하면") 다음 사항이 적용됩니다."]
        if !panels.isEmpty {
            let labels = (board.pages + board.folderIDs).filter { panels.contains($0) }.map { Self.label(for: $0, in: board) }
            lines.append("잠금 중에 보이거나 쓸 수 있는 항목이 늘어날 수 있습니다.")
            lines.append("대상: \(labels.joined(separator: ", "))")
        }
        lines += targets
        lines.append("계속할까요?")
        historyWarning = lines.joined(separator: "\n")
    }

    /// The unsaved input that belongs to the other side of a saved edit. Newer input stays.
    private func restoredInput(_ change: EditorHistory.BoardChange, isUndo: Bool) -> [SlotKey: TileDraft] {
        var input = drafts
        func exchange() {
            guard let first = change.slot, let second = change.destination else { return }
            let moved = input[first]
            input[first] = input[second]
            input[second] = moved
        }
        if isUndo { exchange() }
        for (slot, draft) in change.drafts {
            let (current, restored) = isUndo ? (draft.after, draft.before) : (draft.before, draft.after)
            if input[slot] == current { input[slot] = restored }
        }
        if !isUndo { exchange() }
        return input
    }

    private func storedEntry(_ slot: SlotKey, in board: Board) -> Entry? {
        board.slots(slot.page)[slot.index]
    }

    /// Whether input would get a permission that neither the input it replaces nor the saved key has.
    private func widensLock(_ draft: TileDraft, replacing current: TileDraft?, stored: Entry?) -> Bool {
        let known = [current?.entry, stored].compactMap { $0 }.reduce(LockGrants()) { $0.union(LockGrants($1)) }
        return LockGrants(draft.entry).exceeds(known)
    }

    /// Where a saved step or the input that returns with it would allow more while locked.
    private func widenedPanels(_ change: EditorHistory.BoardChange, to board: Board, isUndo: Bool) -> Set<UUID> {
        var panels = exposure(in: board, checking: change.pastedSlots)
        for (slot, draft) in change.drafts {
            let (current, restored) = isUndo ? (draft.after, draft.before) : (draft.before, draft.after)
            if let restored, widensLock(restored, replacing: current, stored: storedEntry(slot, in: board)) {
                panels.insert(slot.page)
            }
        }
        return panels
    }

    // MARK: Drag and drop

    func dragPayload(for index: Int) -> String {
        "coladeck-key/\(dragNonce)/\(profile.rawValue)/\(page)/\(index)"
    }

    /// Moves a key to an empty slot, or lets two keys trade places. Unsaved input goes with its key,
    /// and Back stays where it is.
    func acceptDrop(_ items: [String], at destination: Int) -> Bool {
        guard !readOnly else {
            if isProtected { status = protectedStatus }
            return false
        }
        guard isSlot(destination), items.count == 1, let source = sourceIndex(for: items[0]) else {
            return reject("만료되었거나 외부에서 온 항목은 놓을 수 없습니다.")
        }
        guard source != destination else { return false }
        guard tile(at: source) != nil else {
            return reject("빈 키는 옮길 수 없습니다.")
        }
        let swaps = tile(at: destination) != nil
        guard slots[source]?.kind != .back, slots[destination]?.kind != .back else {
            return reject("뒤로 키는 옮길 수 없습니다.")
        }
        guard swaps || !hasDraft(at: destination) else {
            return reject("\(destination + 1)번 칸에 저장하지 않은 입력이 있습니다.")
        }

        let from = key(source), to = key(destination)
        let title = swaps ? "\(source + 1)번·\(destination + 1)번 키 교환" : "\(source + 1)번 키 이동"
        let review = grid == .d200 && max(source, destination) == grid.keyCount ? [from, to] : []
        let saved = commit(title, input: .exchanges(from, to), pastedSlots: review) { next in
            if swaps {
                try next.swapSlots(source, destination, on: from.page)
            } else {
                try next.move(from: source, to: destination, on: from.page)
            }
        }
        guard saved else { return false }

        incompleteSlot = nil
        selection = destination
        slotRevision += 1
        status = EditorStatus(
            kind: .success,
            text: swaps ? "\(source + 1)번 키와 \(destination + 1)번 키를 서로 바꿨습니다."
                : "\(source + 1)번 키를 \(destination + 1)번으로 옮겼습니다."
        )
        return true
    }

    /// Only an exact match with a payload issued for the current state is accepted.
    private func sourceIndex(for payload: String) -> Int? {
        (0..<DeckSpec.slotCount).first { dragPayload(for: $0) == payload }
    }

    private func reject(_ message: String) -> Bool {
        status = EditorStatus(kind: .warning, text: message)
        return false
    }

    // MARK: Persistence

    /// Applies a change to a copy and publishes it only after the save succeeds.
    /// `failure` replaces the general message if the board refuses the change.
    /// The change can be undone as one step, unless it has no title.
    /// With `isReviewed`, the user already confirmed which pages it opens to the lock screen.
    private func commit(_ title: String?, failure: String? = nil, input effect: InputEffect = .none,
                        isReviewed: Bool = false, isRestore: Bool = false, pastedSlots: [SlotKey] = [],
                        stillAllowed: () -> Bool = { true }, _ change: (inout Board) throws -> Void) -> Bool {
        guard !readOnly else {
            if isProtected { status = protectedStatus }
            return false
        }

        var next = layout
        do {
            try change(&next)
        } catch BoardError.duplicatePageName {
            return reject("이미 사용 중인 페이지 이름입니다. 다른 이름을 입력하세요.")
        } catch BoardError.reservedPageName {
            return reject("‘페이지 1’ 같은 이름은 자동 번호로 사용합니다. 번호로 표시하려면 이름을 비우세요.")
        } catch {
            status = EditorStatus(kind: .failure, text: failure ?? Self.message(for: error))
            return false
        }
        guard isReviewed || allowsExposure(of: next, checking: pastedSlots) else { return false }
        guard stillAllowed() else { return reject(Self.lockedSessionText) }
        guard persist(next) else { return false }

        let previous = layout, input = drafts, shown = key(selection)
        publish(next)
        var step = EditorHistory.BoardChange(before: previous, after: next, isRestore: isRestore)
        step.pastedSlots = pastedSlots
        step.drafts = draftChanges(since: input)
        // Undo and redo show a single page again once it is back.
        let changedPages = Set(previous.pages).symmetricDifference(next.pages)
        if changedPages.count == 1, let id = changedPages.first {
            step.slot = id == shown.page ? shown : SlotKey(page: id, index: 0)
        }
        switch effect {
        case .none:
            break
        case .replaces(let slot):
            step.slot = slot
            history.removeDrafts(at: slot)
        case .permits(let slot, let changed):
            step.slot = slot
            for slot in changed { history.removeDrafts(at: slot) }
        case .discards(let slot):
            step.slot = slot
            step.drafts[slot] = input[slot].map { EditorHistory.DraftChange(before: $0, after: nil) }
            drafts[slot] = nil
            history.removeDrafts(at: slot)
        case .exchanges(let first, let second):
            step.slot = first
            step.destination = second
            let moved = drafts[first]
            drafts[first] = drafts[second]
            drafts[second] = moved
            history.exchangeDrafts(first, second)
        }
        if let title, previous != next { history.record(title, .board(step)) }
        return true
    }

    /// How the last saved edit changed the unsaved input.
    private func draftChanges(since input: [SlotKey: TileDraft]) -> [SlotKey: EditorHistory.DraftChange] {
        var changes: [SlotKey: EditorHistory.DraftChange] = [:]
        for (slot, before) in input where drafts[slot] != before {
            changes[slot] = EditorHistory.DraftChange(before: before, after: drafts[slot])
        }
        return changes
    }

    /// Saves a board over the current one, only if the file still holds the current one.
    private func persist(_ next: Board) -> Bool {
        do {
            try store.save(next, replacing: layout)
            onStored?(next)
            return true
        } catch {
            // Only inspect again on failure. The store verified the snapshot under its writer lock.
            switch Self.read(load) {
            case .failed(let failure):
                block(failure, keeping: drafts.isEmpty ? nil : PreservedInput(board: layout, drafts: drafts))
            case .loaded(let current) where current == layout:
                status = EditorStatus(kind: .failure, text: "저장하지 못했습니다. 이전 배치를 유지합니다.")
            case .loaded:
                isProtected = true
                status = Self.conflictStatus
            }
            return false
        }
    }

    /// Shows a board that was just saved.
    private func publish(_ next: Board) {
        let previous = layout
        dropPendingHistory()
        layout = next
        removeStaleDrafts(replacing: previous)
        rotateDragNonce()
        revalidatePath()
    }

    private static func message(for error: any Error) -> String {
        switch error {
        case is HABindingError:
            return "HA 기기, 프리셋 이름과 잠금 권한을 확인하세요."
        case BoardError.folderInUse:
            return "아직 이 폴더를 여는 키나 다중 동작이 있습니다. 연결을 먼저 해제하세요."
        case BoardError.multiInUse:
            return "아직 이 다중 동작을 쓰는 키가 있습니다. 연결을 먼저 해제하세요."
        case BoardError.panelLimitExceeded:
            return "페이지와 폴더를 더 만들 수 없습니다."
        case BoardError.depthLimitExceeded:
            return "폴더를 이보다 깊게 연결할 수 없습니다."
        case BoardError.protectedBackKey:
            return "뒤로 키는 바꾸거나 비울 수 없습니다."
        case DeckError.invalidTitle:
            return "이름을 확인하세요. 비어 있거나 너무 깁니다."
        case DeckError.emptyTile:
            return "이름과 아이콘 중 하나는 있어야 합니다."
        case BoardStoreError.tooLarge:
            return "보드가 허용된 크기를 넘었습니다."
        default:
            return "변경할 수 없습니다. 키 동작과 폴더 연결을 확인하세요. 폴더 안에서 같은 폴더로 돌아가는 연결은 만들 수 없습니다."
        }
    }

    /// Whether `Board` shows folder keys that open this folder while locked.
    static func showsFolderKey(for id: UUID, in board: Board) -> Bool {
        board.climateSource(id) == nil && board.activeSlots(id).contains {
            $0?.visible == true && ($0?.kind == .regular || $0?.kind == .folder)
        }
    }

    /// A draft can now point to a different folder. Withdraw a grant from the saved
    /// folder only if it was carried over for that same display or background target.
    private static func lostFolderPermissions(_ draft: TileDraft, at slot: SlotKey,
                                              from previous: Board, to next: Board)
        -> (display: Bool, background: Bool, battery: Bool) {
        guard draft.kind == .folder,
              draft.serviceLocked || draft.display?.showLocked == true || draft.appBackground?.showLocked == true
                || draft.battery?.showLocked == true
        else { return (false, false, false) }
        func hidden(_ id: UUID?) -> Bool {
            guard let id else { return false }
            return showsFolderKey(for: id, in: previous) && !showsFolderKey(for: id, in: next)
        }
        if hidden(draft.child) { return (true, true, true) }
        guard let saved = previous.slots(slot.page)[slot.index], saved.child != draft.child,
              hidden(saved.child) else { return (false, false, false) }
        let inheritedDisplay = draft.display == nil ? saved.serviceLocked == true : saved.display == draft.display
        let inheritedBackground = saved.appBackground?.showLocked == true
            && saved.appBackground?.target == draft.appBackground?.target
        let inheritedBattery = saved.battery?.showLocked == true && saved.battery?.target == draft.battery?.target
        return (inheritedDisplay, inheritedBackground, inheritedBattery)
    }

    private static func isMissing(_ action: KeyAction?, in board: Board) -> Bool {
        switch action {
        case .folder(let id)?: return !board.contains(id)
        case .multi(let id)?: return board.multi(id) == nil
        default: return false
        }
    }

    /// Whether the board lacks the page of this input, or something the input links to.
    private static func missesTarget(_ draft: TileDraft, at slot: SlotKey, in board: Board) -> Bool {
        !board.contains(slot.page) || !(draft.child.map(board.contains) ?? true)
            || isMissing(draft.action, in: board) || isMissing(draft.longAction, in: board)
    }

    /// Drops input for removed panels, and links to removed folders or multi-actions and withdrawn
    /// permissions in the remaining input. Earlier input that could be undone is treated the same.
    private func removeStaleDrafts(replacing previous: Board) {
        let next = layout
        for (slot, draft) in drafts {
            let updated = Self.settled(draft, at: slot, from: previous, to: next)
            if updated != draft { drafts[slot] = updated }
        }
        history.settleDrafts(in: next) { Self.settled($1, at: $0, from: previous, to: next) }
    }

    /// Input after another edit was saved, or nil if its key cannot be there anymore.
    private static func settled(_ draft: TileDraft, at slot: SlotKey,
                                from previous: Board, to next: Board) -> TileDraft? {
        guard next.contains(slot.page), draft.child.map(next.contains) ?? true else { return nil }
        var updated = draft
        if isMissing(draft.action, in: next) { updated.action = nil }
        if isMissing(draft.longAction, in: next) {
            // Falls back to the saved choice, so no default folder is added in its place.
            if let saved = next.slots(slot.page)[slot.index],
               saved.action == draft.action || sameTarget(saved.action, draft.action) {
                updated.longAction = saved.longAction
                updated.suppressDefaultLong = saved.suppressDefaultLong
                updated.cancelOverride = TileDraft(entry: saved).cancelOverride
            } else {
                updated.longAction = nil
                updated.suppressDefaultLong = updated.hasBuiltInLong
                updated.cancelOverride = nil
            }
        }
        let lost = lostFolderPermissions(draft, at: slot, from: previous, to: next)
        if lost.display {
            updated.serviceLocked = false
            updated.display?.showLocked = false
        }
        if lost.background { updated.appBackground?.showLocked = false }
        if lost.battery { updated.battery?.showLocked = false }
        guard updated != draft else { return draft }
        updated.settleService(replacing: draft)
        return updated
    }

    /// Steps from before no longer fit a board that was read again.
    private func forgetHistory() {
        dropPendingHistory()
        history = EditorHistory()
        incompleteSlot = nil
    }

    private func replaceLayout(_ newLayout: Board, message: String) {
        replaceLayout(newLayout, drafts: [:], isProtected: false, status: EditorStatus(kind: .info, text: message))
    }

    private func replaceLayout(_ newLayout: Board, drafts newDrafts: [SlotKey: TileDraft], isProtected protects: Bool,
                               status newStatus: EditorStatus) {
        let recovers = isProtected && !protects
        dropPendingSave()
        forgetHistory()
        layout = newLayout
        path = []
        page = start(of: newLayout)
        drafts = newDrafts
        preservedInput = nil
        isProtected = protects
        slotRevision += 1
        rotateDragNonce()
        status = newStatus
        // Published last, so observers never see an unblocked stale board.
        if diagnostic != nil { diagnostic = nil }
        if recovers { onRecovered?() }
    }

    /// Drops the board and all input, except that `input` is set aside. The diagnostic is published
    /// first, so the device stops before observers see the empty layout.
    private func block(_ failure: BoardDiagnostic, keeping input: PreservedInput? = nil) {
        isProtected = true
        diagnostic = failure
        dropPendingSave()
        forgetHistory()
        let empty = Board(first: [], grid: store.grid)
        layout = empty
        path = []
        page = empty.normalStart
        selection = 0
        drafts = [:]
        preservedInput = input
        rotateDragNonce()
        status = Self.blockedStatus
    }

    private static func read(_ load: () throws -> Board) -> ReadResult {
        do {
            return .loaded(try load())
        } catch {
            return .failed(BoardDiagnostic(error))
        }
    }

    // MARK: Helpers

    /// Whatever ends a drag also ends the chance to bring removed inputs back.
    private func rotateDragNonce() {
        cancelManualBrowse()
        removedInputs = nil
        dragNonce = UUID().uuidString
    }

    private func key(_ index: Int) -> SlotKey {
        SlotKey(page: page, index: index)
    }

    private func isSlot(_ index: Int) -> Bool {
        index >= 0 && index < (preview ? grid.keyCount : DeckSpec.slotCount)
    }

    private func storedDraft(at index: Int) -> TileDraft {
        guard let stored = slots[index] else { return .blank }
        return TileDraft(entry: stored)
    }
}


extension EditorModel {
    var canAcceptBackup: Bool {
        !needsReview && !hasIncompleteInput && !isConfirmingExposure && pendingHistory == nil
            && (!readOnly || diagnostic != nil)
    }

    func restoreBoard(_ next: Board, replacing current: Board) throws {
        guard canAcceptBackup, !readOnly, current == layout else { throw BackupProblem.changed }
        if current == next {
            guard try store.load() == layout else { throw BackupProblem.changed }
        } else if !commit("백업 복원", isReviewed: true, isRestore: true, { $0 = next }) {
            throw BackupProblem.changed
        }
    }

    /// Selects a key that a restore left to check, on any page or in any folder. Runs and saves nothing,
    /// and refuses rather than dropping an unfinished choice.
    @discardableResult
    func openRestoredKey(_ slot: EditorSlot) -> Bool {
        guard !isProtected else {
            status = protectedStatus
            return false
        }
        guard layout.contains(slot.page), layout.slots(slot.page).indices.contains(slot.index) else {
            return reject("그사이 키가 바뀌었습니다. 목록에서 다시 고르세요.")
        }
        guard incompleteSlot == nil || incompleteSlot == slot else {
            return reject("고르던 동작을 먼저 정하거나 취소하세요.")
        }
        switch navigationInput() {
        case .composing, .recording: return reject("진행 중인 입력을 마친 뒤 다시 시도하세요.")
        case .text: guard finishTextInput() else { return reject("진행 중인 입력을 마친 뒤 다시 시도하세요.") }
        case .idle: break
        }
        if preview { selectProfile(.normal) }
        reveal(slot)
        guard page == slot.page, selection == slot.index else { return reject("키를 열 수 없습니다.") }
        status = EditorStatus(kind: .info, text: "\(location(slot)): 복원한 동작과 표시를 확인하세요.")
        return true
    }

    func repairBoard(_ plan: BoardRepair, check: () throws -> Void) throws {
        guard canAcceptBackup, diagnostic != nil else { throw BackupProblem.changed }
        let restored = try store.applyRepair(plan, check: check)
        replaceLayout(restored, message: "복구한 배치를 확인했습니다.")
    }
}

// MARK: - Key clipboard

extension EditorModel {
    /// The exact transaction being reviewed. Navigation and edits retire the destination, not the copy.
    private struct KeyPaste {
        let from: SlotKey
        let to: SlotKey
        let moving: Bool
        let clip: EditorClip
        let foreign: ForeignKeyClip?
        /// The names of the source and this profile, if they differ.
        let names: (source: String, target: String)?
        let before: Board
        let after: Board
        let drafts: [SlotKey: TileDraft]
        let selection: Int
        let nonce: String

        var reviewSlots: [SlotKey] {
            if !moving { return [to] }
            let crossesStorage = max(from.index, to.index) >= before.grid.keyCount
            return from.page == to.page && !crossesStorage ? [] : [from, to]
        }

        var hasExternalTargets: Bool {
            func hasTarget(_ entry: Entry?) -> Bool {
                guard let entry else { return false }
                if entry.appBackground != nil || entry.battery != nil || entry.display != nil
                    || entry.effectiveService != nil { return true }
                return [entry.action, entry.longAction].contains { action in
                    switch action {
                    case .folder?, .nextPage?, .previousPage?, nil: false
                    case .ha?, .discord?, .obs?, .preset?, .local?, .quota?, .multi?: true
                    }
                }
            }
            if hasTarget(after.slots(to.page)[to.index]) { return true }
            return after.folderIDs.contains { !before.contains($0) && after.slots($0).contains(where: hasTarget) }
        }

        /// Whether a copied key with a long press, also inside copied folders, follows other press times here.
        var changesTiming: Bool {
            guard let source = foreign?.source,
                  source.usesCommonTiming != before.usesCommonTiming
                    || (source.usesCommonTiming && source.timing != before.timing) else { return false }
            if after.slots(to.page)[to.index]?.hasLongPress == true { return true }
            return after.folderIDs.contains { id in
                !before.contains(id) && after.slots(id).contains { $0?.hasLongPress == true }
            }
        }

        var route: String {
            let source = foreign?.source ?? before
            let first = BoardPlace.location(of: from.index, on: from.page, in: source)
            let last = BoardPlace.location(of: to.index, on: to.page, in: before)
            if let names { return "\(names.source) \(first) → \(names.target) \(last)" }
            return "\(first) → \(last)"
        }
    }

    var canUseClipboard: Bool { !readOnly && clipboardSession() == .unlocked }

    /// Key-to-step conversion uses the same saved source as key-to-key transfer.
    func validClipKey(_ slot: EditorSlot, entry: Entry) -> Bool {
        !hasForeignClip && canUseClipboard && isSlot(slot.index) && entry.kind != .back && layout.contains(slot.page)
            && storedEntry(slot, in: layout) == entry && drafts[slot] == nil && incompleteSlot != slot
    }

    /// A matching first-page ID or a matching tile does not establish ownership.
    /// Also reject a changed dependency, even if the source key itself has not changed.
    private func acceptsForeignClip(_ foreign: ForeignKeyClip) -> Bool {
        guard foreignClip?.id == foreign.id, let peer = clipboardPeer,
              case .key(let slot, let entry, false) = foreign.clip,
              peer.localClip == foreign.clip, peer.grid != grid, peer.layout == foreign.source,
              peer.canTravel, peer.pendingHistory == nil, peer.pendingPaste == nil,
              peer.validClipKey(slot, entry: entry) else { return false }
        return true
    }

    private static let pasteDraftWarning = "저장하지 않은 입력이 있습니다. 먼저 해당 키를 저장하거나 되돌리세요."
    private static let pasteChanged = "복사한 키나 붙여넣을 위치가 바뀌었습니다. 다시 확인하세요."

    /// The copy itself is still current while its editor only shows the locked preview.
    private func foreignClipProblem(_ foreign: ForeignKeyClip) -> String {
        guard foreignClip?.id == foreign.id, let peer = clipboardPeer, peer.preview,
              peer.localClip == foreign.clip, peer.layout == foreign.source else { return Self.pasteChanged }
        return "원본 ‘\(peer.profileName)’ 편집기가 잠금 미리보기 중이라 복사한 키를 사용할 수 없습니다. 일반으로 돌아간 뒤 다시 붙여넣으세요."
    }

    private func canStartTransfer() -> Bool {
        guard canChangePages() else { return false }
        guard canUseClipboard else { return reject(Self.lockedSessionText) }
        guard canTravel, pendingHistory == nil, pendingPaste == nil else {
            return reject("먼저 열려 있는 확인에 답하세요.")
        }
        return true
    }

    @discardableResult
    func copyKey(at index: Int, cut: Bool) -> Bool {
        guard canStartTransfer(), isSlot(index) else { return false }
        let source = key(index)
        guard drafts[source] == nil, incompleteSlot != source else { return reject(Self.pasteDraftWarning) }
        guard let entry = slots[index] else { return reject("빈 칸은 복사하거나 잘라낼 수 없습니다.") }
        guard entry.kind != .back else { return reject("뒤로 키는 복사하거나 잘라낼 수 없습니다.") }
        clipboard = .key(source, entry, cut: cut)
        status = EditorStatus(kind: .info, text: cut
            ? "\(location(source)) 키를 잘라냈습니다. 붙여넣을 때 이동합니다."
            : "\(location(source)) 키를 복사했습니다.")
        return true
    }

    /// A draft can link back to a pasted folder directly or through a multi-action. Check both
    /// sides of a swap against the final graph, so an edge removed by the swap no longer counts.
    private func createsDraftCycle(at slot: SlotKey, in board: Board) -> Bool {
        guard !drafts.isEmpty, let entry = storedEntry(slot, in: board) else { return false }
        let ancestors = FolderLinks.panels(leadingTo: slot.page, in: board, drafts: draftEntries)
        for longPress in [false, true] {
            if let id = entry.folderTarget(longPress: longPress), ancestors.contains(id) { return true }
            if case .multi(let id)? = longPress ? entry.longAction : entry.action,
               case .folder(let end)? = board.multi(id)?.steps.last?.command, ancestors.contains(end) { return true }
        }
        return false
    }

    @discardableResult
    func pasteKey(at index: Int, move: Bool) -> Bool {
        guard canStartTransfer(), isSlot(index) else { return false }
        guard let clip = clipboard, case .key(let from, let entry, let cut) = clip else {
            return reject("붙여넣을 키를 먼저 복사하세요.")
        }
        let to = key(index), moving = cut || move
        let foreign = foreignClip
        guard drafts[to] == nil, incompleteSlot == nil else { return reject(Self.pasteDraftWarning) }
        if let foreign {
            guard !moving else { return reject("다른 프로필로는 키를 복사만 할 수 있습니다.") }
            guard acceptsForeignClip(foreign) else { return reject(foreignClipProblem(foreign)) }
        } else {
            guard from != to else { return reject("원본과 다른 칸을 선택하세요.") }
            guard drafts[from] == nil else { return reject(Self.pasteDraftWarning) }
            guard validClipKey(from, entry: entry) else { return reject(Self.pasteChanged) }
        }
        let previous = slots[index]
        guard previous?.kind != .back else { return reject("뒤로 키에는 붙여넣을 수 없습니다.") }
        var next = layout
        do {
            if let foreign {
                try next.copyKey(from: foreign.source, panel: from.page, index: from.index, to: to.page, at: index)
            } else {
                try next.transferKey(from: from.index, on: from.page, to: index, on: to.page, moving: moving)
            }
        } catch BoardError.unknownPage {
            return reject("원본 프로필의 특정 페이지로 이동하는 동작은 함께 복사할 수 없습니다.")
        } catch BoardError.invalidStructure where foreign != nil {
            // The pinned source is valid by itself. A preset needs its climate folder, and Back an active slot.
            return reject("이 위치에서 쓸 수 없는 키이거나 연결된 폴더의 뒤로 키가 15번에 있습니다. 원본을 확인하세요.")
        } catch {
            return reject(Self.message(for: error))
        }
        guard layout != next else { return reject("두 칸의 키가 같습니다.") }
        guard !createsDraftCycle(at: to, in: next), !moving || !createsDraftCycle(at: from, in: next) else {
            return reject("저장하지 않은 키와 폴더 연결이 순환합니다. 먼저 해당 키를 확인하세요.")
        }
        // Removing the last visible key of a folder can also affect drafts of its parent keys.
        guard drafts.allSatisfy({ slot, draft in
            Self.settled(draft, at: slot, from: layout, to: next) == draft
        }) else { return reject(Self.pasteDraftWarning) }

        let names = foreign == nil ? nil : clipboardPeer.map { (source: $0.profileName, target: profileName) }
        let plan = KeyPaste(from: from, to: to, moving: moving, clip: clip, foreign: foreign, names: names,
                            before: layout, after: next,
                            drafts: drafts, selection: selection, nonce: dragNonce)
        var details: [String] = []
        if !moving, previous != nil { details.append("\(location(to))의 기존 키를 교체합니다.") }
        if foreign != nil, plan.hasExternalTargets {
            details.append("앱·파일·서비스 대상은 원본 설정을 따릅니다. 실제 대상은 사용 전에 확인하세요.")
        }
        if plan.changesTiming {
            details.append("원본의 롱클릭 인식·취소 설정이 현재와 달라 누르는 시간이 달라질 수 있습니다.")
        }
        if foreign != nil, !details.isEmpty {
            details.append("원본의 잠금 권한은 복사하지 않습니다.")
        }
        let wider = exposure(in: next, checking: plan.reviewSlots)
        if !wider.isEmpty {
            let names = (next.pages + next.folderIDs).filter(wider.contains).map { Self.label(for: $0, in: next) }
            details.append("잠금 중에 보이거나 쓸 수 있는 항목이 늘어날 수 있습니다.\n" + names.joined(separator: ", "))
        }
        guard !details.isEmpty else { return applyPaste(plan) }
        guard canUseClipboard else { return reject(Self.lockedSessionText) }
        let operation = moving ? (previous == nil ? "이동" : "교환") : "복사"
        pendingPaste = plan
        pasteQuestion = (["\(plan.route) 키 \(operation)"] + details).joined(separator: "\n")
        return false
    }

    @discardableResult
    func confirmPaste() -> Bool {
        guard let plan = pendingPaste else { return false }
        dismissPaste()
        return applyPaste(plan)
    }

    func cancelPaste() {
        guard pendingPaste != nil else { return }
        dismissPaste()
        status = EditorStatus(kind: .info, text: "붙여넣기를 취소했습니다. 기존 키를 유지합니다.")
    }

    private func dismissPaste() {
        pendingPaste = nil
        pasteQuestion = nil
    }

    private func exposure(in board: Board, checking slots: [SlotKey]) -> Set<UUID> {
        var panels = LockGrants(board).panels(exceeding: LockGrants(layout))
        for slot in slots where slot.index < board.grid.keyCount {
            if board.grid == .d200, let entry = storedEntry(slot, in: board) {
                let known = storedEntry(slot, in: layout).map(LockGrants.init) ?? LockGrants()
                if LockGrants(entry).exceeds(known) { panels.insert(slot.page) }
            }
            if let visible = board.slots(slot.page, locked: true)[slot.index],
               visible != layout.slots(slot.page, locked: true)[slot.index] {
                panels.insert(slot.page)
            }
        }
        return panels
    }

    private func applyPaste(_ plan: KeyPaste) -> Bool {
        let from = plan.from, to = plan.to
        let swap = plan.moving && storedEntry(to, in: plan.before) != nil
        let operation = plan.moving ? (swap ? "교환" : "이동") : "복사"
        let effect: InputEffect = plan.moving ? .exchanges(from, to) : .replaces(to)
        // No more modal questions between the last live session check and the store's conflict check.
        guard canUseClipboard else { return reject(Self.lockedSessionText) }
        guard canTravel, pendingHistory == nil, clipboard == plan.clip, dragNonce == plan.nonce,
              page == to.page, selection == plan.selection, layout == plan.before,
              drafts == plan.drafts, incompleteSlot == nil else { return reject(Self.pasteChanged) }
        guard foreignClip?.id == plan.foreign?.id else { return reject(Self.pasteChanged) }
        if let foreign = plan.foreign {
            guard acceptsForeignClip(foreign) else { return reject(foreignClipProblem(foreign)) }
            guard let peer = clipboardPeer,
                  (try? peer.store.isCurrent(foreign.source)) == true,
                  canUseClipboard, peer.canUseClipboard else { return reject(Self.pasteChanged) }
        }
        guard commit("키 \(operation)", input: effect, isReviewed: true, pastedSlots: plan.reviewSlots,
                     { $0 = plan.after }) else { return false }
        if plan.moving { clipboard = nil }
        reveal(to)
        slotRevision += 1
        status = EditorStatus(kind: .success, text: "\(plan.route) 키 \(operation) 완료")
        return true
    }
}

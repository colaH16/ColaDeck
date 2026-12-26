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
        showStatus = entry.showStatus ?? true
        faceBasis.keepsBlankTitle = trimmedTitle.isEmpty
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
        guard display?.isReadyToSave ?? true else { return false }
        return symbol.count <= DeckSpec.maxSymbolLength
    }

    /// The key to store. A preset always carries the visibility of its key, and the title if there is one.
    fileprivate var entry: Entry {
        var tile = Tile(title: trimmedTitle, symbol: symbol, colorIndex: colorIndex)
        tile.subtitle = trimmedSubtitle.isEmpty ? nil : trimmedSubtitle
        var entry = Entry(tile: tile, kind: kind, visible: visible)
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

struct EditorStatus: Equatable, Sendable {
    enum Kind: Sendable {
        case info, success, warning, failure
    }

    var kind: Kind
    var text: String
}

enum DeckSpec {
    static let columns = 5
    static let rows = 3
    static let slotCount = 15
    static let colorCount = 6
    static let maxTitleLength = 16
    static let maxSymbolLength = 64
}

// MARK: - Model

@MainActor
final class EditorModel: ObservableObject {
    private struct SlotKey: Hashable {
        var page: UUID
        var index: Int
    }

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

    /// A save that waits for the user to accept the new timing.
    private struct PendingSave {
        var slot: SlotKey
        var draft: TileDraft
        var board: Board
    }

    /// The selected draft from before read only emptied it.
    private struct RemovedInputs {
        let draft: TileDraft
        /// False once visibility or display changed, so that no permission returns unasked.
        var keepsPermissions = true
    }

    private enum ReadResult {
        case loaded(Board)
        case failed(BoardDiagnostic)
    }

    /// Set while no valid board is loaded. Nothing may run or be saved until it clears.
    @Published private(set) var diagnostic: BoardDiagnostic?
    @Published private(set) var layout: Board
    @Published private(set) var profile: Profile = .normal
    @Published private(set) var page: UUID
    @Published private(set) var selection: Int = 0
    @Published private(set) var status: EditorStatus
    @Published private(set) var isProtected: Bool
    /// Changes when a drop or reload may put another key into the slot that stays selected.
    @Published private(set) var slotRevision = 0

    /// Set when saving needs consent to common timing. Nothing is saved until it is confirmed.
    @Published var timingComparison: String?

    /// Unsaved input is kept per slot, so changing the selection never discards it.
    /// A shared folder has the same drafts, whichever key opened it.
    @Published private var drafts: [SlotKey: TileDraft] = [:]

    /// Rotated on every committed edit, navigation and profile change to invalidate drags in flight.
    @Published private var dragNonce: String = UUID().uuidString

    /// The route from a root page to `page`, which itself is not included.
    @Published private var path: [Step] = []

    private var pendingSave: PendingSave?
    /// Dropped with every commit, revert, selection, navigation and profile change.
    private var removedInputs: RemovedInputs?
    private let store: BoardStore
    private let load: () throws -> Board

    private static let conflictStatus = EditorStatus(
        kind: .failure,
        text: "다른 곳에서 파일이 바뀌어 저장을 중단했습니다."
    )
    private static let blockedStatus = EditorStatus(
        kind: .failure,
        text: "배치를 열지 못해 모든 키 동작과 저장을 중지했습니다."
    )
    private var protectedStatus: EditorStatus {
        diagnostic == nil ? Self.conflictStatus : Self.blockedStatus
    }

    /// Tests may replace `load` to simulate migration failures.
    init(store: BoardStore, load: (() throws -> Board)? = nil) {
        let load = load ?? { try store.load() }
        self.store = store
        self.load = load
        switch Self.read(load) {
        case .loaded(let saved):
            page = saved.normalStart
            layout = saved
            isProtected = false
            status = EditorStatus(kind: .info, text: "편집할 키를 선택하세요.")
        case .failed(let failure):
            let empty = Board(first: [])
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
        set {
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
            storeDraft(updated)
        }
    }

    private func storeDraft(_ updated: TileDraft) {
        drafts[key(selection)] = updated == storedDraft(at: selection) ? nil : updated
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
        !readOnly && isDirty && draft.isValid && !draft.lacksFace(isNew: !isSelectionOccupied)
            && !runsMissingMulti(longPress: false) && !runsMissingMulti(longPress: true)
    }
    var canClear: Bool { !readOnly && isSelectionOccupied && selectedEntry?.kind != .back }

    var occupiedCount: Int {
        slots.filter { $0 != nil }.count
    }

    /// Whether this gesture of the draft runs a multi-action that is not in the library.
    func runsMissingMulti(longPress: Bool) -> Bool {
        guard case .multi(let id)? = draft.boundAction(longPress: longPress) else { return false }
        return layout.multi(id) == nil
    }

    /// The name of a page or folder.
    func label(for id: UUID) -> String {
        BoardPlace.label(for: id, in: layout)
    }

    func tile(at index: Int) -> Tile? {
        let tiles = slots
        guard tiles.indices.contains(index) else { return nil }
        return tiles[index]?.tile
    }

    func hasDraft(at index: Int) -> Bool {
        !preview && drafts[key(index)] != nil
    }

    // MARK: Selection

    func select(_ index: Int) {
        guard isSlot(index), index != selection else { return }
        removedInputs = nil
        selection = index
    }

    func moveSelection(_ direction: MoveCommandDirection) {
        let column = selection % DeckSpec.columns
        let row = selection / DeckSpec.columns
        switch direction {
        case .left:
            if column > 0 { select(selection - 1) }
        case .right:
            if column < DeckSpec.columns - 1 { select(selection + 1) }
        case .up:
            if row > 0 { select(selection - DeckSpec.columns) }
        case .down:
            if row < DeckSpec.rows - 1 { select(selection + DeckSpec.columns) }
        @unknown default:
            break
        }
    }

    private func selectProfile(_ newProfile: Profile) {
        guard newProfile != profile else { return }
        profile = newProfile
        dropPendingSave()
        showStart()
        if !isProtected {
            status = EditorStatus(kind: .info, text: preview ? "잠금 미리보기 · 편집하려면 일반으로 돌아가세요." : "편집할 키를 선택하세요.")
        }
    }

    // MARK: Navigation

    /// Opens a page, or any folder while editing, even one that no key opens.
    /// The locked preview reaches folders only through `follow`.
    func navigate(to id: UUID) {
        if layout.pages.contains(id) {
            path = []
            show(id)
        } else if id == path.last?.page {
            goBack()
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
        return layout.destination(
            from: page, index: index, locked: preview, longPress: longPress, path: path.map(\.page)
        )
    }

    /// Whether the saved key leads anywhere in the current view, including the locked preview.
    func linkOpens(_ index: Int, longPress: Bool) -> Bool {
        linkDestination(index, longPress: longPress) != nil
    }

    /// Does what the saved key does on the device, if it leads to another page or folder.
    func follow(_ index: Int, longPress: Bool = false) {
        guard let destination = linkDestination(index, longPress: longPress) else { return }
        if slots[index]?.kind == .back {
            goBack()
        } else if layout.pages.contains(destination) {
            path = []
            show(destination)
        } else {
            path.append(Step(page: page, index: index, origin: .key(longPress: longPress)))
            show(destination)
        }
    }

    func goBack() {
        guard let step = path.popLast() else { return }
        show(step.page, selecting: step.index)
    }

    private func show(_ id: UUID, selecting index: Int = 0) {
        page = id
        selection = index
        rotateDragNonce()
    }

    private func showStart() {
        path = []
        show(preview ? layout.lockedStart : layout.normalStart)
    }

    /// Returns to the last panel that can still be reached the way it was reached before.
    private func revalidatePath() {
        for (depth, step) in path.enumerated() {
            let next = depth + 1 < path.count ? path[depth + 1].page : page
            let isOpen: Bool
            switch step.origin {
            case .manager:
                isOpen = !preview && layout.contains(next)
            case .key(let longPress):
                isOpen = layout.destination(from: step.page, index: step.index, locked: preview, longPress: longPress,
                                            path: path[..<depth].map(\.page)) == next
            }
            guard isOpen else {
                path.removeSubrange(depth...)
                show(step.page, selecting: step.index)
                break
            }
        }
        if !layout.contains(page) { showStart() }
    }

    // MARK: Pages and folders

    func addPage() {
        var id: UUID?
        if commit({ id = try $0.addPage() }), let id { navigate(to: id) }
    }

    func setStart(_ id: UUID, locked: Bool) {
        if commit({ try $0.setStart(id, locked: locked) }) {
            status = EditorStatus(kind: .success, text: "기본 페이지를 저장했습니다.")
        }
    }

    /// Saves a new folder that no key opens yet. With `climate`, it can hold that climate's presets.
    func createFolder(name: String, climate: HABinding? = nil) -> UUID? {
        var id: UUID?
        guard commit({ id = try $0.createFolder(name: name, climate: climate) }), let id else { return nil }
        status = EditorStatus(kind: .success, text: "‘\(label(for: id))’ 폴더를 만들었습니다.")
        return id
    }

    func renameFolder(_ id: UUID, name: String) {
        guard commit({ try $0.renameFolder(id, name: name) }) else { return }
        status = EditorStatus(kind: .success, text: "폴더 이름을 ‘\(label(for: id))’(으)로 바꿨습니다.")
    }

    /// Fails while a saved key still opens the folder. Unsaved links to it are dropped.
    func deleteFolder(_ id: UUID) {
        let name = label(for: id)
        guard commit({ try $0.deleteFolder(id) }) else { return }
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
        guard commit(change) else { return false }
        showStart()
        status = EditorStatus(kind: .success, text: "폴더 연결을 바꿨습니다.")
        return true
    }

    /// Saves reviewed press timing for the whole board, only if the board is still `expected`.
    /// Keys keep their own settings, and unsaved input stays as it is.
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
        let saved = commit { next in
            next.timing = settings
            next.usesCommonTiming = true
        }
        guard saved else { return false }
        status = EditorStatus(kind: .success, text: "누르기 시간을 저장했습니다.")
        return true
    }

    /// Whether any key, on any page, has input that is not saved or waits for consent.
    var hasUnsavedInput: Bool { !drafts.isEmpty || pendingSave != nil || timingComparison != nil }

    /// Saves reviewed Elgato pages at once and opens the first of them, only if the board is still
    /// `expected` and no input is unsaved. `change` may only add pages and folders.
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
        guard commit({ $0 = next }) else { return false }
        navigate(to: first)
        status = EditorStatus(kind: .success, text: "Elgato 설정을 새 페이지로 가져왔습니다.")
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
        let saved = commit { next in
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
    func saveMulti(_ list: MultiAction, replacing original: MultiAction?) -> Bool {
        guard !readOnly else {
            if isProtected { status = protectedStatus }
            return false
        }
        guard layout.multi(list.id) == original else {
            return reject("그사이 다중 동작이 바뀌어 저장하지 않았습니다. 닫고 다시 여세요.")
        }
        guard list != original else {
            status = EditorStatus(kind: .info, text: "다중 동작에 바뀐 내용이 없습니다.")
            return true
        }
        let failure = "다중 동작의 이름과 단계를 확인하세요. 이동할 폴더 안의 키가 이 다중 동작을 쓰면 저장할 수 없습니다."
        guard commit(failure: failure, { try $0.saveMulti(list) }) else { return false }
        let count = layout.multiReferences(to: list.id).count
        let verb = original == nil ? "만들었습니다" : "저장했습니다"
        let scope = count == 0 ? "" : " 연결된 \(count)곳에 모두 적용됩니다."
        status = EditorStatus(kind: .success, text: "‘\(list.name)’ 다중 동작을 \(verb).\(scope)")
        return true
    }

    /// Fails while a saved key still runs it. Unsaved links to it are dropped.
    func deleteMulti(_ id: UUID) {
        guard let list = layout.multi(id), commit({ try $0.deleteMulti(id) }) else { return }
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
        let copy = MultiAction(name: Self.copyName(for: source.name, avoiding: layout.multis.map(\.name)),
                               steps: source.steps)
        if longPress { entry.longAction = .multi(copy.id) } else { entry.action = .multi(copy.id) }
        let saved = commit { next in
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
        // A title or icon the user removed stays away. A borrowed icon only stands in for a removed one.
        func name(_ title: String, _ symbol: String) {
            if !updated.faceBasis.keepsBlankTitle { updated.title = title }
            if !updated.symbol.isEmpty, updated.symbol != updated.faceBasis.filledSymbol { updated.symbol = symbol }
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
            restored.settleIcon()
        }
        removedInputs = nil
        storeDraft(restored)
    }

    /// Never lets an edit carry a permission over to another target or to a hidden key.
    private func normalized(_ value: TileDraft, replacing old: TileDraft) -> TileDraft {
        var new = value
        new.action = Self.restricted(value.action, replacing: old.action, visible: value.visible)
        new.longAction = Self.restricted(value.longAction, replacing: old.longAction, visible: value.visible)
        new.display = restrictedDisplay(value, replacing: old)
        new.settleTitle(replacing: old, isSaved: selectedEntry != nil)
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
        new.settleService(replacing: old)
        new.settleIcon()
        return new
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
                                 controlLocked: binding.controlLocked && visible && !isRetargeted))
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
        dropPendingSave()
        let slot = key(selection)
        let current = draft
        if current.kind == .regular, current.discord?.action.temporary == true, current.longAction != nil {
            _ = reject("누르는 동안만 적용되는 Discord 키에는 길게 동작을 함께 쓸 수 없습니다.")
            return
        }
        if !layout.usesCommonTiming, needsCommonTiming(current, replacing: layout.slots(slot.page)[slot.index]) {
            var next = layout
            do {
                try apply(current, at: slot, switchingTiming: true, to: &next)
            } catch {
                status = EditorStatus(kind: .failure, text: Self.message(for: error))
                return
            }
            pendingSave = PendingSave(slot: slot, draft: current, board: layout)
            timingComparison = TimingComparison.text(board: layout, saving: next, at: slot.index, on: slot.page)
            status = EditorStatus(kind: .info, text: "바뀌는 누르기 시간을 확인하세요. 아직 저장하지 않았습니다.")
            return
        }
        write(current, at: slot)
    }

    /// Saves the reviewed draft together with the switch to common timing.
    func confirmTimingChange() {
        guard let pending = pendingSave else { return }
        dropPendingSave()
        guard !readOnly, pending.board == layout, drafts[pending.slot] == pending.draft else {
            _ = reject("확인하는 동안 내용이 바뀌어 저장하지 않았습니다. 다시 저장하세요.")
            return
        }
        write(pending.draft, at: pending.slot, switchingTiming: true)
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
        if switchingTiming { board.usesCommonTiming = true }
        try board.set(entry, at: slot.index, on: slot.page)
    }

    private func write(_ draft: TileDraft, at slot: SlotKey, switchingTiming: Bool = false) {
        let old = layout.slots(slot.page)[slot.index]
        guard commit({ try apply(draft, at: slot, switchingTiming: switchingTiming, to: &$0) }) else { return }
        drafts[slot] = nil
        let verb = old != nil ? "저장했습니다" : "추가했습니다"
        status = EditorStatus(kind: .success, text: "\(slot.index + 1)번 키를 \(verb).")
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
        let saved = commit { next in
            try next.set(nil, at: slot.index, on: slot.page)
        }
        guard saved else { return }
        drafts[slot] = nil
        status = EditorStatus(kind: .success, text: "\(slot.index + 1)번 키를 비웠습니다.")
    }

    func revertDraft() {
        guard !readOnly else { return }
        removedInputs = nil
        drafts[key(selection)] = nil
    }

    func reload() {
        switch Self.read(load) {
        case .loaded(let saved):
            replaceLayout(saved, message: "저장된 배치를 다시 불러왔습니다.")
        case .failed(let failure):
            block(failure)
        }
    }

    // MARK: Drag and drop

    func dragPayload(for index: Int) -> String {
        "coladeck-key/\(dragNonce)/\(profile.rawValue)/\(page)/\(index)"
    }

    /// Moves a key to an empty slot. In a climate folder, keys may also trade places,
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
        if layout.climateSource(page) != nil {
            guard slots[source]?.kind != .back, slots[destination]?.kind != .back else {
                return reject("뒤로 키는 옮길 수 없습니다.")
            }
        } else if swaps {
            return reject("\(destination + 1)번 키는 이미 사용 중입니다. 빈 칸에 놓으세요.")
        }
        guard swaps || !hasDraft(at: destination) else {
            return reject("\(destination + 1)번 칸에 저장하지 않은 입력이 있습니다.")
        }

        let from = key(source), to = key(destination)
        let saved = commit { next in
            if swaps {
                try next.swapSlots(source, destination, on: from.page)
            } else {
                try next.move(from: source, to: destination, on: from.page)
            }
        }
        guard saved else { return false }

        let moved = drafts[from]
        drafts[from] = drafts[to]
        drafts[to] = moved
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
    private func commit(failure: String? = nil, _ change: (inout Board) throws -> Void) -> Bool {
        guard !readOnly else {
            if isProtected { status = protectedStatus }
            return false
        }

        var next = layout
        do {
            try change(&next)
        } catch {
            status = EditorStatus(kind: .failure, text: failure ?? Self.message(for: error))
            return false
        }

        do {
            try store.save(next, replacing: layout)
        } catch {
            // Only inspect again on failure. The store verified the snapshot under its writer lock.
            switch Self.read(load) {
            case .failed(let failure):
                block(failure)
            case .loaded(let current) where current == layout:
                status = EditorStatus(kind: .failure, text: "저장하지 못했습니다. 이전 배치를 유지합니다.")
            case .loaded:
                isProtected = true
                status = Self.conflictStatus
            }
            return false
        }

        let previous = layout
        layout = next
        removeStaleDrafts(replacing: previous)
        rotateDragNonce()
        revalidatePath()
        return true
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
        default:
            return "변경할 수 없습니다. 키 동작과 폴더 연결을 확인하세요. 폴더 안에서 같은 폴더로 돌아가는 연결은 만들 수 없습니다."
        }
    }

    /// Whether `Board` shows folder keys that open this folder while locked.
    private static func showsFolderKey(for id: UUID, in board: Board) -> Bool {
        board.climateSource(id) == nil && board.slots(id).contains {
            $0?.visible == true && ($0?.kind == .regular || $0?.kind == .folder)
        }
    }

    /// Whether this commit hid the folder key of a draft, which ends its permission as in `Board`.
    /// Compares folders and not slots, because a drop moves the drafts only after the commit.
    /// A permission given later, even while the key is still hidden, is a new one and stays.
    private func losesServicePermission(_ draft: TileDraft, at slot: SlotKey, replacing previous: Board) -> Bool {
        guard draft.serviceLocked, draft.kind == .folder else { return false }
        // The permission may also come from the saved key, which opened another folder.
        let saved = previous.slots(slot.page)[slot.index]
        let inherited = saved?.serviceLocked == true ? saved?.child : nil
        return [draft.child, inherited].compactMap { $0 }.contains {
            Self.showsFolderKey(for: $0, in: previous) && !Self.showsFolderKey(for: $0, in: layout)
        }
    }

    /// Drops input for removed panels, and links to removed folders or multi-actions and withdrawn
    /// permissions in the remaining input.
    private func removeStaleDrafts(replacing previous: Board) {
        func isMissing(_ action: KeyAction?) -> Bool {
            switch action {
            case .folder(let id)?: return !layout.contains(id)
            case .multi(let id)?: return layout.multi(id) == nil
            default: return false
            }
        }
        for (slot, draft) in drafts {
            guard layout.contains(slot.page), draft.child.map(layout.contains) ?? true else {
                drafts[slot] = nil
                continue
            }
            var updated = draft
            if isMissing(draft.action) { updated.action = nil }
            if isMissing(draft.longAction) {
                // Falls back to the saved choice, so no default folder is added in its place.
                if let saved = layout.slots(slot.page)[slot.index],
                   saved.action == draft.action || Self.sameTarget(saved.action, draft.action) {
                    updated.longAction = saved.longAction
                    updated.suppressDefaultLong = saved.suppressDefaultLong
                    updated.cancelOverride = TileDraft(entry: saved).cancelOverride
                } else {
                    updated.longAction = nil
                    updated.suppressDefaultLong = updated.hasBuiltInLong
                    updated.cancelOverride = nil
                }
            }
            if losesServicePermission(draft, at: slot, replacing: previous) { updated.serviceLocked = false }
            if updated != draft {
                updated.settleService(replacing: draft)
                drafts[slot] = updated
            }
        }
    }

    private func replaceLayout(_ newLayout: Board, message: String) {
        dropPendingSave()
        layout = newLayout
        path = []
        page = preview ? newLayout.lockedStart : newLayout.normalStart
        drafts = [:]
        isProtected = false
        slotRevision += 1
        rotateDragNonce()
        status = EditorStatus(kind: .info, text: message)
        // Published last, so observers never see an unblocked stale board.
        if diagnostic != nil { diagnostic = nil }
    }

    /// Drops the board and all input. The diagnostic is published first, so the
    /// device stops before observers see the empty layout.
    private func block(_ failure: BoardDiagnostic) {
        isProtected = true
        diagnostic = failure
        dropPendingSave()
        let empty = Board(first: [])
        layout = empty
        path = []
        page = empty.normalStart
        selection = 0
        drafts = [:]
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
        removedInputs = nil
        dragNonce = UUID().uuidString
    }

    private func key(_ index: Int) -> SlotKey {
        SlotKey(page: page, index: index)
    }

    private func isSlot(_ index: Int) -> Bool {
        index >= 0 && index < DeckSpec.slotCount
    }

    private func storedDraft(at index: Int) -> TileDraft {
        guard let stored = slots[index] else { return .blank }
        return TileDraft(entry: stored)
    }
}

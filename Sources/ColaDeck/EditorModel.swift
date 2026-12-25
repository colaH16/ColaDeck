import SwiftUI
import DeckCore

// MARK: - Model types

struct TileDraft: Equatable, Sendable {
    var title: String
    var symbol: String
    var colorIndex: Int

    var kind: KeyKind = .regular
    var visible = false
    var action: KeyAction?
    var ha: HABinding? {
        get { if case .ha(let binding) = action { binding } else { nil } }
        set { if newValue != nil || ha != nil { action = newValue.map(KeyAction.ha) } }
    }
    var discord: DiscordBinding? {
        get { if case .discord(let binding) = action { binding } else { nil } }
        set { if newValue != nil || discord != nil { action = newValue.map(KeyAction.discord) } }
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
        action = entry.action
    }

    var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isValid: Bool {
        guard trimmedTitle.utf8.count <= Tile.maxTitleBytes else { return false }
        let titleLength = trimmedTitle.count
        guard titleLength >= 1, titleLength <= DeckSpec.maxTitleLength else { return false }
        guard colorIndex >= 0, colorIndex < DeckSpec.colorCount else { return false }
        return !symbol.isEmpty && symbol.count <= DeckSpec.maxSymbolLength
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
    @Published private(set) var editingPresets = false

    /// Unsaved input is kept per slot, so changing the selection never discards it.
    @Published private var drafts: [SlotKey: TileDraft] = [:]

    /// Rotated on every committed edit and profile change to invalidate drags in flight.
    @Published private var dragNonce: String = UUID().uuidString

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
            var newValue = newValue
            if !newValue.visible {
                newValue.ha?.controlLocked = false
                newValue.discord?.muteWhileLocked = false
            }
            if var binding = newValue.ha, !binding.controlLocked {
                for index in binding.presets.indices { binding.presets[index]?.controlLocked = false }
                newValue.ha = binding
            }
            if editingPresets {
                if newValue.ha?.entityID != draft.ha?.entityID || newValue.ha?.serverID != draft.ha?.serverID {
                    endPresets()
                }
                rotateDragNonce()
            }
            if newValue == storedDraft(at: selection) {
                drafts[key(selection)] = nil
            } else {
                drafts[key(selection)] = newValue
            }
        }
    }

    var preview: Bool { profile == .locked }
    var readOnly: Bool { isProtected || preview }
    var selectedEntry: Entry? { slots[selection] }
    var slots: [Entry?] { layout.slots(page, locked: preview) }
    var pageLabel: String {
        if let i = layout.pages.firstIndex(of: page) { return "페이지 \(i + 1)" }
        if let parent = layout.parent(of: page) {
            return layout.slots(parent).compactMap { $0 }.first { $0.child == page }?.tile.title ?? "폴더"
        }
        return "페이지"
    }
    var isSelectionOccupied: Bool { tile(at: selection) != nil }
    var isDirty: Bool { hasDraft(at: selection) }
    var canSave: Bool { !readOnly && isDirty && draft.isValid }
    var canClear: Bool { !editingPresets && !readOnly && isSelectionOccupied && selectedEntry?.kind != .back }

    var occupiedCount: Int {
        slots.filter { $0 != nil }.count
    }

    func tile(at index: Int) -> Tile? {
        let tiles = slots
        guard tiles.indices.contains(index) else { return nil }
        return tiles[index]?.tile
    }

    func hasDraft(at index: Int) -> Bool {
        !preview && drafts[key(index)] != nil
    }

    // Preset mode edits the same parent draft. The device sees only a committed board.
    func beginPresets() {
        guard !readOnly, let ha = draft.ha, ha.entityID.hasPrefix("climate.") else { return }
        rotateDragNonce()
        editingPresets = true
    }

    func endPresets() {
        rotateDragNonce()
        editingPresets = false
    }

    var presetTiles: [Tile?] {
        guard editingPresets, let ha = draft.ha else { return Array(repeating: nil, count: 15) }
        return HAKeys.Folder(binding: ha, visible: draft.visible).tiles(locked: false)
    }

    func presetPayload(_ index: Int) -> String {
        "coladeck-preset/\(dragNonce)/\(page)/\(selection)/\(index)"
    }

    func dropPreset(_ items: [String], at destination: Int) -> Bool {
        guard editingPresets, !readOnly, items.count == 1,
              let source = (1..<15).first(where: { presetPayload($0) == items[0] }),
              var ha = draft.ha, ha.movePreset(from: source, to: destination) else { return false }
        draft.ha = ha
        status = EditorStatus(kind: .info, text: "프리셋을 옮겼습니다. 저장하면 기기에 반영됩니다.")
        return true
    }

    // MARK: Selection

    func select(_ index: Int) {
        guard !editingPresets, isSlot(index), index != selection else { return }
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
        navigate(to: preview ? layout.lockedStart : layout.normalStart)
        if !isProtected {
            status = EditorStatus(kind: .info, text: preview ? "잠금 미리보기 · 편집하려면 일반으로 돌아가세요." : "편집할 키를 선택하세요.")
        }
    }

    func navigate(to id: UUID) {
        guard layout.contains(id) else { return }
        if editingPresets { endPresets() }
        page = id
        selection = 0
        rotateDragNonce()
    }

    func follow(_ index: Int) {
        if let dest = layout.destination(from: page, index: index, locked: preview) {
            navigate(to: dest)
        }
    }

    func addPage() {
        var id: UUID?
        if commit({ id = try $0.addPage() }), let id { navigate(to: id) }
    }

    func setStart(_ id: UUID, locked: Bool) {
        if commit({ try $0.setStart(id, locked: locked) }) {
            status = EditorStatus(kind: .success, text: "기본 페이지를 저장했습니다.")
        }
    }

    func chooseKind(_ kind: KeyKind) {
        guard !readOnly, kind != .back, selectedEntry?.kind != .back else { return }
        var updated = draft
        updated.kind = kind
        updated.action = nil
        updated.visible = false
        switch kind {
        case .regular: break
        case .folder: updated.title = "폴더"; updated.symbol = "folder.fill"
        case .previous: updated.title = "이전"; updated.symbol = "chevron.left"
        case .next: updated.title = "다음"; updated.symbol = "chevron.right"
        case .back: return
        }
        draft = updated
    }

    // MARK: Editing

    func saveDraft() {
        guard canSave else { return }
        let index = selection
        let current = draft
        let wasOccupied = isSelectionOccupied
        let newTile = Tile(
            title: current.trimmedTitle,
            symbol: current.symbol,
            colorIndex: current.colorIndex
        )
        let target = page
        let saved = commit { next in
            var entry = Entry(tile: newTile, kind: current.kind, visible: current.visible)
            entry.action = current.action
            try next.set(entry, at: index, on: target)
        }
        guard saved else { return }
        drafts[key(index)] = nil
        let verb = wasOccupied ? "저장했습니다" : "추가했습니다"
        status = EditorStatus(kind: .success, text: "\(index + 1)번 키를 \(verb).")
    }

    func clearSelection() {
        guard canClear else { return }
        let index = selection
        let target = page
        let saved = commit { next in
            try next.set(nil, at: index, on: target)
        }
        guard saved else { return }
        drafts[key(index)] = nil
        status = EditorStatus(kind: .success, text: "\(index + 1)번 키를 비웠습니다.")
    }

    func revertDraft() {
        guard !readOnly else { return }
        drafts[key(selection)] = nil
        if editingPresets { rotateDragNonce() }
        if editingPresets && draft.ha?.entityID.hasPrefix("climate.") != true { endPresets() }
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
        "coladeck-key/\(dragNonce)/\(profile.rawValue)/\(index)"
    }

    func acceptDrop(_ items: [String], at destination: Int) -> Bool {
        guard !editingPresets, !readOnly else {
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
        guard tile(at: destination) == nil else {
            return reject("\(destination + 1)번 키는 이미 사용 중입니다. 빈 칸에 놓으세요.")
        }
        guard !hasDraft(at: destination) else {
            return reject("\(destination + 1)번 칸에 저장하지 않은 입력이 있습니다.")
        }

        let target = page
        let saved = commit { next in
            try next.move(from: source, to: destination, on: target)
        }
        guard saved else { return false }

        let pending = drafts[key(source)]
        drafts[key(source)] = nil
        drafts[key(destination)] = pending
        selection = destination
        status = EditorStatus(
            kind: .success,
            text: "\(source + 1)번 키를 \(destination + 1)번으로 옮겼습니다."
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
    private func commit(_ change: (inout Board) throws -> Void) -> Bool {
        guard !readOnly else {
            if isProtected { status = protectedStatus }
            return false
        }

        var next = layout
        do {
            try change(&next)
        } catch is HABindingError {
            status = EditorStatus(kind: .failure, text: "HA 기기, 프리셋 이름과 잠금 권한을 확인하세요.")
            return false
        } catch {
            status = EditorStatus(kind: .failure, text: "변경할 수 없습니다. 폴더는 안쪽 키를 먼저 비워 주세요.")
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

        layout = next
        drafts = drafts.filter { next.contains($0.key.page) }
        rotateDragNonce()
        return true
    }

    private func replaceLayout(_ newLayout: Board, message: String) {
        endPresets()
        layout = newLayout
        page = preview ? newLayout.lockedStart : newLayout.normalStart
        drafts = [:]
        isProtected = false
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
        endPresets()
        let empty = Board(first: [])
        layout = empty
        page = empty.normalStart
        selection = 0
        drafts = [:]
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

    private func rotateDragNonce() {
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

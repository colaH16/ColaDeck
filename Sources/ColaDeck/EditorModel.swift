import SwiftUI
import DeckCore

// MARK: - Model types

struct TileDraft: Equatable, Sendable {
    var title: String
    var symbol: String
    var colorIndex: Int

    static let blank = TileDraft(title: "", symbol: "star.fill", colorIndex: 0)

    init(title: String, symbol: String, colorIndex: Int) {
        self.title = title
        self.symbol = symbol
        self.colorIndex = colorIndex
    }

    init(tile: Tile) {
        self.init(title: tile.title, symbol: tile.symbol, colorIndex: tile.colorIndex)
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
        var profile: Profile
        var index: Int
    }

    private enum ReadResult {
        case loaded(DeckCore.Layout)
        case unreadable
    }

    @Published private(set) var layout: DeckCore.Layout
    @Published private(set) var profile: Profile = .normal
    @Published private(set) var selection: Int = 0
    @Published private(set) var status: EditorStatus
    @Published private(set) var isProtected: Bool

    /// Unsaved input is kept per slot, so changing the selection never discards it.
    @Published private var drafts: [SlotKey: TileDraft] = [:]

    /// Rotated on every committed edit and profile change to invalidate drags in flight.
    @Published private var dragNonce: String = UUID().uuidString

    private let store: LayoutStore

    private static let protectedStatus = EditorStatus(
        kind: .failure,
        text: "파일이 바뀌었거나 읽을 수 없어 저장을 중단했습니다."
    )

    init(store: LayoutStore) {
        self.store = store
        switch Self.read(store) {
        case .loaded(let saved):
            layout = saved
            isProtected = false
            status = EditorStatus(kind: .info, text: "편집할 키를 선택하세요.")
        case .unreadable:
            layout = .sample
            isProtected = true
            status = Self.protectedStatus
        }
    }

    // MARK: Derived state

    var activeProfile: Profile {
        get { profile }
        set { selectProfile(newValue) }
    }

    var draft: TileDraft {
        get { drafts[key(selection)] ?? storedDraft(at: selection) }
        set {
            if newValue == storedDraft(at: selection) {
                drafts[key(selection)] = nil
            } else {
                drafts[key(selection)] = newValue
            }
        }
    }

    var isSelectionOccupied: Bool { tile(at: selection) != nil }
    var isDirty: Bool { hasDraft(at: selection) }
    var canSave: Bool { !isProtected && isDirty && draft.isValid }
    var canClear: Bool { !isProtected && isSelectionOccupied }

    var occupiedCount: Int {
        layout.tiles(profile).filter { $0 != nil }.count
    }

    func tile(at index: Int) -> Tile? {
        let tiles = layout.tiles(profile)
        guard tiles.indices.contains(index) else { return nil }
        return tiles[index]
    }

    func hasDraft(at index: Int) -> Bool {
        drafts[key(index)] != nil
    }

    // MARK: Selection

    func select(_ index: Int) {
        guard isSlot(index), index != selection else { return }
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
        rotateDragNonce()
        if !isProtected {
            status = EditorStatus(kind: .info, text: "\(newProfile.displayName) 프로필을 편집합니다.")
        }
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
        let target = profile
        let saved = commit { next in
            try next.set(newTile, at: index, in: target)
        }
        guard saved else { return }
        drafts[key(index)] = nil
        let verb = wasOccupied ? "저장했습니다" : "추가했습니다"
        status = EditorStatus(kind: .success, text: "\(index + 1)번 키를 \(verb).")
    }

    func clearSelection() {
        guard canClear else { return }
        let index = selection
        let target = profile
        let saved = commit { next in
            try next.set(nil, at: index, in: target)
        }
        guard saved else { return }
        drafts[key(index)] = nil
        status = EditorStatus(kind: .success, text: "\(index + 1)번 키를 비웠습니다.")
    }

    func revertDraft() {
        drafts[key(selection)] = nil
    }

    func reload() {
        switch Self.read(store) {
        case .loaded(let saved):
            replaceLayout(saved, message: "저장된 배치를 다시 불러왔습니다.")
        case .unreadable:
            isProtected = true
            status = Self.protectedStatus
        }
    }

    // MARK: Drag and drop

    func dragPayload(for index: Int) -> String {
        "coladeck-key/\(dragNonce)/\(profile.rawValue)/\(index)"
    }

    func acceptDrop(_ items: [String], at destination: Int) -> Bool {
        guard !isProtected else {
            status = Self.protectedStatus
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

        let target = profile
        let saved = commit { next in
            try next.move(from: source, to: destination, in: target)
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
    private func commit(_ change: (inout DeckCore.Layout) throws -> Void) -> Bool {
        guard !isProtected else {
            status = Self.protectedStatus
            return false
        }

        var next = layout
        do {
            try change(&next)
        } catch {
            status = EditorStatus(kind: .failure, text: "이 변경은 적용할 수 없습니다.")
            return false
        }

        // The file may have been damaged since launch; never overwrite it in that case.
        guard case .loaded(let current) = Self.read(store), current == layout else {
            isProtected = true
            status = Self.protectedStatus
            return false
        }

        do {
            try store.save(next)
        } catch {
            status = EditorStatus(kind: .failure, text: "저장하지 못했습니다. 이전 배치를 유지합니다.")
            return false
        }

        layout = next
        rotateDragNonce()
        return true
    }

    private func replaceLayout(_ newLayout: DeckCore.Layout, message: String) {
        layout = newLayout
        drafts = [:]
        isProtected = false
        rotateDragNonce()
        status = EditorStatus(kind: .info, text: message)
    }

    private static func read(_ store: LayoutStore) -> ReadResult {
        do {
            return .loaded(try store.load())
        } catch {
            return .unreadable
        }
    }

    // MARK: Helpers

    private func rotateDragNonce() {
        dragNonce = UUID().uuidString
    }

    private func key(_ index: Int) -> SlotKey {
        SlotKey(profile: profile, index: index)
    }

    private func isSlot(_ index: Int) -> Bool {
        index >= 0 && index < DeckSpec.slotCount
    }

    private func storedDraft(at index: Int) -> TileDraft {
        guard let stored = tile(at: index) else { return .blank }
        return TileDraft(tile: stored)
    }
}

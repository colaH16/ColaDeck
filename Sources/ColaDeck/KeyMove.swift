import DeckCore
import SwiftUI

/// What dropping a key on another slot does.
enum KeyMove: Equatable {
    case move, swap
}

extension DeckSpec {
    /// The slot next to `index`, or nil at the edge. The storage of D200 stands to the right of all rows.
    static func neighbor(of index: Int, toward direction: MoveCommandDirection, grid: DeckGrid = .mk2) -> Int? {
        if grid == .d200 {
            let storage = grid.keyCount
            if index == storage { return direction == .left ? storage - 1 : nil }
            if direction == .right, let place = grid.position(of: index), place.column + place.span == grid.columns {
                return storage
            }
        }
        let step: DeckGrid.Direction
        switch direction {
        case .left: step = .left
        case .right: step = .right
        case .up: step = .up
        case .down: step = .down
        @unknown default: return nil
        }
        return grid.neighbor(of: index, toward: step)
    }
}

extension EditorModel {
    /// Whether the slot holds a key that may change its place. Back never does.
    func canMoveKey(at index: Int) -> Bool {
        guard !readOnly, slots.indices.contains(index), let entry = slots[index] else { return false }
        return entry.kind != .back
    }

    /// Whether another key may go here. An empty slot can hide input that is not saved yet.
    func acceptsKey(at index: Int) -> Bool {
        guard !readOnly, slots.indices.contains(index) else { return false }
        return slots[index] == nil ? !hasDraft(at: index) : canMoveKey(at: index)
    }

    /// Nil if this move is not allowed.
    func keyMove(from source: Int, to destination: Int) -> KeyMove? {
        guard source != destination, canMoveKey(at: source) else { return nil }
        return keyDrop(at: destination)
    }

    /// What dropping any other key here does, or nil if this is not allowed.
    func keyDrop(at destination: Int) -> KeyMove? {
        guard acceptsKey(at: destination) else { return nil }
        return slots[destination] == nil ? .move : .swap
    }

    /// Shown while a key is dragged over the slot. The drag does not tell which key it is.
    func dropText(at destination: Int) -> String {
        switch keyDrop(at: destination) {
        case .move?: return "놓으면 \(destination + 1)번 빈 칸으로 이동합니다."
        case .swap?: return "다른 키를 놓으면 \(destination + 1)번 키와 자리를 바꿉니다."
        case nil: return dropBlock(at: destination)
        }
    }

    /// Why this move is not allowed and what to do instead. Nil exactly when `keyMove` allows it.
    func moveBlock(from source: Int, to destination: Int?) -> String? {
        if let destination, keyMove(from: source, to: destination) != nil { return nil }
        if let editBlock { return editBlock }
        guard slots.indices.contains(source), let entry = slots[source] else {
            return hasDraft(at: source) ? "저장하지 않은 입력만 있는 칸입니다. 먼저 저장하세요."
                : "빈 칸은 옮길 수 없습니다. 키가 있는 칸을 고르세요."
        }
        if entry.kind == .back { return "뒤로 키는 옮길 수 없습니다. 다른 키를 고르세요." }
        guard let destination else { return "가장자리입니다. 다른 방향을 고르세요." }
        return source == destination ? "원래 자리입니다." : dropBlock(at: destination)
    }

    private func dropBlock(at destination: Int) -> String {
        if let editBlock { return editBlock }
        guard slots.indices.contains(destination) else { return "가장자리입니다. 다른 방향을 고르세요." }
        if slots[destination]?.kind == .back { return "\(destination + 1)번은 뒤로 키 자리입니다. 다른 칸을 고르세요." }
        return "\(destination + 1)번 칸에 저장하지 않은 입력이 있습니다. 먼저 저장하거나 되돌리세요."
    }

    /// Previews a move by keyboard, for the screen and for VoiceOver.
    func moveText(_ move: GridMove) -> String {
        if let block = moveBlock(from: move.source, to: move.target) { return "\(block) Esc로 취소" }
        return "\(move.source + 1)번 키: \(moveTitle(from: move.source, to: move.target)). Return으로 확정, Esc로 취소"
    }

    /// The same as dragging the key there.
    @discardableResult
    func moveKey(from source: Int, to destination: Int) -> Bool {
        guard keyMove(from: source, to: destination) != nil else { return false }
        return acceptDrop([dragPayload(for: source)], at: destination)
    }

    func moveTitle(from source: Int, to destination: Int) -> String {
        let place = "\(destination + 1)번" + (grid == .d200 && destination == grid.keyCount ? " 보관함" : "")
        switch keyMove(from: source, to: destination) {
        case .move?: return "\(place) 빈 칸으로 이동"
        case .swap?:
            let tile = slots[destination]?.tile
            let name = tile?.firstCaption ?? KeyIconName.name(of: tile?.symbol ?? "").map { "\($0) 아이콘" }
            return "\(place)과 바꾸기" + (name.map { " · \($0)" } ?? "")
        case nil:
            guard slots.indices.contains(destination) else { return place }
            if slots[destination]?.kind == .back { return "\(place) · 뒤로 키 고정" }
            return hasDraft(at: destination) ? "\(place) · 저장 안 된 입력 있음" : "\(place) · 이동할 수 없음"
        }
    }

    /// For the keyboard, menus and VoiceOver, where nothing else shows that a key has moved.
    @discardableResult
    func moveKeyAndAnnounce(from source: Int, to destination: Int?) -> Bool {
        if let destination, moveBlock(from: source, to: destination) == nil {
            let isMoved = moveKey(from: source, to: destination)
            // Saving can still fail, or be declined. The status tells.
            if isMoved { GridVoice.say(status.text) } else { GridVoice.refuse(status.text) }
            return isMoved
        }
        GridVoice.refuse(moveBlock(from: source, to: destination) ?? "이 키를 옮길 수 없습니다.")
        return false
    }
}

/// How the slot under a key that is being moved is marked. Not by color alone.
enum SlotDrop: Equatable {
    case allowed(KeyMove), blocked

    var symbol: String {
        switch self {
        case .allowed(.move): return "arrow.down.to.line"
        case .allowed(.swap): return "arrow.left.arrow.right"
        case .blocked: return "nosign"
        }
    }
}

/// Every place the key can go, as an alternative to dragging.
struct KeyMoveItems: View {
    @ObservedObject var model: EditorModel
    let source: Int

    var body: some View {
        ForEach(0..<DeckSpec.slotCount, id: \.self) { destination in
            if destination != source {
                Button(model.moveTitle(from: source, to: destination)) {
                    model.moveKeyAndAnnounce(from: source, to: destination)
                }
                .disabled(model.keyMove(from: source, to: destination) == nil)
            }
        }
    }
}

/// Offered by VoiceOver on the key itself.
struct KeyMoveActions: View {
    @ObservedObject var model: EditorModel
    let source: Int
    let onMoved: () -> Void

    private static let directions: [(name: String, direction: MoveCommandDirection)] = [
        ("왼쪽", .left), ("오른쪽", .right), ("위쪽", .up), ("아래쪽", .down)
    ]

    var body: some View {
        if model.grid == .d200 {
            let storage = model.grid.keyCount
            if source == storage {
                KeyMoveItems(model: model, source: source)
            } else if model.keyMove(from: source, to: storage) != nil {
                Button(model.moveTitle(from: source, to: storage)) {
                    if model.moveKeyAndAnnounce(from: source, to: storage) { onMoved() }
                }
            }
        }
        ForEach(Self.directions.indices, id: \.self) { position in
            let item = Self.directions[position]
            // Moves from and to the storage are offered above.
            if let destination = DeckSpec.neighbor(of: source, toward: item.direction, grid: model.grid),
               !model.isStorage(source), !model.isStorage(destination),
               model.keyMove(from: source, to: destination) != nil {
                Button("\(item.name) \(model.moveTitle(from: source, to: destination))") {
                    if model.moveKeyAndAnnounce(from: source, to: destination) { onMoved() }
                }
            }
        }
    }
}

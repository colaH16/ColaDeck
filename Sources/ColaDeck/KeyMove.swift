import Accessibility
import AppKit
import DeckCore
import SwiftUI

/// What dropping a key on another slot does.
enum KeyMove: Equatable {
    case move, swap
}

extension DeckSpec {
    /// The slot next to `index`, or nil at the edge.
    static func neighbor(of index: Int, toward direction: MoveCommandDirection) -> Int? {
        let column = index % columns, row = index / columns
        switch direction {
        case .left: return column > 0 ? index - 1 : nil
        case .right: return column < columns - 1 ? index + 1 : nil
        case .up: return row > 0 ? index - columns : nil
        case .down: return row < rows - 1 ? index + columns : nil
        @unknown default: return nil
        }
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
        guard source != destination, canMoveKey(at: source), acceptsKey(at: destination) else { return nil }
        return slots[destination] == nil ? .move : .swap
    }

    /// The same as dragging the key there.
    @discardableResult
    func moveKey(from source: Int, to destination: Int) -> Bool {
        guard keyMove(from: source, to: destination) != nil else { return false }
        return acceptDrop([dragPayload(for: source)], at: destination)
    }

    func moveTitle(from source: Int, to destination: Int) -> String {
        let place = "\(destination + 1)번"
        switch keyMove(from: source, to: destination) {
        case .move?: return "\(place) 빈 칸으로 이동"
        case .swap?:
            let name = KeyRenderer.visibleText(slots[destination]?.tile.title)
            return "\(place)과 바꾸기" + (name.map { " · \($0)" } ?? "")
        case nil:
            guard slots.indices.contains(destination) else { return place }
            if slots[destination]?.kind == .back { return "\(place) · 뒤로 키 고정" }
            return hasDraft(at: destination) ? "\(place) · 저장 안 된 입력 있음" : "\(place) · 이동할 수 없음"
        }
    }

    /// For the keyboard, menus and VoiceOver, where nothing else shows that a key has moved.
    func moveKeyAndAnnounce(from source: Int, to destination: Int?) {
        if let destination, moveKey(from: source, to: destination) {
            AccessibilityNotification.Announcement(status.text).post()
        } else {
            NSSound.beep()
            AccessibilityNotification.Announcement("이 키를 옮길 수 없습니다.").post()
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

    private static let directions: [(name: String, direction: MoveCommandDirection)] = [
        ("왼쪽", .left), ("오른쪽", .right), ("위쪽", .up), ("아래쪽", .down)
    ]

    var body: some View {
        ForEach(Self.directions.indices, id: \.self) { position in
            let item = Self.directions[position]
            if let destination = DeckSpec.neighbor(of: source, toward: item.direction),
               model.keyMove(from: source, to: destination) != nil {
                Button("\(item.name) \(model.moveTitle(from: source, to: destination))") {
                    model.moveKeyAndAnnounce(from: source, to: destination)
                }
            }
        }
    }
}

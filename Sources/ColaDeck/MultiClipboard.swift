import DeckCore
import Foundation

/// The clipboard never owns a live step. IDs from another list may already exist
/// here (for example, two lists created by “여기만 따로 복사”).
enum MultiPasteProblem: Error, Equatable {
    case missingStep, clipboardCleared, sourceChanged, destinationChanged, saveFirst, sameList, pendingMove, changedMove
    case source(MultiListProblem), destination(MultiListProblem)

    var text: String {
        switch self {
        case .missingStep: "복사할 단계를 먼저 선택하세요."
        case .clipboardCleared: "복사한 단계가 지워져 이동을 보류했습니다. ‘원본 유지’를 선택하면 현재 목록만 저장할 수 있습니다."
        case .sourceChanged: "원본이 바뀌었습니다. 원본 목록에서 다시 복사하세요."
        case .destinationChanged: "편집 중인 목록의 저장본이 바뀌었습니다. 닫고 다시 여세요."
        case .saveFirst: "단계를 복사하거나 이동하려면 먼저 목록을 저장하세요."
        case .sameList: "다른 목록에 붙여 넣으세요. 같은 목록에서는 단계 복제나 순서 이동을 사용하세요."
        case .pendingMove: "이동할 단계가 이미 있습니다. 저장하거나 이동을 취소한 뒤 다시 시도하세요."
        case .changedMove: "이동할 단계나 순서가 바뀌었습니다. 단계를 복구하거나 원본 유지를 선택하세요."
        case .source(let problem): "이동 후 원본 목록에 문제가 생깁니다. \(problem.text)"
        case .destination(let problem): problem.text
        }
    }
}

extension MultiAction {
    /// Copy the dependency as well as the shortcut, never a similarly named
    /// app or a step with the same ID in the destination.
    func copiesForPaste(of id: UUID) throws(MultiPasteProblem) -> [MultiStep] {
        guard let index = steps.firstIndex(where: { $0.id == id }),
              Set(steps.map(\.id)).count == steps.count else { throw .missingStep }
        var copy = steps[index]
        copy.id = UUID()
        guard case .shortcut(let chord, let opener) = copy.command else { return [copy] }
        guard var launch = steps.prefix(index).first(where: { $0.id == opener }),
              launch.command.openedAppPath != nil else {
            throw .destination(.step(index: index, .missingApp))
        }
        launch.id = UUID()
        copy.command = .shortcut(chord, openedBy: launch.id)
        return [launch, copy]
    }
}

extension MultiListEdit {
    func stepClip(_ id: UUID, cut: Bool, in board: Board) throws(MultiPasteProblem) -> EditorClip {
        guard let original, result == original, moving == nil else { throw .saveFirst }
        guard board.multi(original.id) == original else { throw .sourceChanged }
        guard steps.contains(where: { $0.id == id }) else { throw .missingStep }
        return .step(original, id, cut: cut)
    }

    /// A cut or Option-paste schedules removal of just the selected source step.
    /// A plain copy always leaves the source untouched.
    @discardableResult
    mutating func pasteStep(_ source: MultiAction, id: UUID, move: Bool,
                            in board: Board) throws(MultiPasteProblem) -> UUID {
        guard source.id != list.id else { throw .sameList }
        guard board.multi(source.id) == source else { throw .sourceChanged }
        if move, moving != nil { throw .pendingMove }
        let copies = try source.copiesForPaste(of: id)
        guard let selected = copies.last else { throw .missingStep }
        if move {
            var remaining = MultiListEdit(editing: source)
            remaining.remove(id)
            if let problem = remaining.problem(in: board) { throw .source(problem) }
        }
        try pasteSteps(copies, in: board)
        if move { moving = StepMove(original: source, stepID: id, inserted: copies) }
        return selected.id
    }

    /// A moved shortcut and its launcher must still be the exact inserted pair.
    /// Keep the move visible until explicitly cancelled, even after a destructive edit.
    func moveProblem(in board: Board, clipboard: EditorClip?) -> MultiPasteProblem? {
        guard let moving else { return nil }
        guard clipboard != nil else { return .clipboardCleared }
        guard case .step(let source, let id, _)? = clipboard, source == moving.original, id == moving.stepID,
              board.multi(moving.original.id) == moving.original else { return .sourceChanged }
        guard let first = moving.inserted.first, let index = steps.firstIndex(where: { $0.id == first.id }),
              steps[index...].starts(with: moving.inserted) else { return .changedMove }
        return nil
    }

    /// Validate the whole insertion before exposing it. One step may be pasted
    /// into an unfinished list, even before its name has been chosen.
    mutating func pasteSteps(_ incoming: [MultiStep], in board: Board) throws(MultiPasteProblem) {
        guard board.multi(list.id) == original else { throw .destinationChanged }
        guard !incoming.isEmpty else { throw .missingStep }
        guard steps.count + incoming.count <= Self.stepCounts.upperBound else { throw .destination(.tooManySteps) }
        let ids = (steps + incoming).map(\.id)
        guard Set(ids).count == ids.count else { throw .destination(.other) }
        var next = self
        for step in incoming { next.apply(step) }
        var trial = next
        trial.name = "0"
        if let problem = trial.problem(in: board), problem != .tooFewSteps { throw .destination(problem) }
        self = next
    }
}

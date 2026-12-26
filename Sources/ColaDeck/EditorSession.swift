import DeckCore
import SwiftUI

// MARK: - Saving everything

/// What came of saving all unsaved input at once.
enum SaveAllOutcome: Equatable {
    case saved
    /// Nothing is saved until the user accepts this change of press timing.
    case needsTiming(String)
    case failed(String)
}

extension EditorModel {
    /// Whether leaving now would lose anything, including a choice that is not finished yet.
    var needsReview: Bool { hasUnsavedInput || !unsavedLocations.isEmpty || preservedInputCount > 0 }

    /// Why nothing can be saved in the current view, or nil.
    var saveAllBlock: String? {
        if diagnostic != nil { return "배치를 열지 못해 지금은 저장할 수 없습니다." }
        if isProtected { return "다른 곳에서 파일이 바뀌어 지금은 저장할 수 없습니다." }
        if preview { return "잠금 미리보기에서는 저장할 수 없습니다. ‘배치 편집’으로 돌아가세요." }
        return nil
    }

    func saveEverything() -> SaveAllOutcome {
        // Preserved input is no draft of the empty board, so `saveAll` would find nothing to do.
        if diagnostic != nil, needsReview, let reason = saveAllBlock { return .failed(reason) }
        if let text = timingComparison { return .needsTiming(text) }
        if saveAll() { return needsReview ? .failed("저장하지 않은 입력이 남아 있습니다.") : .saved }
        if let text = timingComparison { return .needsTiming(text) }
        return .failed(status.text)
    }

    /// Accepts the timing on display, then saves whatever did not wait for it.
    func acceptTiming() -> SaveAllOutcome {
        guard timingComparison != nil else { return saveEverything() }
        // Checked first: a failed save can also leave nothing to review, and a cancelled one must not
        // ask about the same timing again.
        if confirmTimingChange() == .stopped || isProtected { return .failed(status.text) }
        return needsReview ? saveEverything() : .saved
    }
}

// MARK: - Session

/// The state of the editor's views that has to outlive its window.
@MainActor
final class EditorSession: ObservableObject {
    enum Purpose: Hashable {
        /// Only looks at the unsaved input.
        case check
        /// Reloads the board once the input is saved or given up.
        case reload
    }

    /// The editor shows one sheet at a time, because a second one could be dropped.
    enum Sheet: Hashable, Identifiable {
        case review(Purpose), history, timing
        var id: Self { self }
    }

    @Published var modeSwitch = InputModeSwitch()
    @Published private(set) var review: Purpose?
    /// Why the last attempt to save everything failed.
    @Published private(set) var failure: String?

    // MARK: Sheets

    func sheet(for model: EditorModel) -> Sheet? {
        // The failure view takes over, and asks about preserved input itself.
        guard model.diagnostic == nil else { return nil }
        // The review shows a timing comparison in place.
        if let review { return .review(review) }
        if model.historyWarning != nil { return .history }
        return model.timingComparison == nil ? nil : .timing
    }

    /// Closes the current sheet without saving, restoring or reloading anything.
    func dismissSheet(in model: EditorModel) {
        switch sheet(for: model) {
        case .review?:
            model.cancelTimingChange()
            endReview()
        case .history?: model.cancelHistory()
        case .timing?: model.cancelTimingChange()
        case nil: break
        }
    }

    func startReview() {
        failure = nil
        review = .check
    }

    private func endReview() {
        failure = nil
        review = nil
    }

    // MARK: Saving and reloading

    func saveAll(in model: EditorModel) {
        failure = nil
        follow(model.saveEverything(), in: model)
    }

    func confirmTiming(in model: EditorModel) {
        failure = nil
        follow(model.acceptTiming(), in: model)
    }

    private func follow(_ outcome: SaveAllOutcome, in model: EditorModel) {
        switch outcome {
        case .saved:
            let reloads = review == .reload
            endReview()
            if reloads { model.reload() }
        case .needsTiming:
            break // The open review, or a sheet of its own, shows it.
        case .failed(let reason):
            // Otherwise the review would come back once the board can be read again.
            guard model.diagnostic == nil else { return endReview() }
            failure = reason
            if review == nil { review = .check }
        }
    }

    /// Reloads at once only if nothing gets lost.
    func requestReload(of model: EditorModel) {
        guard model.diagnostic == nil else { return model.retryLoad() }
        guard model.needsReview else { return model.reload() }
        failure = nil
        review = .reload
    }

    func discardAndReload(_ model: EditorModel) {
        guard review == .reload else { return }
        endReview()
        cancelSelection(in: model)
        model.reload()
    }

    // MARK: Unfinished selection

    func isUnfinished(in model: EditorModel) -> Bool {
        !model.readOnly && modeSwitch.isUnfinished(for: model.draft)
    }

    /// Returns to the input the draft still has.
    func cancelSelection(in model: EditorModel) {
        modeSwitch.reset()
        model.setIncomplete(false)
    }

    // MARK: History

    /// What undo would change. An unfinished selection comes first, since the model does not know it.
    func undoTarget(in model: EditorModel) -> String? {
        guard !model.readOnly else { return nil }
        return isUnfinished(in: model) ? "고르던 동작 취소" : model.undoTitle
    }

    func redoTarget(in model: EditorModel) -> String? {
        model.readOnly || isUnfinished(in: model) ? nil : model.redoTitle
    }

    /// Returns whether there was anything to do.
    @discardableResult
    func perform(_ command: HistoryCommand, in model: EditorModel) -> Bool {
        guard sheet(for: model) == nil else { return false }
        switch command {
        case .undo:
            guard undoTarget(in: model) != nil else { return false }
            if isUnfinished(in: model) {
                cancelSelection(in: model)
                // Undo also works from the display tab, where no input picker can restore this mode.
                modeSwitch = model.openingSwitch
            } else {
                model.undo()
            }
        case .redo:
            guard redoTarget(in: model) != nil else { return false }
            model.redo()
        }
        return true
    }

    // MARK: Locations

    /// The key of an unsaved location, or nil if it is not found.
    func slot(of location: String, in model: EditorModel) -> (page: UUID, index: Int)? {
        model.draftEntries.first {
            location.hasPrefix(BoardPlace.location(of: $0.index, on: $0.page, in: model.layout))
        }.map { ($0.page, $0.index) }
    }

    /// Closes the review and shows the key. Its input stays unsaved.
    func open(_ location: String, in model: EditorModel) {
        guard let slot = slot(of: location, in: model) else { return }
        dismissSheet(in: model)
        if model.preview { model.activeProfile = .normal }
        if model.page != slot.page { model.navigate(to: slot.page) }
        if model.page == slot.page { model.select(slot.index) }
    }
}

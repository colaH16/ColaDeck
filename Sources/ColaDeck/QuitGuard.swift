import AppKit

/// Asks about unsaved input before the app quits. Runs before anything is shut down, and answers
/// synchronously, so cancelling leaves the device, the connections and the input as they were.
@MainActor
struct QuitGuard {
    enum Choice {
        case saveAll, discard, cancel
    }

    struct Question: Equatable {
        let locations: [String]
        /// Why nothing can be saved now, or nil.
        let block: String?
        /// Keys whose input is set aside while the board cannot be read. Their places are not shown.
        var preserved = 0
        var device: String?
    }

    let ask: @MainActor (Question) -> Choice
    /// Shows how the press timing would change, and returns whether the user accepts it.
    let confirmTiming: @MainActor (String) -> Bool
    let report: @MainActor (String) -> Void

    /// Unsaved input of an open settings sheet comes first: its own dialog cannot answer synchronously,
    /// so this quit is cancelled and `reveal` brings the dialog into view.
    func allowsQuit(_ model: EditorModel, settings: OpenSettings, reveal: () -> Void) -> Bool {
        guard !settings.askBeforeQuit() else {
            reveal()
            return false
        }
        return allowsQuit(model)
    }

    /// Ask separately so a damaged board never prevents saving the other. A discard answer
    /// only permits termination. If a later question is cancelled, no input was thrown away.
    func allowsQuit(_ workspace: EditorWorkspace, settings: OpenSettings, reveal: () -> Void) -> Bool {
        guard !settings.askBeforeQuit() else {
            reveal()
            return false
        }
        // The last typed characters belong to the input that is asked about. A character still being
        // composed is not part of it yet, and would be lost without a question.
        switch workspace.current.navigationInput() {
        case .composing:
            report("글자 조합을 마친 뒤 다시 종료하세요.")
            return false
        case .text:
            // The model may look clean while the field still holds text that it has not received.
            guard workspace.current.finishTextInput() else {
                report("입력 중인 글자를 반영하지 못했습니다. 편집 창에서 입력을 마친 뒤 다시 종료하세요.")
                return false
            }
        case .recording, .idle: break
        }
        let other = workspace.selected == .mk2 ? workspace.d200 : workspace.mk2
        return allowsQuit(workspace.current, label: workspace.selected.editorName)
            && allowsQuit(other, label: other.grid.editorName)
    }

    /// False keeps the app running with all input that was not saved.
    func allowsQuit(_ model: EditorModel, label: String? = nil) -> Bool {
        guard model.needsReview else { return true }
        let question = Question(locations: model.unsavedLocations, block: model.saveAllBlock,
                                preserved: model.preservedInputCount, device: label)
        switch ask(question) {
        case .cancel: return false
        case .discard: return true
        case .saveAll:
            guard question.block == nil else { return false }
            return save(model)
        }
    }

    private func save(_ model: EditorModel) -> Bool {
        // A comparison that is already open may cover only one key. Accepting it would save that key
        // before the others are checked, so everything is staged and compared together instead.
        model.cancelTimingChange()
        var outcome = model.saveEverything()
        // The board changes its timing only once, so a second question already means a new comparison.
        for _ in 0..<2 {
            guard case .needsTiming(let text) = outcome else { break }
            guard confirmTiming(text) else {
                model.cancelTimingChange()
                return false
            }
            outcome = model.acceptTiming()
        }
        switch outcome {
        case .saved: return true
        case .needsTiming:
            model.cancelTimingChange()
            report("누르기 시간 변경을 저장하지 못했습니다.")
        case .failed(let reason): report(reason)
        }
        return false
    }
}

// MARK: - Settings sheets

/// A settings sheet whose input is lost if the app quits before it is applied.
@MainActor
protocol QuitReviewable: AnyObject {
    var isDirty: Bool { get }
    /// Shows the sheet's own question about its unsaved input.
    func askBeforeQuit()
}

/// The settings sheet that is open now. It is held weakly and only while it is on screen, so a closed
/// sheet can never keep the app from quitting.
@MainActor
final class OpenSettings {
    static let shared = OpenSettings()

    private weak var session: (any QuitReviewable)?

    func opened(_ session: any QuitReviewable) { self.session = session }

    /// A sheet can disappear after the next one has appeared, and must not remove that one.
    func closed(_ session: any QuitReviewable) {
        if self.session === session { self.session = nil }
    }

    /// Returns whether the open sheet has unsaved input and now asks about it.
    func askBeforeQuit() -> Bool {
        guard let session, session.isDirty else { return false }
        session.askBeforeQuit()
        return true
    }
}

// MARK: - Alerts

extension QuitGuard {
    private static let shownLocations = 8
    private static let escape = "\u{1b}"

    /// Alerts instead of sheets, because the editor window may be closed.
    static func alerts() -> QuitGuard {
        QuitGuard(ask: { showQuestion($0) }, confirmTiming: { showTiming($0) }, report: { showFailure($0) })
    }

    static func title(_ question: Question) -> String {
        let count = question.locations.count + question.preserved
        return count == 0 ? "저장하지 않은 입력이 있습니다" : "저장하지 않은 입력이 \(count)곳에 있습니다"
    }

    static func details(_ question: Question) -> String {
        var lines = question.locations.prefix(shownLocations).map { "• \($0)" }
        let rest = question.locations.count - shownLocations
        if rest > 0 { lines.append("외 \(rest)곳") }
        if let block = question.block { lines += lines.isEmpty ? [block] : ["", block] }
        return lines.joined(separator: "\n")
    }

    private static func showQuestion(_ question: Question) -> Choice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = (question.device.map { $0 + " · " } ?? "") + title(question)
        alert.informativeText = details(question)
        var choices: [Choice] = []
        if question.block == nil {
            alert.addButton(withTitle: question.device == nil ? "모두 저장 후 종료" : "이 배치 모두 저장")
            choices.append(.saveAll)
        }
        alert.addButton(withTitle: "취소").keyEquivalent = escape
        choices.append(.cancel)
        let discard = alert.addButton(withTitle: question.device == nil ? "저장하지 않고 종료" : "이 배치 저장 안 함")
        discard.hasDestructiveAction = true
        discard.keyEquivalent = ""
        choices.append(.discard)
        let index = run(alert)
        return choices.indices.contains(index) ? choices[index] : .cancel
    }

    private static func showTiming(_ text: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "누르기 시간이 바뀝니다"
        alert.informativeText = "저장하면 배치의 모든 키가 공통 롱클릭 타이밍을 씁니다. 확인하기 전에는 저장하지 않습니다."
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 460, height: 240)
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.string = text
        }
        alert.accessoryView = scroll
        alert.addButton(withTitle: "시간을 바꾸고 저장")
        alert.addButton(withTitle: "취소").keyEquivalent = escape
        return run(alert) == 0
    }

    private static func showFailure(_ reason: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "저장하지 못해 종료하지 않았습니다"
        alert.informativeText = "\(reason)\n입력한 내용은 그대로 있습니다."
        alert.addButton(withTitle: "확인")
        _ = run(alert)
    }

    /// The position of the chosen button.
    private static func run(_ alert: NSAlert) -> Int {
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }
}

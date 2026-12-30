import DeckCore
import SwiftUI

/// The app retains both models even when no editor window is open. USB, automatic connection
/// and the menu bar always use mk2. Selection only routes the window and its settings.
@MainActor
final class EditorWorkspace: ObservableObject {
    let mk2: EditorModel
    let d200: EditorModel
    let mk2Session = EditorSession()
    let d200Session = EditorSession()
    @Published private(set) var selected: DeckGrid = .mk2

    init(root: URL, confirmPageExposure: @escaping ([String]) -> Bool = { _ in false }) {
        mk2 = EditorModel(store: BoardStore(url: root.appending(path: "board.json")),
                          confirmPageExposure: confirmPageExposure)
        d200 = EditorModel(store: BoardStore(url: root.appending(path: "D200/board.json"), grid: .d200),
                           confirmPageExposure: confirmPageExposure)
        d200.navigationLinked = false
        mk2.linkClipboard(with: d200)
    }

    var current: EditorModel { selected == .mk2 ? mk2 : d200 }
    var session: EditorSession { selected == .mk2 ? mk2Session : d200Session }

    /// Returns false, with everything as it was, while an open sheet or unfinished typing needs the editor.
    /// A damaged board never keeps the other one from being shown.
    @discardableResult
    func select(_ grid: DeckGrid) -> Bool {
        guard selected != grid else { return true }
        guard session.sheet(for: current) == nil else { return false }
        switch current.navigationInput() {
        case .composing, .recording: return false
        case .text: guard current.finishTextInput() else { return false }
        case .idle: break
        }
        // An undo still checking its targets must not be applied, or ask, behind the other editor.
        current.cancelHistory()
        current.retireEditorInteractions()
        selected = grid
        return true
    }
}

extension EditorModel {
    func isStorage(_ index: Int) -> Bool { grid == .d200 && index == grid.keyCount }

    /// On every page and folder, even while it is empty. The lock screen has no storage.
    var showsStorage: Bool { grid == .d200 && !preview }
}

extension DeckGrid {
    var editorName: String { self == .mk2 ? "MK.2" : "D200" }

    func editorWidth(of index: Int, side: CGFloat, gap: CGFloat) -> CGFloat {
        let span = CGFloat(position(of: index)?.span ?? 1)
        return side * span + gap * (span - 1)
    }
}

struct EditorWindow: View {
    @ObservedObject var workspace: EditorWorkspace
    let device: DeckController

    var body: some View {
        Editor(model: workspace.current, device: device, session: workspace.session)
            .environment(\.multiTester, workspace.selected == .mk2 ? device.multiTest : nil)
            // Never reuse a field, responder or pending sheet for another model's first page.
            .id(workspace.selected)
    }
}

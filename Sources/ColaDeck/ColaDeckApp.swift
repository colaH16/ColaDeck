import AppKit
import DeckCore
import SwiftUI

@main
struct ColaDeckApp: App {
    @NSApplicationDelegateAdaptor(DeckController.self) private var device
    private var editor: EditorModel { device.editor }
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        // Here instead of in the window, because the menu bar needs it even if the window never appears.
        let _ = device.menuBar.onOpenEditor { [openWindow] in openWindow(id: "editor") }

        Window("ColaDeck", id: "editor") {
            Editor(model: editor, device: device, session: device.editorSession)
                .frame(minWidth: 960, minHeight: 640)
                .environment(\.multiTester, device.multiTest)
                .background(EditorWindowAnchor(menuBar: device.menuBar).frame(width: 0, height: 0))
        }
        .defaultSize(width: 1040, height: 690)
        .windowResizability(.contentMinSize)
    }
}

/// Only restore the editor when it is minimized. Other app windows keep their own state.
private struct EditorWindowAnchor: NSViewRepresentable {
    let menuBar: MenuBarController

    func makeNSView(context: Context) -> NSView {
        let anchor = NSView(frame: .zero)
        menuBar.editorAnchor = anchor
        return anchor
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

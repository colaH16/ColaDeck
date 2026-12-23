import AppKit
import DeckCore
import SwiftUI

@main
struct ColaDeckApp: App {
    @StateObject private var editor = EditorModel(
        store: LayoutStore(url: URL.applicationSupportDirectory
            .appending(path: "ColaDeck/layout.json"))
    )
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("ColaDeck", id: "editor") {
            Editor(model: editor)
                .frame(minWidth: 890, minHeight: 560)
        }
        .defaultSize(width: 960, height: 620)
        .windowResizability(.contentMinSize)

        MenuBarExtra("ColaDeck", systemImage: "square.grid.3x3.fill") {
            Button("키 배치 편집…") {
                openWindow(id: "editor")
                NSApp.activate(ignoringOtherApps: true)
            }
            .keyboardShortcut("e")
            Divider()
            Button("ColaDeck 종료") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
    }
}

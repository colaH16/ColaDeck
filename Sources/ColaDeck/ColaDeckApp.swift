import AppKit
import DeckCore
import SwiftUI

@main
struct ColaDeckApp: App {
    @NSApplicationDelegateAdaptor(DeckController.self) private var device
    @StateObject private var editor = EditorModel(
        store: BoardStore(url: URL.applicationSupportDirectory
            .appending(path: "ColaDeck/board.json"))
    )
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("ColaDeck", id: "editor") {
            Editor(model: editor, device: device)
                .frame(minWidth: 960, minHeight: 640)
        }
        .defaultSize(width: 1040, height: 690)
        .windowResizability(.contentMinSize)

        MenuBarExtra("ColaDeck", systemImage: "square.grid.3x3.fill") {
            Button("키 배치 편집…") {
                openWindow(id: "editor")
                NSApp.activate(ignoringOtherApps: true)
            }
            .keyboardShortcut("e")
            Text(device.status)
            Button(device.isConnected ? "USB 반납" : "MK.2 연결") { device.toggle(editor: editor) }
                .disabled(device.stopping)
            Divider()
            Button("ColaDeck 종료") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
    }
}

import AppKit
import DeckCore
import SwiftUI

/// AC-089. The `coladeck` command is a link to this same executable. It must be recognized before
/// SwiftUI creates the app and its delegate, which would start USB, services and the menu bar.
@main
enum ColaDeckMain {
    @MainActor
    static func main() {
        if let command = BackupCommand(arguments: CommandLine.arguments) { command.start() }
        ColaDeckApp.main()
    }
}

struct ColaDeckApp: App {
    @NSApplicationDelegateAdaptor(DeckController.self) private var device
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        // Here instead of in the window, because the menu bar needs it even if the window never appears.
        let _ = device.menuBar.onOpenEditor { [openWindow] in openWindow(id: "editor") }
        let _ = device.menuBar.onOpenProfiles { [openWindow] in ProfileManagementWindow.open(with: openWindow) }

        Window("ColaDeck", id: "editor") {
            EditorWindow(workspace: device.workspace, device: device)
                .frame(minWidth: 960, minHeight: 640)
                .background(EditorWindowAnchor(menuBar: device.menuBar).frame(width: 0, height: 0))
        }
        .defaultSize(width: 1040, height: 690)
        .windowResizability(.contentMinSize)

        Window("프로필 관리", id: ProfileManagementWindow.id) {
            ProfileManagementWindow(device: device)
        }
        .defaultSize(width: 660, height: 540)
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

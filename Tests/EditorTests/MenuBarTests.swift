import AppKit
import Testing
@testable import ColaDeck

// AC-004, AC-045, AC-050
// The icon is never installed, so nothing appears in the menu bar and no window, device or service is used.

@MainActor
private final class Calls {
    var log: [String] = []
    var mayShow = true
    var device = MenuBarController.Device(status: "USB 연결 안 됨")

    func controller() -> MenuBarController {
        let result = MenuBarController(activate: {
            self.log.append("activate")
            return self.mayShow
        })
        result.onOpenEditor { self.log.append("window") }
        result.follow({ self.device }, toggle: { self.log.append("toggle") },
                      stopRecovery: { self.log.append("stop recovery") },
                      handoff: { self.log.append("elgato") })
        return result
    }
}

@MainActor
struct MenuBarTests {
    private typealias Click = MenuBarController.Click

    @Test func primaryClickAndPressOpenTheEditor() {
        for type in [NSEvent.EventType.leftMouseUp, .leftMouseDown, .keyDown] {
            #expect(Click(type: type) == .editor)
            // Other modifiers do not hide the editor behind the menu.
            #expect(Click(type: type, modifiers: [.command, .option, .shift, .capsLock]) == .editor)
        }
        // VoiceOver presses the button without an event of its own.
        #expect(Click(type: nil) == .editor)
        #expect(Click(type: nil, modifiers: .control) == .editor)
        #expect(Click(type: .applicationDefined) == .editor)
    }

    @Test func secondaryAndControlClickOpenTheMenu() {
        #expect(Click(type: .rightMouseUp) == .menu)
        #expect(Click(type: .rightMouseDown) == .menu)
        #expect(Click(type: .leftMouseUp, modifiers: .control) == .menu)
        #expect(Click(type: .leftMouseUp, modifiers: [.control, .shift]) == .menu)
        #expect(Click(type: .keyDown, modifiers: .control) == .menu)
    }

    @Test func everyPrimaryClickAsksForTheSameWindowOnce() {
        let calls = Calls(), menuBar = calls.controller()
        menuBar.handle(.editor)
        #expect(calls.log == ["activate", "window"])
        menuBar.handle(.editor)
        #expect(calls.log == ["activate", "window", "activate", "window"])
    }

    @Test func openAlertKeepsTheEditorBack() {
        let calls = Calls(), menuBar = calls.controller()
        calls.mayShow = false
        menuBar.handle(.editor)
        #expect(calls.log == ["activate"])
    }

    @Test func menuClickOnlyRefreshesTheMenu() {
        let calls = Calls(), menuBar = calls.controller()
        calls.device.status = "MK.2 연결 중…"
        menuBar.handle(.menu)
        #expect(calls.log.isEmpty)
        #expect(menuBar.menu.items[1].title == "MK.2 연결 중…")
    }

    @Test func menuKeepsItsEntriesAndShortcuts() {
        let calls = Calls(), menuBar = calls.controller(), items = menuBar.menu.items
        #expect(items.map(\.title) == ["키 배치 편집…", "USB 연결 안 됨", "MK.2 연결", "Elgato 열기", ElgatoHandoff.notice, "", "ColaDeck 종료"])
        #expect(items.map(\.isSeparatorItem) == [false, false, false, false, false, true, false])
        #expect(items.map(\.keyEquivalent) == ["e", "", "", "", "", "", "q"])
        #expect(items[0].isEnabled && !items[1].isEnabled && items[2].isEnabled && items[3].isEnabled && !items[4].isEnabled && items[6].isEnabled)
        #expect(items[0].target === menuBar && items[0].action == #selector(MenuBarController.openEditor))
        #expect(items[2].target === menuBar && items[2].action == #selector(MenuBarController.toggleDevice))
        #expect(items[6].target == nil && items[6].action == #selector(NSApplication.terminate(_:)))
    }

    @Test func handoffDoesNotReplaceThePlainReturnOrActOnStaleLabels() {
        let calls = Calls(), bar = calls.controller()
        let item = bar.menu.items[3]
        #expect(item.target === bar && item.action == #selector(MenuBarController.openElgato))
        calls.device.isConnected = true
        bar.openElgato()
        #expect(calls.log.isEmpty)
        bar.refresh()
        #expect(item.title == "USB 반납 후 Elgato 열기")
        bar.openElgato()
        calls.device.handingOff = true
        bar.openElgato()
        bar.toggleDevice()
        bar.refresh()
        #expect(!item.isEnabled && !bar.menu.items[2].isEnabled)
        calls.device.handingOff = false
        calls.device.stopping = true
        bar.openElgato()
        #expect(calls.log == ["elgato"])
    }

    @Test func toggleFollowsTheDeviceAndWaitsWhileStopping() {
        let calls = Calls(), menuBar = calls.controller(), toggle = menuBar.menu.items[2]
        menuBar.toggleDevice()
        #expect(calls.log == ["toggle"])

        calls.device = .init(status: "반납 중…", isConnected: true, stopping: true)
        // Even before the menu has been redrawn.
        menuBar.toggleDevice()
        #expect(calls.log == ["toggle"])
        menuBar.refresh()
        #expect(toggle.title == "USB 반납" && !toggle.isEnabled)

        calls.device = .init(status: "USB 반납 완료")
        menuBar.refresh()
        #expect(toggle.title == "MK.2 연결" && toggle.isEnabled)
        menuBar.toggleDevice()
        #expect(calls.log == ["toggle", "toggle"])
    }

    @Test func cannotConnectWithProtectedBoard() {
        let calls = Calls(), menuBar = calls.controller()
        calls.device.isBoardBlocked = true
        menuBar.toggleDevice()
        menuBar.refresh()
        #expect(!menuBar.menu.items[2].isEnabled)
        menuBar.toggleDevice()
        #expect(calls.log.isEmpty)
    }

    @Test func staleMenuDoesNotInvertTheConnectionCommand() {
        let calls = Calls(), menuBar = calls.controller()
        calls.device.isConnected = true
        menuBar.toggleDevice()
        #expect(calls.log.isEmpty)
        menuBar.refresh()
        calls.device.isConnected = false
        menuBar.toggleDevice()
        #expect(calls.log.isEmpty)
    }

    // Each attempt can connect and release the device, which must not take the stop command away.
    @Test(arguments: [false, true], [false, true])
    func recoveryIsStoppedInsteadOfToggled(isConnected: Bool, stopping: Bool) {
        let calls = Calls(), menuBar = calls.controller(), line = menuBar.menu.items[2]
        calls.device = .init(status: "복구 중…", isConnected: isConnected, stopping: stopping, recovering: true)
        menuBar.refresh()
        #expect(line.title == "자동 복구 중지" && line.isEnabled)
        #expect(menuBar.menu.items[1].title == "복구 중…" && calls.log.isEmpty)
        // The next attempt has already begun or ended, but the command is still the same.
        calls.device.isConnected.toggle()
        menuBar.toggleDevice()
        #expect(calls.log == ["stop recovery"])

        calls.device = .init(status: "USB 연결 안 됨")
        menuBar.refresh()
        #expect(line.title == "MK.2 연결" && line.isEnabled)
        menuBar.toggleDevice()
        #expect(calls.log == ["stop recovery", "toggle"])
    }

    @Test(arguments: [false, true])
    func staleStopNeitherConnectsNorDisconnects(_ isConnected: Bool) {
        let calls = Calls(), menuBar = calls.controller()
        calls.device.recovering = true
        menuBar.refresh()
        // The recovery has succeeded or given up, but the menu still offers to stop it.
        calls.device = .init(status: "", isConnected: isConnected)
        menuBar.toggleDevice()
        #expect(calls.log.isEmpty)
    }

    @Test(arguments: [false, true])
    func staleToggleDoesNotStopARecovery(_ isConnected: Bool) {
        let calls = Calls(), menuBar = calls.controller()
        calls.device.isConnected = isConnected
        menuBar.refresh()
        calls.device.recovering = true
        menuBar.toggleDevice()
        #expect(calls.log.isEmpty)
        menuBar.refresh()
        menuBar.toggleDevice()
        #expect(calls.log == ["stop recovery"])
    }

    @Test func menuDoesNotKeepItsOwnerAlive() {
        let calls = Calls()
        weak var released: MenuBarController?
        autoreleasepool {
            let menuBar = calls.controller()
            menuBar.handle(.editor)
            released = menuBar
        }
        #expect(released == nil)
    }
}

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
    var d200 = D200Link(status: "연결 안 됨")
    var pairs = MenuBarController.Pairs()
    var result = MenuBarController.D200Result(profile: .d200, isUsable: true)
    var accepts = true
    var isD200Assigned = false
    var whileAsking: () -> Void = {}

    func controller() -> MenuBarController {
        let result = MenuBarController(activate: {
            self.log.append("activate")
            return self.mayShow
        })
        result.onOpenEditor { self.log.append("window") }
        result.follow({ self.device }, toggle: { self.log.append("toggle") },
                      stopRecovery: { self.log.append("stop recovery") },
                      handoff: { self.log.append("elgato") })
        result.followD200({ self.d200 }, connect: { self.log.append("connect D200") },
                          disconnect: { self.log.append("disconnect D200") },
                          confirm: {
                              self.log.append("confirm D200")
                              self.whileAsking()
                              return self.accepts
                          }, connectDiagnostic: { self.log.append("diagnose D200") },
                          confirmDiagnostic: {
                              self.log.append("confirm diagnosis")
                              self.whileAsking()
                              return self.accepts
                          })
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
        #expect(items.map(\.title) == ["키 배치 편집…", "USB 연결 안 됨", "MK.2 연결", "Elgato 열기", ElgatoHandoff.notice, "",
                                        "D200 · 연결 안 됨", "D200 일반 연결…", "D200 진단 연결…", "", "ColaDeck 종료"])
        #expect(items.map(\.isSeparatorItem) == [false, false, false, false, false, true, false, false, false, true, false])
        #expect(items.map(\.keyEquivalent) == ["e", "", "", "", "", "", "", "", "", "", "q"])
        #expect(items[0].isEnabled && !items[1].isEnabled && items[2].isEnabled && items[3].isEnabled && !items[4].isEnabled && items[10].isEnabled)
        // Without an approved helper there is nothing to connect with.
        #expect(!items[6].isEnabled && !items[7].isEnabled && !items[8].isEnabled)
        #expect(items[8].target === menuBar && items[8].action == #selector(MenuBarController.diagnoseD200))
        #expect(items[7].target === menuBar && items[7].action == #selector(MenuBarController.toggleD200))
        #expect(items[0].target === menuBar && items[0].action == #selector(MenuBarController.openEditor))
        #expect(items[2].target === menuBar && items[2].action == #selector(MenuBarController.toggleDevice))
        #expect(items[10].target == nil && items[10].action == #selector(NSApplication.terminate(_:)))
    }

    // MARK: D200

    @Test func diagnosisHasItsOwnCommandAndWarning() {
        let calls = Calls(), menuBar = calls.controller()
        menuBar.diagnoseD200()
        #expect(calls.log.isEmpty)

        calls.d200.isHelperReady = true
        menuBar.refresh()
        #expect(menuBar.d200DiagnosticLine.isEnabled)
        calls.accepts = false
        menuBar.diagnoseD200()
        #expect(calls.log == ["activate", "confirm diagnosis"])

        calls.log = []
        calls.accepts = true
        menuBar.diagnoseD200()
        #expect(calls.log == ["activate", "confirm diagnosis", "diagnose D200"])

        calls.log = []
        calls.whileAsking = { calls.d200.isHelperReady = false }
        menuBar.diagnoseD200()
        #expect(calls.log == ["activate", "confirm diagnosis"])
    }

    @Test(arguments: D200LinkMode.allCases)
    func modeChangesOnlyAfterADisconnect(_ mode: D200LinkMode) {
        let calls = Calls(), menuBar = calls.controller()
        calls.d200 = D200Link(status: "D200 연결됨", isConnected: true, isHelperReady: true, mode: mode)
        // Even before the menu has been redrawn.
        menuBar.diagnoseD200()
        menuBar.refresh()
        menuBar.diagnoseD200()
        #expect(calls.log.isEmpty && !menuBar.d200DiagnosticLine.isEnabled)
        #expect(menuBar.d200DiagnosticLine.toolTip == D200LinkMode.changeNote)
        #expect(menuBar.d200DiagnosticLine.state == (mode == .diagnostic ? .on : .off))
        #expect(menuBar.menu.items[6].title == "D200 연결됨 · \(mode.title)")
        menuBar.toggleD200()
        #expect(calls.log == ["disconnect D200"])
    }

    @Test func d200ResultHasItsOwnLineAndNeverOutlivesItsContext() {
        let calls = Calls(), menuBar = calls.controller(), line = menuBar.d200ResultLine
        calls.d200 = D200Link(status: "D200 연결됨 · 일반 사용", isConnected: true, mode: .normal)
        menuBar.followD200Result { calls.result }
        #expect(line.isHidden && !line.isEnabled && menuBar.menu.index(of: line) == 7)

        calls.result.notice = "실패"
        menuBar.refresh()
        #expect(!line.isHidden && line.title == "D200 최근 동작 · 실패")
        #expect(menuBar.menu.items[6].title == "D200 연결됨 · 일반 사용 · 일반 연결")
        menuBar.refresh()
        #expect(!line.isHidden)

        // Locked, disconnected or for diagnosis. The old result does not come back afterwards.
        calls.result.isUsable = false
        menuBar.refresh()
        #expect(line.isHidden && line.title.isEmpty)
        calls.result.notice = "잠금 중 결과"
        menuBar.refresh()
        calls.result.isUsable = true
        menuBar.refresh()
        #expect(line.isHidden)
        calls.result.notice = "완료"
        menuBar.refresh()
        #expect(line.title == "D200 최근 동작 · 완료")

        calls.result.profile = .mk2
        menuBar.refresh()
        #expect(line.isHidden)
        calls.result.notice = "전송 중"
        menuBar.refresh()
        calls.result.notice = "완료"
        menuBar.refresh()
        #expect(!line.isHidden && line.title == "D200 최근 동작 · 완료")
        calls.result.notice = ""
        menuBar.refresh()
        #expect(line.isHidden)
    }

    @Test func bothD200AreConnectedInTheChosenMode() {
        let calls = Calls(), menuBar = calls.controller()
        menuBar.followPairs({ calls.pairs }, connectMK2: {}, connectD200: { calls.log.append("connect both") },
                            disconnectD200: { calls.log.append("disconnect both") },
                            connectD200Diagnostic: { calls.log.append("diagnose both") })
        #expect(menuBar.bothD200Line.title == "D200 두 대 일반 연결…")
        #expect(menuBar.bothD200DiagnosticLine.title == "D200 두 대 진단 연결…")
        menuBar.diagnoseBothD200()
        #expect(calls.log.isEmpty && !menuBar.bothD200DiagnosticLine.isEnabled)

        calls.pairs.canConnectD200 = true
        menuBar.refresh()
        #expect(menuBar.bothD200DiagnosticLine.isEnabled)
        menuBar.toggleBothD200()
        #expect(calls.log == ["activate", "confirm D200", "connect both"])
        calls.log = []
        menuBar.diagnoseBothD200()
        #expect(calls.log == ["activate", "confirm diagnosis", "diagnose both"])

        calls.log = []
        calls.pairs = .init(isD200Active: true)
        menuBar.diagnoseBothD200()
        menuBar.refresh()
        menuBar.diagnoseBothD200()
        #expect(calls.log.isEmpty && !menuBar.bothD200DiagnosticLine.isEnabled)
        menuBar.toggleBothD200()
        #expect(calls.log == ["disconnect both"])
    }

    @Test func d200ConnectsOnlyAfterTheWarning() {
        let calls = Calls(), menuBar = calls.controller()
        menuBar.toggleD200()
        #expect(calls.log.isEmpty)

        calls.d200.isHelperReady = true
        menuBar.refresh()
        #expect(menuBar.menu.items[7].isEnabled)
        calls.accepts = false
        menuBar.toggleD200()
        #expect(calls.log == ["activate", "confirm D200"])

        calls.log = []
        calls.accepts = true
        menuBar.toggleD200()
        #expect(calls.log == ["activate", "confirm D200", "connect D200"])

        // Another alert has to be answered first.
        calls.log = []
        calls.mayShow = false
        menuBar.toggleD200()
        #expect(calls.log == ["activate"])
    }

    @Test func d200ChangeDuringTheWarningStopsTheConnection() {
        let calls = Calls(), menuBar = calls.controller()
        calls.d200.isHelperReady = true
        calls.whileAsking = { calls.d200.isHelperReady = false }
        menuBar.toggleD200()
        #expect(calls.log == ["activate", "confirm D200"])
    }

    @Test(arguments: [false, true])
    func d200DisconnectsWithoutTouchingTheMK2(isBusy: Bool) {
        let calls = Calls(), menuBar = calls.controller(), items = menuBar.menu.items
        calls.device.isConnected = true
        calls.d200 = D200Link(status: "D200 진단 중", isConnected: true, isBusy: isBusy)
        // The menu still offers to connect.
        menuBar.toggleD200()
        #expect(calls.log.isEmpty)
        menuBar.refresh()
        #expect(items[6].title == "D200 진단 중" && items[7].title == "D200 연결 해제" && items[7].isEnabled)
        #expect(items[2].title == "USB 반납")
        menuBar.toggleD200()
        #expect(calls.log == ["disconnect D200"])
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

    // MARK: Decks without a profile

    @Test func unassignedStreamDeckCannotBeConnected() {
        let calls = Calls(), menuBar = calls.controller(), items = menuBar.menu.items
        menuBar.followPairs({ calls.pairs }, connectMK2: { calls.log.append("both MK.2") }, connectD200: {},
                            disconnectD200: {})
        calls.d200.isHelperReady = true
        calls.device.isAssigned = false
        // Even before the menu has been redrawn.
        menuBar.toggleDevice()
        menuBar.connectBothMK2()
        menuBar.refresh()
        menuBar.toggleDevice()
        menuBar.connectBothMK2()
        #expect(calls.log.isEmpty && !items[2].isEnabled && !menuBar.bothMK2Line.isEnabled)
        #expect(items[1].title == "USB 연결 안 됨 · 지정한 프로필 없음")
        // The D200 has its own profile.
        #expect(items[7].isEnabled && menuBar.d200DiagnosticLine.isEnabled)

        calls.device.isAssigned = true
        menuBar.refresh()
        menuBar.toggleDevice()
        #expect(calls.log == ["toggle"] && items[1].title == "USB 연결 안 됨")
    }

    @Test func unassignedD200CanOnlyBeDisconnected() {
        let calls = Calls(), menuBar = calls.controller(), items = menuBar.menu.items
        calls.d200.isHelperReady = true
        menuBar.followD200Assignment { calls.isD200Assigned }
        menuBar.toggleD200()
        menuBar.diagnoseD200()
        // Not even the warning appears.
        #expect(calls.log.isEmpty && !items[7].isEnabled && !menuBar.d200DiagnosticLine.isEnabled)
        #expect(items[6].title == "D200 · 연결 안 됨 · 지정한 프로필 없음" && items[2].isEnabled)

        calls.isD200Assigned = true
        menuBar.refresh()
        #expect(items[7].isEnabled && items[6].title == "D200 · 연결 안 됨")
        calls.whileAsking = { calls.isD200Assigned = false }
        menuBar.toggleD200()
        #expect(calls.log == ["activate", "confirm D200"])

        calls.log = []
        calls.d200.isConnected = true
        menuBar.refresh()
        menuBar.toggleD200()
        #expect(calls.log == ["disconnect D200"])
    }

    @Test func profilesHaveOneCommandOfTheirOwn() {
        let calls = Calls(), menuBar = calls.controller()
        // The scene can pass its window more than once.
        menuBar.onOpenProfiles { calls.log.append("old window") }
        menuBar.onOpenProfiles { calls.log.append("profiles") }
        #expect(menuBar.menu.items.filter { $0.title == "프로필 관리…" }.count == 1)
        #expect(menuBar.menu.index(of: menuBar.profilesLine) == 1 && menuBar.profilesLine.isEnabled)
        menuBar.openProfiles()
        #expect(calls.log == ["activate", "profiles"])
        calls.mayShow = false
        menuBar.openProfiles()
        #expect(calls.log == ["activate", "profiles", "activate"])
    }

    @Test func decksWithoutAProfileShareNothing() {
        #expect(!DeckAssignments().isShared)
        #expect(!DeckAssignments(mk2: .mk2).isShared && !DeckAssignments(d200: .mk2).isShared)
        #expect(!DeckAssignments(mk2: .mk2, d200: .d200).isShared)
        #expect(DeckAssignments(mk2: .d200, d200: .d200).isShared)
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

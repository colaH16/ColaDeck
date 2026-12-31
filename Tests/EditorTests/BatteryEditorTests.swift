import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-067. Only synthetic targets and temporary boards, no device monitor.
@MainActor
struct BatteryEditorTests {
    private let keyboard = BatteryTarget(kind: .keyboard, id: String(repeating: "a", count: 64))
    private let other = BatteryTarget(kind: .keyboard, id: String(repeating: "b", count: 64))
    private let app = AppTarget(path: "/Apps/Demo.app", bundleID: "test.demo", identity: "demo")

    private func withModel(_ check: (EditorModel, BoardStore) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = BoardStore(url: directory.appending(path: "board.json"))
        var board = Board(first: [])
        board.usesCommonTiming = true
        try store.save(board)
        try check(EditorModel(store: store), store)
    }

    @Test func backgroundPreservesIconBothGesturesAndCustomColors() throws {
        try withModel { model, store in
            let icon = try #require(AppIcon(rgba: Data(repeating: 255, count: AppIcon.side * AppIcon.side * 4)))
            model.draft.setLocal(.media(.mute), longPress: false)
            model.draft.setLocal(.quit(app), longPress: true)
            model.draft.chooseAppIcon(icon, isNew: true)
            model.draft.selectBackground(app)
            let original = model.draft
            model.draft.useBatteryBackground()
            #expect(model.draft.appBackground == nil && model.draft.backgroundMode == .battery)
            #expect(model.draft.displayInformation == nil && !model.canSave)
            model.draft.battery?.target = keyboard
            let colors = BatteryPalette(normal: 0x135724, low: 0x123456, critical: 0xFE0042)
            model.draft.battery?.background = colors
            try #require(model.canSave)
            model.saveDraft()
            try #require(!model.isDirty)
            let saved = EditorModel(store: store).draft
            #expect(saved.action == original.action && saved.longAction == original.longAction)
            #expect(saved.appIcon == icon && saved.battery == BatteryRule(target: keyboard, background: colors))
            model.draft.selectBackground(app)
            #expect(model.draft.backgroundMode == .app && model.draft.battery == nil)
        }
    }

    @Test func sharedTargetAndPermissionDoNotFollowAnotherDevice() throws {
        try withModel { model, _ in
            model.draft.chooseIcon("keyboard", isNew: true)
            model.draft.visible = true
            model.chooseServiceDisplay(.recording)
            model.setServiceLocked(true)
            model.chooseInformation(.battery, server: nil)
            #expect(model.draft.displayInformation == .battery && !model.canSave)
            #expect(model.draft.serviceDisplay == .fixed && !model.draft.serviceLocked)
            model.draft.battery?.target = keyboard
            model.draft.battery?.showLocked = true
            model.draft.useBatteryBackground()
            #expect(model.draft.battery == BatteryRule(target: keyboard, icon: true,
                                                       background: BatteryPalette(), showLocked: true))
            model.draft.battery?.target = other
            #expect(model.draft.battery?.showLocked == false)
            model.chooseStaticDisplay()
            #expect(model.draft.battery == BatteryRule(target: other, background: BatteryPalette()))
            #expect(model.draft.symbol == "keyboard")
            model.draft.usePlainBackground()
            #expect(model.draft.battery == nil && model.draft.backgroundMode == .plain)
        }
    }

    @Test func aKeyInTheStorageCanChooseItsDevice() throws {
        try withModel { model, store in
            let devices = [BatteryDevice(target: keyboard, name: "Test", percent: 50)]
            model.geometry = .d200
            model.select(14)
            #expect(model.isStorage(14))
            model.draft.title = "배터리"
            model.draft.useBatteryBackground()
            let scope = model.pickScope
            model.chooseBattery(other, replacing: nil, scope: scope, among: devices)
            #expect(model.draft.battery?.target == nil) // Not listed.
            model.chooseBattery(keyboard, replacing: nil, scope: scope, among: devices)
            #expect(model.draft.battery?.target == keyboard && model.canSave)
            model.saveDraft()

            let saved = try #require(try store.load().slots(model.page)[14])
            #expect(saved.battery?.target == keyboard)
            // Choosing a device allows nothing on the lock screen.
            #expect(saved.battery?.showLocked == false && !saved.visible)
        }
    }

    @Test func switchingInformationKeepsIndependentBackground() throws {
        try withModel { model, _ in
            let server = UUID()
            model.chooseSensorDisplay(server: server)
            model.chooseInformation(.battery, server: server)
            #expect(model.draft.display == nil)
            model.draft.battery?.target = keyboard
            model.draft.useBatteryBackground()
            model.chooseInformation(.homeAssistant, server: server)
            #expect(model.draft.displayInformation == .homeAssistant)
            #expect(model.draft.battery == BatteryRule(target: keyboard, background: BatteryPalette()))
            model.chooseInformation(.battery, server: server)
            model.draft.selectBackground(app)
            #expect(model.draft.battery == BatteryRule(target: keyboard, icon: true))
            model.chooseInformation(.discord, server: server)
            #expect(model.draft.battery == nil && model.draft.displayInformation == .discord)
            #expect(model.draft.appBackground?.target == app)
        }
    }
}

import AppKit
import DeckCore
import Testing
import os
@testable import ColaDeck

@MainActor
struct BatteryFaceTests {
    private let target = BatteryTarget(kind: .mouse, id: String(repeating: "a", count: 64))
    private let tile = Tile(title: "마우스", symbol: "magicmouse", colorIndex: 0)
    private let colors = BatteryPalette(normal: 0x126723, low: 0xBD6400, critical: 0xB82129)

    @Test func identityIsMachineLocalStableAndNotBasedOnName() throws {
        var properties: [String: Any] = [
            "BatteryPercent": 0, "Accessory Category": "Mouse", "VendorID": 76, "ProductID": 617,
            "DeviceAddress": "11:22:33:44:55:66", "Product": "Fixture"
        ]
        func read(_ host: String = "Mac") -> BatteryDevice? {
            BatteryRegistry.device(host: host) { properties[$0] }
        }
        let first = try #require(read())
        #expect(first.percent == 0 && first.target.kind == .mouse && first.target.isValid)
        #expect(read("Another")?.target != first.target)
        properties["DeviceAddress"] = "11-22-33-44-55-66"
        properties["Product"] = "Renamed"
        properties["BatteryPercent"] = 100
        let renamed = try #require(read())
        #expect(renamed.target == first.target && renamed.percent == 100)
        #expect(BatteryRegistry.unique([first, renamed]).isEmpty)
        properties["DeviceAddress"] = "11:22:33:44:55:67"
        #expect(read()?.target != renamed.target)
        properties["DeviceAddress"] = nil
        #expect(read() == nil)
        properties["SerialNumber"] = "FixtureSerial"
        properties["Accessory Category"] = "Trackpad"
        #expect(read()?.target.kind == .trackpad)
        let encoded = String(decoding: try JSONEncoder().encode([first.target, read()?.target]), as: UTF8.self)
        #expect(!encoded.contains("Fixture") && !encoded.contains("11:22"))
        properties["Accessory Category"] = "Headphones"
        #expect(read() == nil)
        properties["Accessory Category"] = "Keyboard"
        #expect(read()?.target.kind == .keyboard)
        for invalid in [-1, 101, 19.5, true, "75", NSNull()] as [Any] {
            properties["BatteryPercent"] = invalid
            #expect(read() == nil)
        }
    }

    @Test func previewMatchesPanelAtThresholdsAndDoesNotReplaceOtherContent() throws {
        let entry = Entry(tile: tile)
        let rule = BatteryRule(target: target, icon: true, background: colors)
        for (percent, color, tint) in [(0, colors.critical, 4), (10, colors.critical, 4),
                                       (11, colors.low, 3), (20, colors.low, 3),
                                       (21, colors.normal, 1), (100, colors.normal, 1)] {
            let appearance = BatteryFace(rule, percent: percent)
            let key = KeyPreview(entry).painted(nil, battery: appearance)
            var panel = DeviceFace(tile: tile)
            panel.applyBattery(appearance)
            #expect(key.tile == panel.tile && key.value == panel.value)
            #expect(key.value == "\(percent)%" && key.tile.colorIndex == tint)
            #expect(panel.backgroundRGB == color && key.backgroundRGB == color)
            #expect(NSImage(systemSymbolName: panel.tile.symbol, accessibilityDescription: nil) != nil)
            #expect(KeyRenderer.jpeg(panel.tile, pressed: false, value: panel.value, backgroundRGB: color) != nil)
        }
        let unknown = KeyPreview(entry).painted(nil, battery: BatteryFace(rule, percent: nil))
        #expect(unknown.value == "미확인" && unknown.backgroundRGB == nil)
        let warning = KeyPreview(entry, face: (tile, "연결 안 됨")).painted(nil, battery: BatteryFace(rule, percent: 20))
        #expect(warning.value == nil && warning.state == "연결 안 됨")
        let background = BatteryRule(target: target, background: colors)
        let key = KeyPreview(entry, value: "22°").painted(nil, battery: BatteryFace(background, percent: 8))
        #expect(key.tile == tile && key.value == "22°" && key.backgroundRGB == colors.critical)
        let icon = BatteryRule(target: target, icon: true)
        #expect(KeyPreview(entry).painted(123, battery: BatteryFace(icon, percent: 4)).backgroundRGB == 123)
    }

    @Test func batterySymbolOverridesOnlyTheRenderedArtwork() throws {
        var original = tile
        original.symbol = "app.fill"
        original.appIcon = try #require(AppIcon(rgba: Data(repeating: 255, count: AppIcon.side * AppIcon.side * 4)))
        let entry = Entry(tile: original)
        let background = BatteryFace(BatteryRule(target: target, background: colors), percent: 7)
        #expect(KeyPreview(entry).painted(nil, battery: background).tile.staticArtwork == original.appIcon)
        let appearance = BatteryFace(BatteryRule(target: target, icon: true), percent: 7)
        let preview = KeyPreview(entry).painted(nil, battery: appearance)
        var panel = DeviceFace(tile: original)
        panel.applyBattery(appearance)
        #expect(preview.tile == panel.tile && preview.tile.staticArtwork == nil)
        #expect(preview.tile.symbol == "battery.25" && preview.value == "7%")
        let image = try #require(KeyRenderer.jpeg(panel.tile, pressed: false, value: panel.value))
        var expected = panel.tile
        expected.appIcon = nil
        #expect(image == KeyRenderer.jpeg(expected, pressed: false, value: "7%"))
        #expect(image != KeyRenderer.jpeg(original, pressed: false, value: "7%"))
        #expect(entry.tile.staticArtwork == original.appIcon)
    }

    @Test func batteryChangesDuringPressKeepInputAndRespectFeedback() throws {
        let rule = BatteryRule(target: target, icon: true, background: colors)
        var old = DeviceFace(tile: tile, control: .init(tile: tile, state: nil))
        var new = old
        old.applyBattery(BatteryFace(rule, percent: 21))
        new.applyBattery(BatteryFace(rule, percent: 10))
        let plan = RepaintPlan(from: [old], to: [new], onlyIfChanged: true, holding: true,
                               deferred: false, screen: DeviceScreen())
        #expect(plan.keepsInput && plan.displayOnly && !plan.isDeferred)
        for pressed in [true, false] {
            let expected = try #require(KeyRenderer.jpeg(new.tile, pressed: pressed, feedback: .warning))
            #expect(expected == KeyRenderer.jpeg(new.tile, pressed: pressed, feedback: .warning,
                                                 backgroundRGB: new.backgroundRGB))
        }
        #expect(KeyRenderer.jpeg(new.tile, pressed: false, backgroundRGB: new.backgroundRGB)
                != KeyRenderer.jpeg(new.tile, pressed: false, backgroundRGB: old.backgroundRGB))
    }

    @Test func staleOrUnknownLockRoutesHideBothRepresentations() throws {
        var board = Board(first: [])
        let page = board.normalStart
        var entry = Entry(tile: tile, visible: true)
        entry.serviceDisplay = .fixed
        entry.battery = BatteryRule(target: target, icon: true, background: colors)
        try board.set(entry, at: 0, on: page)
        try board.setPageLocked(page, enabled: true)
        var screen = DeviceScreen()
        screen.transition(to: .unlocked, board: board)
        #expect(screen.battery(at: 0, board: board) == entry.battery)
        screen.transition(to: .locked, board: board)
        #expect(screen.battery(at: 0, board: board) == nil)
        let allowed = try LockPolicy.plan(.battery(page, 0, true), in: board).after
        screen.refresh(allowed)
        #expect(screen.battery(at: 0, board: allowed)?.target == target)
        #expect(screen.battery(at: 0, board: board) == nil)
        screen.transition(to: .unknown, board: allowed)
        #expect(screen.battery(at: 0, board: allowed) == nil)
    }

    @Test func sharedReaderStartsOnDemandAndDropsDisconnectedDevices() async throws {
        let rows = OSAllocatedUnfairLock(initialState: [BatteryDevice(target: target, name: "Test", percent: 0)])
        let count = OSAllocatedUnfairLock(initialState: 0)
        let monitor = BatteryMonitor(observe: false) {
            count.withLock { $0 += 1 }
            return rows.withLock { $0 }
        }
        let rule = BatteryRule(target: target, icon: true)
        #expect(count.withLock { $0 } == 0)
        monitor.beginPicking()
        monitor.setPanel(true)
        monitor.beginPicking()
        func awaitSnapshot(_ value: Int) async throws {
            for _ in 0..<200 where monitor.percent(rule) != value {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(monitor.percent(rule) == value)
        }
        try await awaitSnapshot(0)
        #expect(count.withLock { $0 } == 1)
        rows.withLock { $0 = [] }
        monitor.invalidate()
        #expect(monitor.percent(rule) == nil)
        rows.withLock { $0 = [BatteryDevice(target: target, name: "Test", percent: 59)] }
        monitor.invalidate()
        try await awaitSnapshot(59)
        monitor.endPicking()
        monitor.endPicking()
        #expect(monitor.percent(rule) == 59)
        monitor.setPanel(false)
        #expect(monitor.devices.isEmpty)
    }
}

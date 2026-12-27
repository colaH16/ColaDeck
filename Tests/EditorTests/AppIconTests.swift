import AppKit
import Testing
@testable import ColaDeck

// Reads the image files only. Nothing is drawn, and no window or menu bar item is created.
@MainActor
struct AppIconTests {
    private let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Resources")

    @Test func templateIconHasNativePixelsForBothScales() throws {
        let icon = try #require(MenuBarController.loadIcon {
            resources.appendingPathComponent($0 + ".png")
        })
        let size = NSSize(width: 18, height: 18)
        #expect(icon.isTemplate)
        #expect(icon.size == size)
        #expect(icon.accessibilityDescription == "ColaDeck")
        #expect(Set(icon.representations.map(\.pixelsWide)) == [18, 36])
        #expect(Set(icon.representations.map(\.pixelsHigh)) == [18, 36])
        #expect(icon.representations.allSatisfy { $0.size == size && $0.hasAlpha })
    }

    @Test func missingFilesLeaveTheFallbackToTheCaller() {
        #expect(MenuBarController.loadIcon { _ in nil } == nil)
        #expect(MenuBarController.loadIcon { resources.appendingPathComponent("missing-" + $0) } == nil)
    }
}

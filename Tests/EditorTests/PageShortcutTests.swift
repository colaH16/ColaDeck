import SwiftUI
import Testing
@testable import ColaDeck

/// Turning pages from the grid by keyboard, without a window or a device.
@MainActor
struct PageShortcutTests {
    private func command(_ key: KeyEquivalent, _ modifiers: SwiftUI.EventModifiers,
                         isRepeat: Bool = false) -> GridCommand? {
        GridCommand(key, modifiers: modifiers, isRepeat: isRepeat)
    }

    @Test func commandArrowsTurnPages() {
        #expect(command(.leftArrow, .command) == .previousPage)
        #expect(command(.rightArrow, .command) == .nextPage)
        // Arrow keys and Caps Lock add flags of their own.
        #expect(command(.leftArrow, [.command, .numericPad]) == .previousPage)
        #expect(command(.rightArrow, [.command, .capsLock]) == .nextPage)
    }

    @Test func heldCommandArrowsDoNothing() {
        #expect(command(.leftArrow, .command, isRepeat: true) == .held)
        #expect(command(.rightArrow, .command, isRepeat: true) == .held)
    }

    @Test func otherArrowCombinationsKeepTheirMeaning() {
        #expect(command(.leftArrow, []) == .select(.left))
        #expect(command(.rightArrow, .option) == .move(.right))
        for key in [KeyEquivalent.leftArrow, .rightArrow] {
            #expect(command(key, [.command, .shift]) == nil)
            #expect(command(key, [.command, .option]) == nil)
            #expect(command(key, [.command, .control]) == nil)
        }
    }
}

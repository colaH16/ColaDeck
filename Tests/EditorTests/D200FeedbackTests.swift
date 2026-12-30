import DeckCore
import Testing
@testable import ColaDeck

// AC-069
struct D200FeedbackTests {
    @Test func wideKeyAndBothKeysAboveItShareOneFeedbackTarget() {
        let wide = NeighborFeedback(key: 13, phase: .pressed)
        #expect(wide.positions(session: .unlocked, visible: [], grid: .d200) == [7, 8, 9, 12])
        let above = NeighborFeedback(key: 8, phase: .pressed)
        #expect(above.positions(session: .unlocked, visible: [], grid: .d200) == [2, 3, 4, 7, 9, 12, 13])
        let right = NeighborFeedback(key: 9, phase: .pressed)
        #expect(right.positions(session: .unlocked, visible: [], grid: .d200) == [3, 4, 8, 13])
        #expect(right.positions(session: .unlocked, visible: []) == [3, 4, 8, 13, 14])
        #expect(right.positions(session: .unlocked, visible: [], grid: .mk2) == [3, 4, 8, 13, 14])
    }

    @Test func lockedFeedbackRequiresVisibleOriginAndDestination() {
        let wide = NeighborFeedback(key: 13, phase: .warning)
        #expect(wide.positions(session: .locked, visible: [7, 9, 13, 14], grid: .d200) == [7, 9])
        #expect(wide.positions(session: .locked, visible: [7, 8, 9, 12], grid: .d200).isEmpty)
        #expect(wide.positions(session: .unknown, visible: [9, 13], grid: .d200).isEmpty)
        for key in [Int.min, -1, 14, Int.max] {
            let invalid = NeighborFeedback(key: key, phase: .pressed)
            #expect(invalid.positions(session: .unlocked, visible: [], grid: .d200).isEmpty)
            #expect(invalid.positions(session: .locked, visible: [key, 9, 13], grid: .d200).isEmpty)
        }
    }
}

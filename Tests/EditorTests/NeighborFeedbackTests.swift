import AppKit
import DeckCore
import Testing
@testable import ColaDeck

struct NeighborFeedbackTests {
    @Test func orthogonalNeighborsOnly() {
        for key in 0..<15 {
            let cue = NeighborFeedback(key: key, phase: .warning)
            let expected = (0..<15).filter {
                abs($0 / 5 - key / 5) + abs($0 % 5 - key % 5) == 1
            }
            #expect(cue.positions(session: .unlocked, visible: []) == expected)
            let visible = Set([1, 3, 4, 5, 8, 10, 12])
            #expect(cue.positions(session: .locked, visible: visible) == expected.filter(visible.contains))
            #expect(cue.positions(session: .unknown, visible: visible).isEmpty)
        }
        for invalid in [-1, 15, Int.max] {
            let cue = NeighborFeedback(key: invalid, phase: .cancelled)
            #expect(cue.positions(session: .unlocked, visible: []).isEmpty)
        }
    }

    @MainActor @Test func phasesProduceDistinctMK2Images() throws {
        let tile = Tile(title: "키", symbol: "mic", colorIndex: 2)
        for face in [tile, nil] {
            var images = Set<Data>()
            for phase in [NeighborFeedback.Phase.warning, .cancelled, .stopRequested, .folderOpened] {
                let jpeg = try #require(KeyRenderer.jpeg(face, pressed: false, feedback: phase))
                let rep = try #require(NSBitmapImageRep(data: jpeg))
                #expect(rep.pixelsWide == 72 && rep.pixelsHigh == 72)
                #expect(MK2Codec.packets(key: 7, jpeg: jpeg) != nil)
                images.insert(jpeg)
            }
            #expect(images.count == 4)
        }
    }
}

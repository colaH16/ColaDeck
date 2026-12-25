import AppKit
import DeckCore
import Testing
@testable import ColaDeck

// AC-024: synthetic images only; no window, device or saved setting.
struct NeighborFeedbackTests {
    private typealias Phase = NeighborFeedback.Phase

    private static let shades: [(phase: NeighborFeedback.Phase, colors: [Int], badge: Int)] = [
        (.pressed, [0x214569, 0x1d6391, 0x2678ac], 0x8dd6ff),
        (.warning, [0x674313, 0xaa5a09, 0xc15b00], 0xffb144),
        (.cancelled, [0x83232c, 0xbd202d, 0xde1425], 0xff756d),
        (.stopRequested, [0x1e406b, 0x165ca8, 0x006bd4], 0x80baff),
        (.folderOpened, [0x174c40, 0x087255, 0x00825c], 0x64dda8),
    ]
    private static let strengths: [FeedbackStrength] = [.subtle, .standard, .strong]

    // MARK: Positions

    @Test func surroundingKeysAreClippedWithoutWrapping() {
        let expected: [Int: [Int]] = [
            0: [1, 5, 6],
            2: [1, 3, 6, 7, 8],
            4: [3, 8, 9],
            5: [0, 1, 6, 10, 11],
            7: [1, 2, 3, 6, 8, 11, 12, 13],
            9: [3, 4, 8, 13, 14],
            10: [5, 6, 11],
            14: [8, 9, 13],
        ]
        for (key, neighbors) in expected {
            let cue = NeighborFeedback(key: key, phase: .pressed)
            #expect(cue.positions(session: .unlocked, visible: []) == neighbors)
        }
        let counts = (0..<15).map {
            NeighborFeedback(key: $0, phase: .pressed).positions(session: .unlocked, visible: []).count
        }
        #expect(counts == [3, 5, 5, 5, 3, 5, 8, 8, 8, 5, 3, 5, 5, 5, 3])
    }

    @Test func lockedMaskHidesNeighborsAndOrigins() {
        let visible = Set([1, 3, 4, 7, 8, 10, 12])
        for key in 0..<15 {
            let cue = NeighborFeedback(key: key, phase: .warning)
            let all = cue.positions(session: .unlocked, visible: visible)
            let locked = cue.positions(session: .locked, visible: visible)
            #expect(locked == (visible.contains(key) ? all.filter(visible.contains) : []))
            #expect(cue.positions(session: .unknown, visible: visible).isEmpty)
        }
        let center = NeighborFeedback(key: 7, phase: .pressed)
        #expect(center.positions(session: .locked, visible: visible) == [1, 3, 8, 12])
        #expect(center.positions(session: .locked, visible: [7]).isEmpty)
        #expect(center.positions(session: .locked, visible: [6, 8]).isEmpty)
    }

    @Test func invalidOriginsHaveNoNeighbors() {
        for key in [Int.min, -1, 15, Int.max] {
            let cue = NeighborFeedback(key: key, phase: .cancelled)
            #expect(cue.positions(session: .unlocked, visible: []).isEmpty)
            #expect(cue.positions(session: .locked, visible: [key, 0, 14]).isEmpty)
        }
    }

    // MARK: Geometry and contrast

    @Test func badgesNeverCoverContent() throws {
        let bounds = NSRect(x: 0, y: 0, width: 72, height: 72)
        for size in [KeyLayout.Badge.small, .large] {
            let badge = try #require(KeyLayout.badge(size))
            #expect(bounds.contains(badge))
            let covered = badge.insetBy(dx: -KeyLayout.badgeGap, dy: -KeyLayout.badgeGap)
            #expect(!covered.intersects(KeyLayout.state))
            for hasState in [false, true] {
                let icon = KeyLayout.icon(hasState: hasState, badge: size)
                let title = KeyLayout.title(hasState: hasState)
                #expect(!covered.intersects(icon))
                #expect(!covered.intersects(title))
                #expect(!icon.intersects(title))
                #expect(!hasState || !icon.intersects(KeyLayout.state))
            }
        }
        let small = try #require(KeyLayout.badge(.small))
        let large = try #require(KeyLayout.badge(.large))
        #expect(large.width > small.width)
    }

    @Test func iconsTextAndGlyphsKeepContrast() {
        let backgrounds = Phase.allCases.flatMap { phase in
            Self.strengths.map { phase.background($0) }
        } + [KeyRenderer.mainBackground]
        for background in backgrounds {
            #expect(KeyColor.white.contrast(with: background) >= 4.3)
            for tint in KeyRenderer.tints {
                #expect(tint.legible(on: background).contrast(with: background) >= 3.5)
            }
        }
        for phase in Phase.allCases {
            #expect(KeyRenderer.badgeGlyph.contrast(with: phase.badge) >= 6)
        }
        // A color that is already legible is left alone.
        let yellow = KeyRenderer.tints[2]
        #expect(yellow.legible(on: KeyRenderer.mainBackground) == yellow)
    }

    // MARK: Pixels

    @MainActor @Test func neighborsFillTheKeyWithTheApprovedColor() throws {
        for row in Self.shades {
            for (strength, hex) in zip(Self.strengths, row.colors) {
                let image = try decode(KeyRenderer.jpeg(nil, pressed: false, feedback: row.phase,
                                                        strength: strength))
                // Interior, and the edge where a main key has its white border.
                for (x, y) in [(13, 58), (36, 2), (2, 36)] {
                    let color = try pixel(image, x, y)
                    #expect(distance(color, KeyColor(hex)) < 0.06, "\(row.phase) \(strength) \(x),\(y)")
                }
            }
        }
    }

    @MainActor @Test func mainKeyStaysGrayWithAWhiteBorder() throws {
        for row in Self.shades {
            for strength in Self.strengths {
                let image = try decode(KeyRenderer.jpeg(nil, pressed: true, feedback: row.phase,
                                                        strength: strength, isolated: true))
                let inside = try pixel(image, 13, 58)
                #expect(distance(inside, KeyRenderer.mainBackground) < 0.06)
                let border = try pixel(image, 36, 2)
                #expect(distance(border, .white) < 0.15)
                // Left of the glyph, inside the large badge at the upright upper right.
                let badge = try pixel(image, 47, 57)
                #expect(distance(badge, KeyColor(row.badge)) < 0.15, "\(row.phase)")
            }
        }
    }

    @MainActor @Test func storedImageIsRotatedForTheDevice() throws {
        let image = try decode(KeyRenderer.jpeg(nil, pressed: true, isolated: true))
        // Upright upper right is stored at the lower left; its center is the dark dot.
        let stored = try #require(image.colorAt(x: 71 - 57, y: 57))
        #expect(stored.redComponent < 0.2)
        let opposite = try #require(image.colorAt(x: 57, y: 71 - 57))
        #expect(opposite.redComponent > 0.2)
    }

    @MainActor @Test func pressedDefaultsToThePressedBadge() throws {
        let tile = Tile(title: "조명", symbol: "lightbulb.fill", colorIndex: 2)
        let implicit = try #require(KeyRenderer.jpeg(tile, pressed: true, state: "켜짐"))
        let explicit = try #require(KeyRenderer.jpeg(tile, pressed: true, state: "켜짐", feedback: .pressed,
                                                     strength: .strong))
        let isolated = try #require(KeyRenderer.jpeg(tile, pressed: true, state: "켜짐", isolated: true))
        #expect(implicit == explicit)
        #expect(implicit != isolated)
    }

    @MainActor @Test func phasesProduceDistinctMK2Images() throws {
        let tile = Tile(title: "키", symbol: "mic", colorIndex: 2)
        for face in [tile, nil] {
            for pressed in [false, true] {
                var images = Set<Data>()
                for phase in Phase.allCases {
                    let jpeg = try #require(KeyRenderer.jpeg(face, pressed: pressed, feedback: phase))
                    let again = try #require(KeyRenderer.jpeg(face, pressed: pressed, feedback: phase))
                    #expect(jpeg == again)
                    let image = try decode(jpeg)
                    #expect(image.pixelsWide == 72 && image.pixelsHigh == 72)
                    #expect(MK2Codec.packets(key: 7, jpeg: jpeg) != nil)
                    images.insert(jpeg)
                }
                #expect(images.count == Phase.allCases.count)
            }
        }
    }

    // MARK: Helpers

    private func decode(_ jpeg: Data?) throws -> NSBitmapImageRep {
        let data = try #require(jpeg)
        return try #require(NSBitmapImageRep(data: data))
    }

    /// Reads an upright pixel, counted from the bottom left, out of the rotated image.
    private func pixel(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> KeyColor {
        let color = try #require(image.colorAt(x: 71 - x, y: y))
        return KeyColor(red: color.redComponent, green: color.greenComponent, blue: color.blueComponent)
    }

    private func distance(_ a: KeyColor, _ b: KeyColor) -> Double {
        max(abs(a.red - b.red), abs(a.green - b.green), abs(a.blue - b.blue))
    }
}

import AppKit
import DeckCore
import Testing
@testable import ColaDeck

/// Synthetic images only; no window, device or saved setting.
@MainActor struct CaptionRenderingTests {
    /// Every combination of the live rows.
    private static let lives: [(state: String?, value: String?)] = [
        (nil, nil), ("떼면 종료", nil), (nil, "23.5°C"), ("떼면 종료", "23.5°C"),
    ]
    /// Every way a key is drawn, with the badge it gets.
    private static let looks: [(pressed: Bool, feedback: NeighborFeedback.Phase?, isolated: Bool, badge: KeyLayout.Badge)] = [
        (false, nil, false, .none), (false, .warning, false, .small),
        (true, nil, false, .small), (true, .cancelled, true, .large),
    ]

    private func makeTile(_ title: String = "거실", _ subtitle: String? = "에어컨") -> Tile {
        var tile = Tile(title: title, symbol: "thermometer", colorIndex: 2)
        tile.subtitle = subtitle
        return tile
    }

    private func layouts() -> [KeyLayout.Captions] {
        KeyLayout.Badge.allCases.flatMap { badge in
            Self.lives.map { KeyLayout.captions(hasState: $0.state != nil, hasValue: $0.value != nil, badge: badge) }
        }
    }

    // MARK: Layout

    @Test func rowsNeverOverlapEachOtherTheBadgeOrTheBorder() {
        // The pressed border is 3 points wide around a line 2 points from the edge.
        let inside = NSRect(x: 0, y: 0, width: 72, height: 72).insetBy(dx: 3.5, dy: 3.5)
        for badge in KeyLayout.Badge.allCases {
            let covered = KeyLayout.badge(badge)?.insetBy(dx: -KeyLayout.badgeGap, dy: -KeyLayout.badgeGap)
            for live in Self.lives {
                let layout = KeyLayout.captions(hasState: live.state != nil, hasValue: live.value != nil, badge: badge)
                #expect((layout.state != nil) == (live.state != nil))
                #expect((layout.value != nil) == (live.value != nil))
                let rows = [layout.icon, layout.state, layout.value, layout.title, layout.subtitle].compactMap { $0 }
                for row in rows {
                    #expect(inside.contains(row), "\(badge) \(live) \(row)")
                    #expect(covered?.intersects(row) != true, "\(badge) \(live) \(row)")
                }
                // From the top to the bottom, so no pair can overlap.
                for (upper, lower) in zip(rows, rows.dropFirst()) {
                    #expect(upper.minY >= lower.maxY, "\(badge) \(live) \(lower)")
                }
            }
        }
    }

    @Test func textStaysInPlaceWhenAnOrdinaryKeyIsPressed() {
        for (hasState, hasValue) in [(false, false), (true, false), (false, true)] {
            let up = KeyLayout.captions(hasState: hasState, hasValue: hasValue, badge: .none)
            for badge in [KeyLayout.Badge.small, .large] {
                let down = KeyLayout.captions(hasState: hasState, hasValue: hasValue, badge: badge)
                #expect(up.title == down.title && up.subtitle == down.subtitle)
                #expect(up.state == down.state && up.value == down.value)
            }
        }
    }

    // MARK: Text

    @Test func shortCaptionsKeepTheirSizeNextToAValue() {
        let plain = KeyLayout.captions(hasState: false, hasValue: false, badge: .none)
        let sensor = KeyLayout.captions(hasState: false, hasValue: true, badge: .none)
        for (layout, expected) in [(plain, 12), (sensor, 11)] as [(KeyLayout.Captions, CGFloat)] {
            let sizes = KeyRenderer.captionSizes(title: "거실", subtitle: "에어컨", in: layout)
            #expect(sizes.title == expected)
            #expect(sizes.subtitle == expected)
        }
    }

    @Test func liveTextIsShownWhole() throws {
        let texts = ["-12.5 °C", "100 %", "1234.5 kWh", "1000시간", "확인 불가", "교체 필요",
                     "떼면 종료", "마이크 미확인", "연결 안 됨"]
        for layout in layouts() {
            for row in [layout.state, layout.value].compactMap({ $0 }) {
                for text in texts {
                    let size = KeyRenderer.lineSize(text, live: true, in: row)
                    let line = KeyRenderer.fittedLine(text, size: size, live: true, width: .greatestFiniteMagnitude)
                    #expect(size >= KeyRenderer.smallestValue)
                    #expect(KeyRenderer.lineWidth(line) <= row.width, "\(text) \(row)")
                }
            }
        }
        let row = try #require(KeyLayout.captions(hasState: false, hasValue: true, badge: .none).value)
        #expect(KeyRenderer.lineSize("23.5°C", live: true, in: row) >= 13)
    }

    @Test func longKoreanStaysReadableAndEndsInsideItsRow() {
        let long = "거실에어컨제습모드예약켜기끄기설"
        #expect(long.count == 16)
        for layout in layouts() {
            let sizes = KeyRenderer.captionSizes(title: long, subtitle: long, in: layout)
            for (size, row) in [(sizes.title, layout.title), (sizes.subtitle, layout.subtitle)] {
                #expect(size >= 8.5 && size <= KeyRenderer.smallestCaption)
                let whole = KeyRenderer.fittedLine(long, size: size, live: false, width: .greatestFiniteMagnitude)
                let fitted = KeyRenderer.fittedLine(long, size: size, live: false, width: row.width)
                #expect(KeyRenderer.lineWidth(whole) > row.width)
                #expect(KeyRenderer.lineWidth(fitted) <= row.width)
                // Truncated, not dropped.
                #expect(KeyRenderer.lineWidth(fitted) > row.width / 2)
            }
        }
    }

    @Test func subtitleIsNeverLargerThanTheTitle() {
        for layout in layouts() {
            let sizes = KeyRenderer.captionSizes(title: "거실에어컨제습모드", subtitle: "켬", in: layout)
            #expect(sizes.subtitle <= sizes.title)
        }
    }

    @Test func visibleTextIsOneTrimmedLine() {
        #expect(KeyRenderer.visibleText(nil) == nil)
        #expect(KeyRenderer.visibleText(" \n\t ") == nil)
        #expect(KeyRenderer.visibleText(" 거실\n에어컨 ") == "거실 에어컨")
    }

    // MARK: Pixels

    @Test func eachTextChangesOnlyItsOwnRow() throws {
        for look in Self.looks {
            func draw(_ tile: Tile, _ state: String?, _ value: String?) throws -> NSBitmapImageRep {
                try #require(KeyRenderer.bitmap(tile, pressed: look.pressed, state: state, value: value,
                                                feedback: look.feedback, isolated: look.isolated))
            }
            func expectChange(_ old: NSBitmapImageRep, _ new: NSBitmapImageRep, in row: NSRect,
                              _ name: String) throws {
                let area = try #require(changedArea(old, new), "\(name) is not drawn, \(look)")
                #expect(row.insetBy(dx: -1, dy: -1).integral.contains(area), "\(name) \(look) \(area)")
            }
            for live in Self.lives {
                let layout = KeyLayout.captions(hasState: live.state != nil, hasValue: live.value != nil,
                                                badge: look.badge)
                let base = try draw(makeTile(), live.state, live.value)
                try expectChange(base, draw(makeTile("침실"), live.state, live.value), in: layout.title, "title")
                try expectChange(base, draw(makeTile("거실", "선풍기"), live.state, live.value),
                                 in: layout.subtitle, "subtitle")
                // Stacked marks must not reach the rows above.
                let marks = "가" + String(repeating: "\u{0301}", count: 40)
                try expectChange(base, draw(makeTile("거실", marks), live.state, live.value),
                                 in: layout.subtitle, "marks")
                if let row = layout.state {
                    try expectChange(base, draw(makeTile(), "미확인", live.value), in: row, "state")
                }
                if let row = layout.value {
                    try expectChange(base, draw(makeTile(), live.state, "24.5°C"), in: row, "value")
                }
            }
        }
    }

    @Test func blankSubtitleKeepsTheSingleLineImage() throws {
        for look in Self.looks {
            for live in Self.lives {
                func image(_ subtitle: String?) throws -> Data {
                    try #require(KeyRenderer.jpeg(makeTile("거실", subtitle), pressed: look.pressed,
                                                  state: live.state, value: live.value,
                                                  feedback: look.feedback, isolated: look.isolated))
                }
                let single = try image(nil)
                #expect(try image("") == single)
                #expect(try image(" \n ") == single)
                #expect(try image("에어컨") != single)
            }
        }
    }

    @Test func blankLiveTextTakesNoRoom() throws {
        let plain = try #require(KeyRenderer.jpeg(makeTile(), pressed: false))
        #expect(KeyRenderer.jpeg(makeTile(), pressed: false, state: "", value: " ") == plain)
    }

    @Test func hiddenKeysShowNoText() throws {
        for look in Self.looks {
            let empty = try #require(KeyRenderer.bitmap(nil, pressed: look.pressed, feedback: look.feedback,
                                                        isolated: look.isolated))
            let hidden = try #require(KeyRenderer.bitmap(nil, pressed: look.pressed, state: "켜짐", value: "23°C",
                                                         feedback: look.feedback, isolated: look.isolated))
            #expect(changedArea(empty, hidden) == nil)
        }
    }

    @Test func framesAreRepeatableMK2Images() throws {
        for look in Self.looks {
            for live in Self.lives {
                func image() throws -> Data {
                    try #require(KeyRenderer.jpeg(makeTile(), pressed: look.pressed, state: live.state,
                                                  value: live.value, feedback: look.feedback,
                                                  isolated: look.isolated))
                }
                let jpeg = try image()
                #expect(try image() == jpeg)
                let decoded = try #require(NSBitmapImageRep(data: jpeg))
                #expect(decoded.pixelsWide == 72 && decoded.pixelsHigh == 72)
                #expect(MK2Codec.packets(key: 7, jpeg: jpeg) != nil)
            }
        }
    }

    // MARK: Helpers

    /// The upright bounds of all pixels that differ, with the origin at the bottom left.
    private func changedArea(_ old: NSBitmapImageRep, _ new: NSBitmapImageRep) -> NSRect? {
        var area: NSRect?
        var before = [Int](repeating: 0, count: 4), after = before
        for y in 0..<72 {
            for x in 0..<72 {
                // The stored image is rotated by 180 degrees and counted from the top left.
                old.getPixel(&before, atX: 71 - x, y: y)
                new.getPixel(&after, atX: 71 - x, y: y)
                guard before != after else { continue }
                let pixel = NSRect(x: x, y: y, width: 1, height: 1)
                area = area?.union(pixel) ?? pixel
            }
        }
        return area
    }
}

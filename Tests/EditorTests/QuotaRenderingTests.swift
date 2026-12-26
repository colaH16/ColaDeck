import AppKit
import DeckCore
import Testing
@testable import ColaDeck

/// Synthetic usage and images only; no account, device or saved setting.
@MainActor struct QuotaRenderingTests {
    private typealias Look = (pressed: Bool, feedback: NeighborFeedback.Phase?, isolated: Bool, badge: KeyLayout.Badge)

    /// Every way a key is drawn, with the badge it gets.
    private static let looks: [Look] = [
        (false, nil, false, .none), (false, .warning, false, .small),
        (true, nil, false, .small), (true, .cancelled, true, .large),
    ]
    /// Every combination of the optional rows.
    private static let extras: [(secondary: String?, note: String?)] = [
        (nil, nil), ("주84% 4일", nil), (nil, "10분 전 값"), ("주84% 4일", "10분 전 값"),
    ]

    private func makeTile(_ title: String = "사용량", _ subtitle: String? = nil, symbol: String = "gauge") -> Tile {
        var tile = Tile(title: title, symbol: symbol, colorIndex: 2)
        tile.subtitle = subtitle
        return tile
    }

    private func makeQuota(
        _ account: String = "Max", primary: String = "5h 80%", countdown: String = "3시간 25분",
        secondary: String? = "주84% 4일", note: String? = nil, detail: String = "설명"
    ) -> QuotaPresentation {
        QuotaPresentation(account: account, primary: primary, countdown: countdown,
                          secondary: secondary, note: note, detail: detail)
    }

    private func draw(_ tile: Tile?, _ look: Look, _ quota: QuotaPresentation?,
                      state: String? = nil, value: String? = nil) throws -> NSBitmapImageRep {
        try #require(KeyRenderer.bitmap(tile, pressed: look.pressed, state: state, value: value,
                                        feedback: look.feedback, isolated: look.isolated, quota: quota))
    }

    private func layouts() -> [KeyLayout.Quota] {
        KeyLayout.Badge.allCases.flatMap { badge in
            Self.extras.map {
                KeyLayout.quota(hasSecondary: $0.secondary != nil, hasNote: $0.note != nil, badge: badge)
            }
        }
    }

    // MARK: Layout

    @Test func rowsNeverOverlapEachOtherTheBadgeOrTheBorder() {
        // The pressed border is 3 points wide around a line 2 points from the edge.
        let inside = NSRect(x: 0, y: 0, width: 72, height: 72).insetBy(dx: 3.5, dy: 3.5)
        for badge in KeyLayout.Badge.allCases {
            let covered = KeyLayout.badge(badge)?.insetBy(dx: -KeyLayout.badgeGap, dy: -KeyLayout.badgeGap)
            for extra in Self.extras {
                let layout = KeyLayout.quota(hasSecondary: extra.secondary != nil, hasNote: extra.note != nil,
                                             badge: badge)
                #expect((layout.secondary != nil) == (extra.secondary != nil))
                #expect((layout.note != nil) == (extra.note != nil))
                let rows = [layout.icon, layout.account, layout.primary, layout.countdown, layout.secondary,
                            layout.note, layout.captions].compactMap { $0 }
                for (index, row) in rows.enumerated() {
                    #expect(inside.contains(row), "\(badge) \(extra) \(row)")
                    #expect(covered?.intersects(row) != true, "\(badge) \(extra) \(row)")
                    for other in rows.dropFirst(index + 1) {
                        #expect(!row.intersects(other), "\(badge) \(extra) \(row) \(other)")
                    }
                }
            }
        }
    }

    @Test func aSmallBadgeMovesNothing() {
        for extra in Self.extras {
            let (hasSecondary, hasNote) = (extra.secondary != nil, extra.note != nil)
            #expect(KeyLayout.quota(hasSecondary: hasSecondary, hasNote: hasNote, badge: .none)
                == KeyLayout.quota(hasSecondary: hasSecondary, hasNote: hasNote, badge: .small))
        }
    }

    // MARK: Text

    @Test func usualTextIsShownWhole() {
        func expectWhole(_ texts: [String], in row: NSRect?) {
            guard let row else { return }
            for text in texts {
                let size = KeyRenderer.lineSize(text, live: true, in: row)
                let line = KeyRenderer.fittedLine(text, size: size, live: true, width: .greatestFiniteMagnitude)
                #expect(size >= KeyRenderer.smallestValue)
                #expect(KeyRenderer.lineWidth(line) <= row.width, "\(text) \(row)")
            }
        }
        for layout in layouts() {
            expectWhole(["Max", "Pro", "Codex"], in: layout.account)
            expectWhole(["5h 80%", "5h 80.1%", "5h 100%", "주 59%", "5h --", "--"], in: layout.primary)
            expectWhole(["3시간 25분", "23시간 59분", "4일 18시간", "갱신 대기", "초기화 미정", "측정값 없음",
                         "신뢰 확인 실패"], in: layout.countdown)
            expectWhole(["주84% 4일", "주100% 6일", "주9.5% 4일", "주 대기"], in: layout.secondary)
            // Only the short row beside a large badge may cut a note.
            if layout.icon != nil {
                expectWhole(["10분 전 값", "오류 12분 전", "↻ 12분 전", "갱신 중", "시각 미상 값"], in: layout.note)
            }
        }
    }

    @Test func usageIsTheLargestText() {
        for layout in layouts() {
            let primary = KeyRenderer.lineSize("5h 80%", live: true, in: layout.primary)
            #expect(primary >= 11)
            #expect(primary > KeyRenderer.lineSize("3시간 25분", live: true, in: layout.countdown))
        }
        let usual = KeyLayout.quota(hasSecondary: true, hasNote: false, badge: .none)
        #expect(KeyRenderer.lineSize("5h 80%", live: true, in: usual.primary) >= 14)
    }

    @Test func bothCaptionsKeepAShareOfTheirRow() throws {
        let long = "거실에어컨제습모드예약켜기끄기설"
        for layout in layouts() {
            let row = try #require(layout.captions)
            for (title, subtitle) in [("맥", "한도"), (long, "한도"), ("맥", long), (long, long)] {
                let captions = KeyRenderer.quotaCaptions([title, subtitle], in: row)
                try #require(captions.count == 2)
                #expect(captions.map(\.text) == [title, subtitle])
                #expect(captions[0].size == captions[1].size && captions[0].size >= 8.5)
                #expect(captions[0].row.maxX < captions[1].row.minX)
                for caption in captions {
                    #expect(row.insetBy(dx: -0.01, dy: -0.01).contains(caption.row), "\(title) \(subtitle)")
                    let whole = KeyRenderer.fittedLine(caption.text, size: caption.size, live: false,
                                                       width: .greatestFiniteMagnitude)
                    if caption.text == long {
                        #expect(caption.row.width >= (row.width - 4) / 2 - 0.01)
                    } else {
                        #expect(KeyRenderer.lineWidth(whole) <= caption.row.width)
                    }
                }
            }
            #expect(KeyRenderer.quotaCaptions(["맥"], in: row).map(\.row) == [row])
            #expect(KeyRenderer.quotaCaptions([], in: row).isEmpty)
        }
    }

    @Test func notesKeepContrast() {
        let backgrounds = NeighborFeedback.Phase.allCases.flatMap { phase in
            [FeedbackStrength.subtle, .standard, .strong].map { phase.background($0) }
        } + [KeyRenderer.mainBackground, KeyRenderer.idleBackground]
        for background in backgrounds {
            #expect(KeyRenderer.quotaNoteColor(on: background).contrast(with: background) >= 4.3)
        }
        #expect(KeyRenderer.quotaNoteColor(on: KeyRenderer.idleBackground) != .white)
    }

    // MARK: Pixels

    @Test func eachTextChangesOnlyItsOwnRow() throws {
        for look in Self.looks {
            for extra in Self.extras {
                let layout = KeyLayout.quota(hasSecondary: extra.secondary != nil, hasNote: extra.note != nil,
                                             badge: look.badge)
                let base = try draw(makeTile("사용량", "한도"), look, makeQuota(secondary: extra.secondary, note: extra.note))
                func expectChange(_ tile: Tile? = nil, _ quota: QuotaPresentation? = nil, in row: NSRect,
                                  _ name: String) throws {
                    let new = try draw(tile ?? makeTile("사용량", "한도"), look,
                                       quota ?? makeQuota(secondary: extra.secondary, note: extra.note))
                    let area = try #require(changedArea(base, new), "\(name) is not drawn, \(look) \(extra)")
                    #expect(row.insetBy(dx: -1, dy: -1).integral.contains(area), "\(name) \(look) \(extra) \(area)")
                }
                let captions = try #require(layout.captions)
                try expectChange(makeTile("침실", "한도"), in: captions, "title")
                try expectChange(makeTile("사용량", "계정"), in: captions, "subtitle")
                try expectChange(nil, makeQuota("Pro", secondary: extra.secondary, note: extra.note),
                                 in: layout.account, "account")
                try expectChange(nil, makeQuota(primary: "5h 42%", secondary: extra.secondary, note: extra.note),
                                 in: layout.primary, "primary")
                try expectChange(nil, makeQuota(countdown: "2시간 14분", secondary: extra.secondary, note: extra.note),
                                 in: layout.countdown, "countdown")
                if let row = layout.icon {
                    // The lock of a key that cannot be used has to stay visible.
                    try expectChange(makeTile("사용량", "한도", symbol: "lock.fill"), in: row, "icon")
                }
                if let row = layout.secondary {
                    try expectChange(nil, makeQuota(secondary: "주31% 2일", note: extra.note), in: row, "secondary")
                }
                if let row = layout.note {
                    try expectChange(nil, makeQuota(secondary: extra.secondary, note: "갱신 중"), in: row, "note")
                }
            }
        }
    }

    @Test func badgeAndBorderStayIntact() throws {
        let inside = NSRect(x: 3, y: 3, width: 66, height: 66)
        for look in Self.looks {
            let empty = try draw(nil, look, nil)
            for extra in Self.extras {
                let full = try draw(makeTile("거실에어컨제습모드", "예약켜기끄기설정"), look,
                                    makeQuota("Codex", primary: "5h 80.1%", countdown: "23시간 59분",
                                              secondary: extra.secondary, note: extra.note))
                let pixels = changedPixels(empty, full)
                #expect(!pixels.isEmpty)
                #expect(pixels.allSatisfy { inside.contains($0) }, "\(look) \(extra)")
                if let badge = KeyLayout.badge(look.badge) {
                    #expect(!pixels.contains { $0.intersects(badge) }, "\(look) \(extra)")
                }
            }
        }
    }

    @Test func statesAndValuesOutrankUsage() throws {
        for look in Self.looks {
            for subtitle in [nil, "한도"] as [String?] {
                let tile = makeTile("사용량", subtitle)
                let quota = makeQuota(note: "10분 전 값")
                for (state, value) in [("연결 안 됨", nil), (nil, "23.5°C"), ("연결 안 됨", "23.5°C")] as [(String?, String?)] {
                    let plain = try draw(tile, look, nil, state: state, value: value)
                    let warned = try draw(tile, look, quota, state: state, value: value)
                    #expect(changedArea(plain, warned) == nil, "\(look) \(state ?? "") \(value ?? "")")
                }
                // Blank text is no warning.
                let shown = try draw(tile, look, quota)
                let blank = try draw(tile, look, quota, state: " ", value: "")
                #expect(changedArea(shown, blank) == nil)
                let ordinary = try draw(tile, look, nil)
                #expect(changedArea(shown, ordinary) != nil)
            }
        }
    }

    @Test func hiddenKeysShowNoUsage() throws {
        for look in Self.looks {
            let empty = try draw(nil, look, nil)
            let hidden = try draw(nil, look, makeQuota(note: "10분 전 값"))
            #expect(changedArea(empty, hidden) == nil)
        }
    }

    @Test func blankPartsTakeNoRoomAndDetailIsNotDrawn() throws {
        for look in Self.looks {
            let base = try draw(makeTile(), look, makeQuota(secondary: nil))
            let blank = try draw(makeTile("사용량", " "), look, makeQuota(secondary: " ", note: "\n", detail: "다른 설명"))
            #expect(changedArea(base, blank) == nil)
        }
    }

    @Test func framesAreRepeatableMK2Images() throws {
        for look in Self.looks {
            for extra in Self.extras {
                func image() throws -> Data {
                    try #require(KeyRenderer.jpeg(makeTile(), pressed: look.pressed, feedback: look.feedback,
                                                  isolated: look.isolated,
                                                  quota: makeQuota(secondary: extra.secondary, note: extra.note)))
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

    /// All upright pixels that differ, with the origin at the bottom left.
    private func changedPixels(_ old: NSBitmapImageRep, _ new: NSBitmapImageRep) -> [NSRect] {
        var pixels: [NSRect] = []
        var before = [Int](repeating: 0, count: 4), after = before
        for y in 0..<72 {
            for x in 0..<72 {
                // The stored image is rotated by 180 degrees and counted from the top left.
                old.getPixel(&before, atX: 71 - x, y: y)
                new.getPixel(&after, atX: 71 - x, y: y)
                if before != after { pixels.append(NSRect(x: x, y: y, width: 1, height: 1)) }
            }
        }
        return pixels
    }

    private func changedArea(_ old: NSBitmapImageRep, _ new: NSBitmapImageRep) -> NSRect? {
        let pixels = changedPixels(old, new)
        return pixels.dropFirst().reduce(pixels.first) { $0?.union($1) }
    }
}

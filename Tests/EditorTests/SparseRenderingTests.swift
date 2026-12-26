import AppKit
import DeckCore
import Testing
@testable import ColaDeck

/// Keys without an icon or without a name. Synthetic images only; no window, device or saved setting.
@Suite(.serialized)
@MainActor struct SparseRenderingTests {
    private typealias Look = (pressed: Bool, feedback: NeighborFeedback.Phase?, isolated: Bool, badge: KeyLayout.Badge)

    /// Every way a key is drawn, with the badge it gets.
    private static let looks: [Look] = [
        (false, nil, false, .none), (false, .warning, false, .small),
        (true, nil, false, .small), (true, .cancelled, true, .large),
    ]
    /// Every combination of the live rows.
    private static let lives: [(state: String?, value: String?)] = [
        (nil, nil), ("떼면 종료", nil), (nil, "23.5°C"), ("떼면 종료", "23.5°C"),
    ]
    /// Every combination that lacks an icon or a title.
    private static let shapes: [(hasIcon: Bool, captions: Int)] = [
        (true, 0), (true, 1), (false, 0), (false, 1), (false, 2),
    ]
    private static let extras: [(secondary: String?, note: String?)] = [
        (nil, nil), ("주84% 4일", nil), (nil, "10분 전 값"), ("주84% 4일", "10분 전 값"),
    ]
    /// The pressed border is 3 points wide around a line 2 points from the edge.
    private static let inside = NSRect(x: 0, y: 0, width: 72, height: 72).insetBy(dx: 3.5, dy: 3.5)

    private func makeTile(_ title: String = "", _ subtitle: String? = nil, symbol: String = "") -> Tile {
        var tile = Tile(title: title, symbol: symbol, colorIndex: 2)
        tile.subtitle = subtitle
        return tile
    }

    private func makeQuota(secondary: String? = nil, note: String? = nil) -> QuotaPresentation {
        QuotaPresentation(account: "Max", primary: "5h 80%", countdown: "3시간 25분",
                          secondary: secondary, note: note, detail: "Claude Max 사용량")
    }

    private func draw(_ tile: Tile?, _ look: Look, state: String? = nil, value: String? = nil,
                      quota: QuotaPresentation? = nil) throws -> NSBitmapImageRep {
        try #require(KeyRenderer.bitmap(tile, pressed: look.pressed, state: state, value: value,
                                        feedback: look.feedback, isolated: look.isolated, quota: quota))
    }

    private func covered(_ badge: KeyLayout.Badge) -> NSRect? {
        KeyLayout.badge(badge)?.insetBy(dx: -KeyLayout.badgeGap, dy: -KeyLayout.badgeGap)
    }

    private func expectSeparate(_ rows: [NSRect], _ badge: KeyLayout.Badge, _ name: String) {
        for (index, row) in rows.enumerated() {
            #expect(Self.inside.contains(row), "\(name) \(badge) \(row)")
            #expect(covered(badge)?.intersects(row) != true, "\(name) \(badge) \(row)")
            for other in rows.dropFirst(index + 1) {
                #expect(!row.intersects(other), "\(name) \(badge) \(row) \(other)")
            }
        }
    }

    // MARK: Layout

    @Test func onlyWhatExistsHasAPlace() {
        for badge in KeyLayout.Badge.allCases {
            for shape in Self.shapes {
                for live in Self.lives {
                    let layout = KeyLayout.sparse(hasIcon: shape.hasIcon, hasState: live.state != nil,
                                                  hasValue: live.value != nil, captions: shape.captions, badge: badge)
                    #expect((layout.icon != nil) == shape.hasIcon)
                    #expect((layout.state != nil) == (live.state != nil))
                    #expect((layout.value != nil) == (live.value != nil))
                    #expect(layout.captions.count == shape.captions)
                    expectSeparate([layout.icon, layout.state, layout.value].compactMap { $0 } + layout.captions,
                                   badge, "\(shape) \(live)")
                }
            }
        }
    }

    @Test func aSmallBadgeNeverMovesText() {
        for shape in Self.shapes {
            for live in Self.lives {
                let layouts = [KeyLayout.Badge.none, .small].map {
                    KeyLayout.sparse(hasIcon: shape.hasIcon, hasState: live.state != nil, hasValue: live.value != nil,
                                     captions: shape.captions, badge: $0)
                }
                #expect(layouts[0].state == layouts[1].state && layouts[0].value == layouts[1].value)
                #expect(layouts[0].captions == layouts[1].captions)
            }
        }
    }

    @Test func aLoneIconOrNameIsCentered() throws {
        let icon = try #require(KeyLayout.sparse(hasIcon: true, hasState: false, hasValue: false, captions: 0,
                                                 badge: .none).icon)
        #expect(icon.midX == 36 && icon.midY == 36)
        #expect(icon.height > KeyLayout.icon(hasState: false, badge: .none).height)
        let name = try #require(KeyLayout.sparse(hasIcon: false, hasState: false, hasValue: false, captions: 1,
                                                 badge: .none).captions.first)
        #expect(name.midX == 36 && name.midY == 36)
        #expect(KeyRenderer.lineSize("거실", live: false, in: name) > 12)
    }

    @Test func usageFillsTheRoomOfMissingCaptions() {
        for badge in KeyLayout.Badge.allCases {
            for extra in Self.extras {
                let (hasSecondary, hasNote) = (extra.secondary != nil, extra.note != nil)
                let named = KeyLayout.quota(hasSecondary: hasSecondary, hasNote: hasNote, badge: badge)
                for hasIcon in [true, false] {
                    let layout = KeyLayout.quota(hasSecondary: hasSecondary, hasNote: hasNote, badge: badge,
                                                 hasIcon: hasIcon, hasCaptions: false)
                    #expect(layout.captions == nil)
                    #expect(hasIcon ? layout.icon == named.icon : layout.icon == nil)
                    let rows = [layout.icon, layout.account, layout.primary, layout.countdown, layout.secondary,
                                layout.note].compactMap { $0 }
                    expectSeparate(rows, badge, "\(extra) \(hasIcon)")
                    // Nothing is left empty at the bottom, and the usage gets larger rows.
                    #expect(rows.map(\.minY).min() == 4)
                    #expect(layout.primary.height > named.primary.height)
                    #expect(layout.countdown.height > named.countdown.height)
                }
            }
        }
    }

    // MARK: Pixels

    @Test func anAbsentIconDrawsNothing() async throws {
        for look in Self.looks {
            await Task.yield()
            let empty = try draw(nil, look)
            #expect(try changedPixels(empty, draw(makeTile(), look)).isEmpty)
            // Without an icon, nothing has the tint of the key.
            var other = makeTile("거실", "조명")
            let base = try draw(other, look, state: "켜짐", value: "23.5°C")
            other.colorIndex = 4
            #expect(try changedPixels(base, draw(other, look, state: "켜짐", value: "23.5°C")).isEmpty)
            let usage = try draw(makeTile("거실"), look, quota: makeQuota())
            other = makeTile("거실")
            other.colorIndex = 4
            #expect(try changedPixels(usage, draw(other, look, quota: makeQuota())).isEmpty)
        }
    }

    @Test func aLoneIconStaysInItsBox() async throws {
        for look in Self.looks {
            await Task.yield()
            let box = try #require(KeyLayout.sparse(hasIcon: true, hasState: false, hasValue: false, captions: 0,
                                                    badge: look.badge).icon)
            let empty = try draw(nil, look)
            for title in ["", " \n "] {
                let pixels = try changedPixels(empty, draw(makeTile(title, symbol: "star.fill"), look))
                let area = try #require(bounds(pixels), "\(look)")
                #expect(box.insetBy(dx: -1, dy: -1).contains(area), "\(look) \(area)")
                #expect(area.width > 30 || area.height > 30, "\(look) \(area)")
            }
        }
    }

    @Test func eachTextIsDrawnInItsOwnRow() async throws {
        for look in Self.looks {
            await Task.yield()
            for symbol in ["", "star.fill"] {
                for live in Self.lives {
                    // A title below an icon is an ordinary key, so only the subtitle is left there.
                    let title = symbol.isEmpty ? "거실" : ""
                    let layout = KeyLayout.sparse(hasIcon: !symbol.isEmpty, hasState: live.state != nil,
                                                  hasValue: live.value != nil, captions: symbol.isEmpty ? 2 : 1,
                                                  badge: look.badge)
                    let base = try draw(makeTile(title, "조명", symbol: symbol), look, state: live.state, value: live.value)
                    func expectChange(_ new: NSBitmapImageRep, in row: NSRect?, _ name: String) throws {
                        let row = try #require(row)
                        let area = try #require(bounds(changedPixels(base, new)), "\(name) is not drawn, \(look)")
                        #expect(row.insetBy(dx: -1, dy: -1).integral.contains(area), "\(name) \(look) \(area)")
                    }
                    if symbol.isEmpty {
                        try expectChange(draw(makeTile("침실", "조명"), look, state: live.state, value: live.value),
                                         in: layout.captions.first, "title")
                    }
                    try expectChange(draw(makeTile(title, "전등", symbol: symbol), look, state: live.state,
                                          value: live.value), in: layout.captions.last, "subtitle")
                    if live.state != nil {
                        try expectChange(draw(makeTile(title, "조명", symbol: symbol), look, state: "미확인",
                                              value: live.value), in: layout.state, "state")
                    }
                    if live.value != nil {
                        try expectChange(draw(makeTile(title, "조명", symbol: symbol), look, state: live.state,
                                              value: "24.5°C"), in: layout.value, "value")
                    }
                }
            }
        }
    }

    @Test func warningsStillOutrankUsageAndBlankOnesTakeNoRoom() async throws {
        for look in Self.looks {
            await Task.yield()
            for tile in [makeTile("거실"), makeTile(symbol: "gauge")] {
                let plain = try draw(tile, look)
                let warned = try draw(tile, look, state: "연결 안 됨")
                #expect(!changedPixels(plain, warned).isEmpty)
                #expect(try changedPixels(warned, draw(tile, look, state: "연결 안 됨", quota: makeQuota())).isEmpty)
                #expect(try changedPixels(plain, draw(tile, look, state: " ", value: "")).isEmpty)
            }
        }
    }

    @Test func usageWithoutANameUsesTheBottomOfTheKey() async throws {
        for look in Self.looks {
            await Task.yield()
            let empty = try draw(nil, look)
            for extra in Self.extras {
                for symbol in ["gauge", ""] {
                    let layout = KeyLayout.quota(hasSecondary: extra.secondary != nil, hasNote: extra.note != nil,
                                                 badge: look.badge, hasIcon: !symbol.isEmpty, hasCaptions: false)
                    let rows = [layout.icon, layout.account, layout.primary, layout.countdown, layout.secondary,
                                layout.note].compactMap { $0?.insetBy(dx: -1, dy: -1).integral }
                    let image = try draw(makeTile(symbol: symbol), look,
                                         quota: makeQuota(secondary: extra.secondary, note: extra.note))
                    let pixels = changedPixels(empty, image)
                    for row in rows { #expect(pixels.contains { row.contains($0) }, "\(look) \(extra) \(row)") }
                    #expect(pixels.allSatisfy { pixel in rows.contains { $0.contains(pixel) } }, "\(look) \(extra)")
                }
            }
        }
    }

    // MARK: Preview

    @Test func previewFollowsTheSameRules() {
        func preview(_ tile: Tile, state: String? = nil, value: String? = nil,
                     quota: QuotaPresentation? = nil) -> KeyPreview {
            KeyPreview(Entry(tile: tile, visible: true), face: (tile, state), value: value, quota: quota)
        }
        #expect(!preview(makeTile("거실", symbol: "star.fill")).isSparse)
        let name = preview(makeTile("거실"), state: "켜짐", value: "23 °C")
        #expect(name.isSparse && !name.hasIcon && name.captionLines == ["거실"])
        // There is room for the name next to a state and a value.
        #expect(name.title == "거실" && name.valueRow == "23 °C")

        let icon = preview(makeTile(symbol: "star.fill"), state: "켜짐")
        #expect(icon.isSparse && icon.hasIcon && icon.captionLines.isEmpty && icon.captions.isEmpty)
        #expect(icon.title.isEmpty)
        #expect(icon.helpText == "이름 없는 키" && icon.accessibilityText == "이름 없는 키, 켜짐")
        #expect(preview(makeTile("", "조명", symbol: "star.fill")).captions == "조명")

        let usage = preview(makeTile(symbol: "gauge"), quota: makeQuota())
        #expect(usage.quota != nil && usage.captionLines.isEmpty)
        #expect(usage.helpText == "Claude Max 사용량" && usage.accessibilityText == "Claude Max 사용량")
    }

    @Test func serviceStatesAndWarningsStayVisible() {
        for tile in [makeTile("거실"), makeTile(symbol: "star.fill")] {
            let offline = ServiceFace.discord(nil, warning: false, talking: false, deafen: false)
                .automatic(on: tile, captioned: false)
            #expect(offline.tile.symbol == "exclamationmark.triangle.fill" && offline.state == "연결 안 됨")
            #expect(offline.tile.title == tile.title)
            // A state without an icon of its own adds none.
            let idle = ServiceFace.recording(.idle).automatic(on: tile)
            #expect(idle.tile.symbol == tile.symbol && idle.state == "대기")
        }
    }

    // MARK: Helpers

    /// All upright pixels that differ, with the origin at the bottom left.
    private func changedPixels(_ old: NSBitmapImageRep, _ new: NSBitmapImageRep) -> [NSRect] {
        var pixels: [NSRect] = []
        // KeyRenderer produces packed four-byte pixels. Comparing them directly avoids holding
        // the main actor across millions of per-pixel AppKit calls during other timed tests.
        guard old.pixelsWide == 72, new.pixelsWide == 72, old.pixelsHigh == 72, new.pixelsHigh == 72,
              old.bytesPerRow >= 288, new.bytesPerRow >= 288,
              old.bitsPerPixel == 32, new.bitsPerPixel == 32, !old.isPlanar, !new.isPlanar,
              let before = old.bitmapData, let after = new.bitmapData else {
            Issue.record("Unexpected key image format")
            return []
        }
        let strideA = old.bytesPerRow, strideB = new.bytesPerRow
        for y in 0..<72 {
            for x in 0..<72 {
                // The stored image is rotated by 180 degrees and counted from the top left.
                let offset = (71 - x) * 4
                if memcmp(before + y * strideA + offset, after + y * strideB + offset, 4) != 0 {
                    pixels.append(NSRect(x: x, y: y, width: 1, height: 1))
                }
            }
        }
        return pixels
    }

    private func bounds(_ pixels: [NSRect]) -> NSRect? {
        pixels.dropFirst().reduce(pixels.first) { $0?.union($1) }
    }
}

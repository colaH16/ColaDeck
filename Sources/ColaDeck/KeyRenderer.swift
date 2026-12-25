import AppKit
import DeckCore

/// An opaque sRGB color with the arithmetic needed to keep icons legible.
struct KeyColor: Equatable, Sendable {
    let red, green, blue: Double

    static let white = KeyColor(red: 1, green: 1, blue: 1)

    init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    init(_ hex: Int) {
        self.init(red: Double((hex >> 16) & 0xff) / 255,
                  green: Double((hex >> 8) & 0xff) / 255,
                  blue: Double(hex & 0xff) / 255)
    }

    var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: 1) }

    private var luminance: Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG contrast ratio, 1...21.
    func contrast(with other: KeyColor) -> Double {
        let pair = (luminance, other.luminance)
        return (max(pair.0, pair.1) + 0.05) / (min(pair.0, pair.1) + 0.05)
    }

    /// Keeps the hue where possible, adding only as much white as the contrast needs.
    func legible(on background: KeyColor, ratio: Double = 3.5) -> KeyColor {
        for step in 0..<20 {
            let mix = Double(step) / 20
            let color = KeyColor(red: red + (1 - red) * mix, green: green + (1 - green) * mix,
                                 blue: blue + (1 - blue) * mix)
            if color.contrast(with: background) >= ratio { return color }
        }
        return .white
    }
}

extension NeighborFeedback.Phase {
    func background(_ strength: FeedbackStrength) -> KeyColor {
        let shades: (subtle: Int, standard: Int, strong: Int)
        switch self {
        case .pressed: shades = (0x214569, 0x1d6391, 0x2678ac)
        case .warning: shades = (0x674313, 0xaa5a09, 0xc15b00)
        case .cancelled: shades = (0x83232c, 0xbd202d, 0xde1425)
        case .stopRequested: shades = (0x1e406b, 0x165ca8, 0x006bd4)
        case .folderOpened: shades = (0x174c40, 0x087255, 0x00825c)
        }
        switch strength {
        case .subtle: return KeyColor(shades.subtle)
        case .standard: return KeyColor(shades.standard)
        case .strong: return KeyColor(shades.strong)
        }
    }

    var badge: KeyColor {
        switch self {
        case .pressed: KeyColor(0x8dd6ff)
        case .warning: KeyColor(0xffb144)
        case .cancelled: KeyColor(0xff756d)
        case .stopRequested: KeyColor(0x80baff)
        case .folderOpened: KeyColor(0x64dda8)
        }
    }
}

/// Upright 72pt key geometry with the origin at the bottom left.
enum KeyLayout {
    enum Badge: CaseIterable, Sendable { case none, small, large }

    /// Clear ring between a badge and everything around it.
    static let badgeGap: CGFloat = 1.5
    static let state = NSRect(x: 3, y: 21, width: 66, height: 20)

    static func badge(_ badge: Badge) -> NSRect? {
        let size: CGFloat
        switch badge {
        case .none: return nil
        case .small: size = 16
        case .large: size = 26
        }
        return NSRect(x: 70 - size, y: 70 - size, width: size, height: size)
    }

    static func icon(hasState: Bool, badge: Badge) -> NSRect {
        switch badge {
        case .none:
            hasState ? NSRect(x: 22, y: 43, width: 28, height: 24) : NSRect(x: 14, y: 27, width: 44, height: 36)
        case .small:
            hasState ? NSRect(x: 22, y: 43, width: 28, height: 24) : NSRect(x: 20, y: 27, width: 32, height: 34)
        case .large:
            hasState ? NSRect(x: 9, y: 43, width: 31, height: 23) : NSRect(x: 9, y: 27, width: 31, height: 36)
        }
    }

    static func title(hasState: Bool) -> NSRect {
        hasState ? NSRect(x: 4, y: 3, width: 64, height: 16) : NSRect(x: 5, y: 6, width: 62, height: 18)
    }

    /// A key with two captions. From the top: icon, state, value, title and subtitle.
    struct Captions: Equatable, Sendable {
        let icon: NSRect
        let state: NSRect?
        let value: NSRect?
        let title: NSRect
        let subtitle: NSRect
    }

    /// Rows are as high as the glyphs rather than the line height of the font, which leaves
    /// room for both captions below a live value. Only a state together with a value moves
    /// the rows for a large badge.
    static func captions(hasState: Bool, hasValue: Bool, badge: Badge) -> Captions {
        func row(_ y: CGFloat, _ height: CGFloat) -> NSRect {
            // The lowest row also has to clear the round corners of the pressed border.
            let inset: CGFloat = y < 5 ? 6 : 5
            return NSRect(x: inset, y: y, width: 72 - 2 * inset, height: height)
        }
        func icon(_ y: CGFloat, _ height: CGFloat) -> NSRect {
            switch badge {
            case .none: NSRect(x: 16, y: y, width: 40, height: height)
            case .small: NSRect(x: 20, y: y, width: 32, height: height)
            case .large: NSRect(x: 9, y: y, width: 31, height: height)
            }
        }
        switch (hasState, hasValue) {
        case (false, false):
            return Captions(icon: icon(34, 32), state: nil, value: nil, title: row(18, 13), subtitle: row(4, 13))
        case (true, true) where badge == .large:
            return Captions(icon: icon(45, 21), state: row(32, 10), value: row(22.25, 9.5),
                            title: row(13, 9), subtitle: row(4, 9))
        case (true, true):
            return Captions(icon: icon(52.5, 15.5), state: row(37.5, 13.5), value: row(25.5, 11.5),
                            title: row(14.5, 10.5), subtitle: row(4, 10.5))
        default:
            let live = row(27.5, 14.5)
            return Captions(icon: icon(45, 22), state: hasState ? live : nil, value: hasValue ? live : nil,
                            title: row(15.5, 11.5), subtitle: row(4, 11.5))
        }
    }

    /// A key with account usage. From the top: icon and account, usage, countdown, longer window,
    /// note and captions.
    struct Quota: Equatable, Sendable {
        /// Nil only beside a large badge, where a note may need the room.
        let icon: NSRect?
        let account: NSRect
        let primary: NSRect
        let countdown: NSRect
        let secondary: NSRect?
        let note: NSRect?
        /// Title and subtitle side by side.
        let captions: NSRect
    }

    /// Only a large badge moves the rows. If everything is shown beside one, the note moves up next to it.
    static func quota(hasSecondary: Bool, hasNote: Bool, badge: Badge) -> Quota {
        let isLarge = badge == .large
        let raisesNote = isLarge && hasSecondary && hasNote
        let hasLowerNote = hasNote && !raisesNote
        // `extra` is the height of the longer window and of the note.
        let heights: (captions: CGFloat, extra: CGFloat, countdown: CGFloat, primary: CGFloat)
        switch (isLarge, hasSecondary, hasLowerNote) {
        case (false, false, false): heights = (11.5, 0, 15, 20)
        case (false, true, true): heights = (9, 8.5, 9, 13.5)
        case (false, _, _): heights = (10, 10, 11.5, 17)
        case (true, false, false): heights = (10, 0, 11, 17.5)
        case (true, _, _): heights = (9, 8.5, 8.5, 12.5)
        }

        // Stacked from the bottom. Everything up to `primary` stays below the badge.
        var y: CGFloat = 4
        func row(_ height: CGFloat) -> NSRect {
            let inset: CGFloat = y < 5 ? 6 : 5
            defer { y += height }
            return NSRect(x: inset, y: y, width: 72 - 2 * inset, height: height)
        }
        let captions = row(heights.captions)
        let lowerNote = hasLowerNote ? row(heights.extra) : nil
        let secondary = hasSecondary ? row(heights.extra) : nil
        let countdown = row(heights.countdown)
        let primary = row(heights.primary)

        let icon = NSRect(x: 5, y: 55, width: 11, height: 11)
        let besideBadge = NSRect(x: 5, y: 43, width: 37, height: 11)
        let account = !isLarge ? NSRect(x: 18, y: 54.5, width: 34, height: 12.5)
            : raisesNote ? NSRect(x: 5, y: 55, width: 37, height: 12) : besideBadge
        return Quota(icon: raisesNote ? nil : icon, account: account, primary: primary, countdown: countdown,
                     secondary: secondary, note: raisesNote ? besideBadge : lowerNote, captions: captions)
    }
}

enum KeyRenderer {
    private static let side = 72

    static let idleBackground = KeyColor(red: 0.11, green: 0.12, blue: 0.14)
    /// The pressed key looks the same in every phase; only its badge changes.
    static let mainBackground = KeyColor(0x4a4e55)
    static let badgeGlyph = KeyColor(0x10141a)

    static let tints: [KeyColor] = [
        KeyColor(red: 0.25, green: 0.65, blue: 1.00), // blue
        KeyColor(red: 0.25, green: 0.90, blue: 0.45), // green
        KeyColor(red: 1.00, green: 0.87, blue: 0.20), // yellow
        KeyColor(red: 1.00, green: 0.60, blue: 0.15), // orange
        KeyColor(red: 1.00, green: 0.35, blue: 0.35), // red
        KeyColor(red: 0.76, green: 0.48, blue: 1.00), // purple
    ]

    /// `pressed` draws the main key, badged with `feedback ?? .pressed`. Otherwise a
    /// `feedback` draws a neighbor. `isolated` enlarges the badge of a main key that
    /// has no neighbor to carry the color. `value` takes the title's place if there is a `state`,
    /// unless the tile has a subtitle: then both captions stay. `quota` is only drawn without a
    /// visible `state` or `value`, so it can never cover a warning.
    @MainActor static func jpeg(_ tile: Tile?, pressed: Bool, state: String? = nil, value: String? = nil,
                                feedback: NeighborFeedback.Phase? = nil,
                                strength: FeedbackStrength = .standard,
                                isolated: Bool = false,
                                quota: QuotaPresentation? = nil) -> Data? {
        bitmap(tile, pressed: pressed, state: state, value: value, feedback: feedback,
               strength: strength, isolated: isolated, quota: quota)?
            .representation(using: .jpeg, properties: [.compressionFactor: 0.92])
    }

    /// The rotated image before compression.
    @MainActor static func bitmap(_ tile: Tile?, pressed: Bool, state: String? = nil, value: String? = nil,
                                  feedback: NeighborFeedback.Phase? = nil,
                                  strength: FeedbackStrength = .standard,
                                  isolated: Bool = false,
                                  quota: QuotaPresentation? = nil) -> NSBitmapImageRep? {
        guard let base = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let rep = base.retagging(with: .sRGB),
            let context = NSGraphicsContext(bitmapImageRep: rep)
        else { return nil }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.imageInterpolation = .high

        // Rotate all drawing 180 degrees: the MK.2 panel is mounted upside down.
        let cg = context.cgContext
        cg.translateBy(x: CGFloat(side), y: CGFloat(side))
        cg.scaleBy(x: -1, y: -1)

        let phase = pressed ? (feedback ?? .pressed) : feedback
        let background = pressed ? mainBackground : phase?.background(strength) ?? idleBackground
        let badge: KeyLayout.Badge = phase == nil ? .none : pressed && isolated ? .large : .small

        let bounds = NSRect(x: 0, y: 0, width: side, height: side)
        background.nsColor.setFill()
        bounds.fill()
        if pressed {
            let border = NSBezierPath(
                roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 8, yRadius: 8)
            border.lineWidth = 3
            KeyColor.white.nsColor.setStroke()
            border.stroke()
        }
        if let tile {
            let tint = tints[min(max(tile.colorIndex, 0), tints.count - 1)]
            let legibleTint = phase == nil ? tint : tint.legible(on: background)
            if let quota, visibleText(state) == nil, visibleText(value) == nil {
                drawQuota(quota, on: tile, tint: legibleTint, background: background, badge: badge, cg: cg)
            } else {
                drawKey(tile, tint: legibleTint, state: state, value: value, badge: badge, cg: cg)
            }
        }
        if let phase, let rect = KeyLayout.badge(badge) {
            drawBadge(phase, in: rect, background: background)
        }
        context.flushGraphics()
        return rep
    }

    @MainActor private static func drawKey(
        _ tile: Tile, tint: KeyColor, state: String?, value: String?, badge: KeyLayout.Badge, cg: CGContext
    ) {
        if let subtitle = visibleText(tile.subtitle) {
            return drawCaptions(tile, subtitle: subtitle, tint: tint, state: visibleText(state),
                                value: visibleText(value), badge: badge, cg: cg)
        }
        let hasState = state != nil || value != nil
        let title = KeyLayout.title(hasState: hasState)
        drawSymbol(tile.symbol, tint: tint.nsColor, in: KeyLayout.icon(hasState: hasState, badge: badge), cg: cg)
        if let state {
            drawTitle(state, in: KeyLayout.state, size: state.count > 8 ? 11 : 14)
        } else if let value {
            drawValue(value, in: KeyLayout.state, largest: 16)
        }
        if state != nil, let value {
            drawValue(value, in: title, largest: 13)
        } else {
            drawTitle(tile.title, in: title, size: hasState ? 11 : 12)
        }
    }

    // MARK: Two captions

    /// Smaller Korean captions are hard to read, so longer ones end in an ellipsis instead.
    static let smallestCaption: CGFloat = 9

    /// A single trimmed line, or nil if nothing would be visible.
    static func visibleText(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text.components(separatedBy: .newlines).joined(separator: " ")
    }

    @MainActor private static func drawCaptions(
        _ tile: Tile, subtitle: String, tint: KeyColor, state: String?, value: String?,
        badge: KeyLayout.Badge, cg: CGContext
    ) {
        let layout = KeyLayout.captions(hasState: state != nil, hasValue: value != nil, badge: badge)
        drawSymbol(tile.symbol, tint: tint.nsColor, in: layout.icon, cg: cg)
        let title = visibleText(tile.title) ?? ""
        let sizes = captionSizes(title: title, subtitle: subtitle, in: layout)
        drawLine(subtitle, size: sizes.subtitle, live: false, in: layout.subtitle, cg: cg)
        drawLine(title, size: sizes.title, live: false, in: layout.title, cg: cg)
        if let value, let row = layout.value {
            drawLine(value, size: lineSize(value, live: true, in: row), live: true, in: row, cg: cg)
        }
        // Last, so that nothing can cover it.
        if let state, let row = layout.state {
            drawLine(state, size: lineSize(state, live: true, in: row), live: true, in: row, cg: cg)
        }
    }

    /// The subtitle is never larger than the title.
    @MainActor static func captionSizes(
        title: String, subtitle: String, in layout: KeyLayout.Captions
    ) -> (title: CGFloat, subtitle: CGFloat) {
        let size = lineSize(title, live: false, in: layout.title)
        return (size, min(size, lineSize(subtitle, live: false, in: layout.subtitle)))
    }

    /// The largest font size for the height of a row. Korean glyphs are almost as high as the font size.
    private static func largestSize(in row: NSRect) -> CGFloat {
        (row.height / 1.045 * 2).rounded(.down) / 2
    }

    /// The largest font size that shows the whole text in a caption row, or the smallest allowed one.
    @MainActor static func lineSize(_ text: String, live: Bool, in row: NSRect) -> CGFloat {
        let largest = largestSize(in: row)
        let smallest = min(live ? smallestValue : smallestCaption, largest)
        var size = largest
        while size > smallest, lineWidth(makeLine(text, size: size, live: live)) > row.width { size -= 0.5 }
        return max(size, smallest)
    }

    /// Ends in an ellipsis if the text is wider than `width`.
    @MainActor static func fittedLine(_ text: String, size: CGFloat, live: Bool, width: CGFloat,
                                      color: KeyColor = .white) -> CTLine {
        let line = makeLine(text, size: size, live: live, color: color)
        guard lineWidth(line) > width else { return line }
        let ellipsis = makeLine("…", size: size, live: live, color: color)
        return CTLineCreateTruncatedLine(line, Double(width), .end, ellipsis) ?? line
    }

    static func lineWidth(_ line: CTLine) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    @MainActor private static func makeLine(_ text: String, size: CGFloat, live: Bool,
                                            color: KeyColor = .white) -> CTLine {
        let font = live ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
            : NSFont.systemFont(ofSize: size, weight: .semibold)
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.nsColor.cgColor,
        ]))
    }

    @MainActor private static func drawLine(
        _ text: String, size: CGFloat, live: Bool, in row: NSRect, color: KeyColor = .white, cg: CGContext
    ) {
        let line = fittedLine(text, size: size, live: live, width: row.width, color: color)
        cg.saveGState()
        // Keeps emoji and stacked marks out of the other rows.
        cg.clip(to: row.insetBy(dx: -1, dy: -1))
        cg.textMatrix = .identity
        // Both Korean glyphs and digits are centered about 0.36 em above the baseline.
        // A whole number keeps horizontal strokes sharp.
        cg.textPosition = CGPoint(x: row.midX - lineWidth(line) / 2, y: (row.midY - 0.36 * size).rounded())
        CTLineDraw(line, cg)
        cg.restoreGState()
    }

    // MARK: Account usage

    /// Tells an old value or a fetch status from the usage itself. As legible as white text.
    static func quotaNoteColor(on background: KeyColor) -> KeyColor {
        KeyColor(0xffcf70).legible(on: background, ratio: 4.3)
    }

    @MainActor private static func drawQuota(
        _ quota: QuotaPresentation, on tile: Tile, tint: KeyColor, background: KeyColor,
        badge: KeyLayout.Badge, cg: CGContext
    ) {
        let secondary = visibleText(quota.secondary), note = visibleText(quota.note)
        let layout = KeyLayout.quota(hasSecondary: secondary != nil, hasNote: note != nil, badge: badge)
        if let icon = layout.icon { drawSymbol(tile.symbol, tint: tint.nsColor, in: icon, cg: cg) }
        if let account = visibleText(quota.account) {
            let size = lineSize(account, live: true, in: layout.account)
            // Lines are centered in their row. A row as wide as the text starts right after the icon.
            var row = layout.account
            row.size.width = min(row.width, lineWidth(makeLine(account, size: size, live: true)))
            drawLine(account, size: size, live: true, in: row, cg: cg)
        }

        let captions = quotaCaptions([tile.title, tile.subtitle].compactMap { visibleText($0) }, in: layout.captions)
        for caption in captions {
            drawLine(caption.text, size: caption.size, live: false, in: caption.row, cg: cg)
        }

        func draw(_ text: String?, in row: NSRect?, color: KeyColor) {
            guard let text, let row else { return }
            drawLine(text, size: lineSize(text, live: true, in: row), live: true, in: row, color: color, cg: cg)
        }
        draw(note, in: layout.note, color: quotaNoteColor(on: background))
        draw(secondary, in: layout.secondary, color: .white)
        draw(visibleText(quota.countdown), in: layout.countdown, color: .white)
        draw(visibleText(quota.primary) ?? "--", in: layout.primary, color: .white)
    }

    struct QuotaCaption: Equatable {
        let text: String
        let size: CGFloat
        let row: NSRect
    }

    /// Places a title and an optional subtitle side by side at one size. If they do not fit, each
    /// keeps at least half of the row.
    @MainActor static func quotaCaptions(_ texts: [String], in row: NSRect) -> [QuotaCaption] {
        guard let title = texts.first else { return [] }
        guard texts.count > 1 else {
            return [QuotaCaption(text: title, size: lineSize(title, live: false, in: row), row: row)]
        }
        let subtitle = texts[1]
        let gap: CGFloat = 4
        let room = row.width - gap
        func width(_ text: String, _ size: CGFloat) -> CGFloat {
            lineWidth(makeLine(text, size: size, live: false))
        }
        var size = largestSize(in: row)
        let smallest = min(smallestCaption, size)
        while size > smallest, width(title, size) + width(subtitle, size) > room { size -= 0.5 }
        size = max(size, smallest)

        var first = width(title, size), second = width(subtitle, size)
        if first + second > room {
            if second <= room / 2 {
                first = room - second
            } else if first <= room / 2 {
                second = room - first
            } else {
                first = room / 2
                second = room / 2
            }
        }
        let x = row.midX - (first + gap + second) / 2
        return [
            QuotaCaption(text: title, size: size,
                         row: NSRect(x: x, y: row.minY, width: first, height: row.height)),
            QuotaCaption(text: subtitle, size: size,
                         row: NSRect(x: x + first + gap, y: row.minY, width: second, height: row.height)),
        ]
    }

    // MARK: Live values

    static let smallestValue: CGFloat = 8

    /// The largest font size that shows the whole text, so that no digit or unit is cut off.
    @MainActor static func valueSize(_ value: String, in box: NSSize, largest: CGFloat) -> CGFloat {
        var size = largest
        while size > smallestValue {
            let needed = valueText(value, size: size).size()
            // Leaves room for rounding, which could otherwise truncate a text that just fits.
            if needed.width <= box.width - 1 && needed.height <= box.height { return size }
            size -= 0.5
        }
        return smallestValue
    }

    @MainActor private static func valueText(_ value: String, size: CGFloat) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        let line = value.components(separatedBy: .newlines).joined(separator: " ")
        return NSAttributedString(string: line, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold),
            .foregroundColor: KeyColor.white.nsColor,
            .paragraphStyle: style,
        ])
    }

    @MainActor private static func drawValue(_ value: String, in rect: NSRect, largest: CGFloat) {
        let text = valueText(value, size: valueSize(value, in: rect.size, largest: largest))
        // Text starts at the top. Lowering it by half of the free height centers a small one.
        var box = rect
        box.size.height -= max(0, rect.height - text.size().height) / 2
        text.draw(with: box, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    /// Vector glyphs, so a badge never depends on the installed symbol set.
    @MainActor private static func drawBadge(
        _ phase: NeighborFeedback.Phase, in rect: NSRect, background: KeyColor
    ) {
        // The gap opens the white border of a main key around the badge.
        background.nsColor.setFill()
        NSBezierPath(ovalIn: rect.insetBy(dx: -KeyLayout.badgeGap, dy: -KeyLayout.badgeGap)).fill()
        phase.badge.nsColor.setFill()
        NSBezierPath(ovalIn: rect).fill()

        let size = rect.width
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: rect.midX + x * size, y: rect.midY + y * size)
        }
        func dot(_ center: NSPoint, radius: CGFloat) {
            let r = radius * size
            NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)).fill()
        }
        let path = NSBezierPath()
        path.lineWidth = 0.13 * size
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        func line(_ points: NSPoint...) {
            path.move(to: points[0])
            points.dropFirst().forEach { path.line(to: $0) }
        }

        badgeGlyph.nsColor.setFill()
        badgeGlyph.nsColor.setStroke()
        switch phase {
        case .pressed:
            dot(point(0, 0), radius: 0.2)
        case .warning:
            line(point(0, 0.26), point(0, -0.03))
            dot(point(0, -0.25), radius: 0.08)
        case .cancelled:
            line(point(-0.18, -0.18), point(0.18, 0.18))
            line(point(-0.18, 0.18), point(0.18, -0.18))
        case .stopRequested:
            line(point(-0.18, -0.18), point(0.18, 0.18))
            line(point(-0.08, 0.18), point(0.18, 0.18), point(0.18, -0.08))
        case .folderOpened:
            line(point(-0.22, 0), point(-0.06, -0.16), point(0.22, 0.17))
        }
        if !path.isEmpty { path.stroke() }
    }

    @MainActor private static func drawSymbol(
        _ name: String, tint: NSColor, in box: NSRect, cg: CGContext
    ) {
        let config = NSImage.SymbolConfiguration(pointSize: 30, weight: .semibold)
        let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "questionmark.app", accessibilityDescription: nil)
        guard let symbol, let image = symbol.withSymbolConfiguration(config),
              image.size.width > 0, image.size.height > 0
        else {
            tint.setFill()
            NSBezierPath(ovalIn: NSRect(x: box.midX - 12, y: box.midY - 12,
                                        width: 24, height: 24)).fill()
            return
        }
        let scale = min(box.width / image.size.width, box.height / image.size.height)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let target = NSRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2,
                            width: size.width, height: size.height)
        // Tint inside an isolated layer so only the symbol's pixels are colored.
        cg.saveGState()
        cg.beginTransparencyLayer(auxiliaryInfo: nil)
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1)
        tint.setFill()
        box.insetBy(dx: -2, dy: -2).fill(using: .sourceAtop)
        cg.endTransparencyLayer()
        cg.restoreGState()
    }

    @MainActor private static func drawTitle(_ title: String, in rect: NSRect, size: CGFloat) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        let line = title.components(separatedBy: .newlines).joined(separator: " ")
        NSAttributedString(string: line, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .semibold),
            .foregroundColor: KeyColor.white.nsColor,
            .paragraphStyle: style,
        ]).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

import AppKit
import DeckCore

enum KeyRenderer {
    private static let side = 72

    @MainActor private static let tints: [NSColor] = [
        NSColor(srgbRed: 0.25, green: 0.65, blue: 1.00, alpha: 1), // blue
        NSColor(srgbRed: 0.25, green: 0.90, blue: 0.45, alpha: 1), // green
        NSColor(srgbRed: 1.00, green: 0.87, blue: 0.20, alpha: 1), // yellow
        NSColor(srgbRed: 1.00, green: 0.60, blue: 0.15, alpha: 1), // orange
        NSColor(srgbRed: 1.00, green: 0.35, blue: 0.35, alpha: 1), // red
        NSColor(srgbRed: 0.76, green: 0.48, blue: 1.00, alpha: 1), // purple
    ]

    @MainActor static func jpeg(_ tile: Tile?, pressed: Bool, state: String? = nil,
                                feedback: NeighborFeedback.Phase? = nil) -> Data? {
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

        let bounds = NSRect(x: 0, y: 0, width: side, height: side)

        NSColor(srgbRed: 0.11, green: 0.12, blue: 0.14, alpha: 1).setFill()
        bounds.fill()
        if let tile {
            drawKey(tile, pressed: pressed, state: state, in: bounds, cg: cg)
        }
        if let feedback { drawFeedback(feedback, in: bounds) }
        context.flushGraphics()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.92])
    }

    @MainActor private static func drawKey(_ tile: Tile, pressed: Bool, state: String?, in bounds: NSRect, cg: CGContext) {
        let tint = tints[min(max(tile.colorIndex, 0), tints.count - 1)]
        if pressed {
            tint.withAlphaComponent(0.30).setFill()
            bounds.fill(using: .sourceOver)
            let border = NSBezierPath(
                roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 8, yRadius: 8)
            border.lineWidth = 3
            tint.setStroke()
            border.stroke()
        }

        if let state {
            drawSymbol(tile.symbol, tint: tint, in: NSRect(x: 22, y: 43, width: 28, height: 24), cg: cg)
            drawTitle(state, in: NSRect(x: 3, y: 21, width: 66, height: 20), size: state.count > 8 ? 11 : 14)
            drawTitle(tile.title, in: NSRect(x: 4, y: 3, width: 64, height: 16), size: 11)
        } else {
            drawSymbol(tile.symbol, tint: tint, in: NSRect(x: 14, y: 27, width: 44, height: 36), cg: cg)
            drawTitle(tile.title, in: NSRect(x: 5, y: 6, width: 62, height: 18))
        }
    }

    @MainActor private static func drawFeedback(_ phase: NeighborFeedback.Phase, in bounds: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }

        let color: NSColor
        let glyph: NSColor
        let symbol: String
        switch phase {
        case .warning:
            color = NSColor(srgbRed: 1.00, green: 0.72, blue: 0.10, alpha: 1)
            glyph = .black
            symbol = "exclamationmark"
        case .cancelled:
            color = NSColor(srgbRed: 0.72, green: 0.74, blue: 0.77, alpha: 1)
            glyph = .black
            symbol = "xmark"
        case .stopRequested:
            color = NSColor(srgbRed: 0.90, green: 0.10, blue: 0.12, alpha: 1)
            glyph = .white
            symbol = "stop.fill"
        case .folderOpened:
            color = NSColor(srgbRed: 0.25, green: 0.90, blue: 0.45, alpha: 1)
            glyph = .black
            symbol = "folder.fill"
        }

        // The stroke covers only the outer 4pt of the key.
        let border = NSBezierPath(
            roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 8, yRadius: 8)
        border.lineWidth = 4
        color.setStroke()
        border.stroke()

        // A 14pt corner tab stays clear of the icon box, which ends at x = 58.
        let patch = NSRect(x: bounds.maxX - 14, y: bounds.maxY - 14, width: 14, height: 14)
        color.setFill()
        NSBezierPath(roundedRect: patch, xRadius: 4, yRadius: 4).fill()
        drawSymbol(symbol, tint: glyph, in: patch.insetBy(dx: 2.5, dy: 2.5), cg: cg)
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

    @MainActor private static func drawTitle(_ title: String, in rect: NSRect, size: CGFloat = 12) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        let line = title.components(separatedBy: .newlines).joined(separator: " ")
        NSAttributedString(string: line, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .semibold),
            .foregroundColor: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
            .paragraphStyle: style,
        ]).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

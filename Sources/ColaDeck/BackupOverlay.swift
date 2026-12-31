import AppKit
import DeckCore

/// Nonactivating. Never displays a file name, the underlying error or any key details.
@MainActor
final class BackupOverlay {
    private var panel: NSPanel?
    private var expiry: Task<Void, Never>?

    func hide() {
        expiry?.cancel()
        panel?.orderOut(nil)
        panel = nil
    }

    /// `grid` only keeps the warnings of two profiles apart on the screen.
    func show(local: Bool, profile: String, grid: DeckGrid) {
        hide()
        guard let area = NSScreen.main?.visibleFrame, ConsoleSession.current() == .unlocked else { return }
        let frame = NSRect(x: area.maxX - 356, y: area.maxY - (grid == .mk2 ? 94 : 182), width: 340, height: 78)
        let window = NSPanel(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless],
                             backing: .buffered, defer: false)
        window.isFloatingPanel = true
        window.level = .floating
        window.hidesOnDeactivate = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.sharingType = .none
        window.collectionBehavior = [.transient, .canJoinAllSpaces, .fullScreenAuxiliary]
        let background = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        background.material = .hudWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 14
        background.layer?.masksToBounds = true
        let label = NSTextField(labelWithString: "\(local ? "이 Mac에" : "지정 폴더에") 백업 실패 · \(profile)")
        label.font = .boldSystemFont(ofSize: 15)
        label.lineBreakMode = .byTruncatingTail
        label.frame = NSRect(x: 18, y: 40, width: 310, height: 23)
        let note = NSTextField(labelWithString: "설정 › 백업 및 복원에서 확인하세요.")
        note.frame = NSRect(x: 18, y: 14, width: 310, height: 20)
        background.addSubview(label)
        background.addSubview(note)
        window.contentView = background
        window.orderFrontRegardless()
        panel = window
        expiry = Task { [weak self] in
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                if ConsoleSession.current() != .unlocked { break }
            }
            self?.hide()
        }
    }
}

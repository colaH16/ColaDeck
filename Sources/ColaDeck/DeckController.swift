import AppKit
import Combine
import DeckCore

/// Navigation on the physical device is independent from the editor selection.
struct DeviceScreen {
    private(set) var session: ConsoleSession = .unknown
    private(set) var page: UUID?
    private(set) var entries: [Entry?] = Array(repeating: nil, count: 15)

    mutating func transition(to state: ConsoleSession, board: Board) {
        session = state
        page = nil
        refresh(board)
    }

    mutating func refresh(_ board: Board) {
        guard session != .unknown else {
            entries = Array(repeating: nil, count: 15)
            page = nil
            return
        }
        let locked = session == .locked
        let start = locked ? board.lockedStart : board.normalStart
        var current = page ?? start
        if !board.contains(current) || (locked && !board.pages.contains(current)
            && board.slots(current, locked: true).allSatisfy({ $0 == nil })) {
            current = start
        }
        page = current
        entries = board.slots(current, locked: locked)
    }

    mutating func press(_ keys: Set<Int>, board: Board) -> Bool {
        guard session != .unknown, keys.count == 1, let index = keys.first,
              let page, let dest = board.destination(from: page, index: index, locked: session == .locked)
        else { return false }
        self.page = dest
        refresh(board)
        return true
    }
}

@MainActor
final class DeckController: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var status = "USB 연결 안 됨"
    @Published private(set) var isConnected = false
    @Published private(set) var stopping = false
    @Published private(set) var pressed = Set<Int>()
    private var worker: DeckWorker?
    private var screen = DeviceScreen()
    private var board = Board(first: [])
    private var observation: AnyCancellable?
    private var applications: NSKeyValueObservation?
    private var activity: NSObjectProtocol?
    private var generation: UInt64 = 0
    private var revision: UInt64 = 0
    private var images: [Tile: KeyBitmaps] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = NSWorkspace.shared.notificationCenter
        applications = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
            DispatchQueue.main.async { self?.checkOwnership() }
        }
        center.addObserver(self, selector: #selector(sleeping), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(waking), name: NSWorkspace.didWakeNotification, object: nil)
    }

    private var officialAppRunning: Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier?.lowercased() == "com.elgato.streamdeck"
        }
    }

    private func checkOwnership() {
        guard let worker, !stopping, officialAppRunning else { return }
        stopping = true
        status = "Elgato 앱 실행 · USB 반납 중…"
        worker.stop()
    }

    @objc private func sleeping() { worker?.suspend(true) }
    @objc private func waking() { worker?.suspend(false) }

    func applicationWillTerminate(_ notification: Notification) {
        worker?.shutdown()
        finish()
    }

    func toggle(editor: EditorModel) {
        if let worker {
            stopping = true
            status = "반납 중…"
            worker.stop()
            return
        }
        guard !editor.isProtected else {
            status = "배치 파일을 확인하세요."
            return
        }
        guard !officialAppRunning else {
            status = "Elgato 앱을 종료한 뒤 연결하세요."
            return
        }
        status = "MK.2 연결 중…"
        isConnected = true
        board = editor.layout
        observation = editor.$layout.dropFirst().sink { [weak self] layout in
            guard let self else { return }
            self.board = layout
            self.screen.refresh(layout)
            self.render()
        }
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Stream Deck USB input"
        )
        let device = DeckWorker { [weak self] event in
            DispatchQueue.main.async { [weak self] in self?.receive(event) }
        }
        worker = device
        device.start()
    }

    private func receive(_ event: DeckEvent) {
        if case .ended(let error) = event {
            finish()
            status = error?.message ?? "USB 반납 완료"
            return
        }
        guard !stopping else { return }
        switch event {
        case .session(let state, let id):
            generation = id
            screen.transition(to: state, board: board)
            render()
        case .input(let id, let version, let down, let held):
            guard id == generation, version == revision else { return }
            pressed = held
            if screen.press(down, board: board) { render() }
        case .ended: break
        }
    }

    private func render() {
        guard let worker, generation != 0, !stopping else { return }
        pressed = []
        revision &+= 1
        var next: [Tile: KeyBitmaps] = [:]
        let keys: [KeyBitmaps?] = screen.entries.map { entry in
            guard let tile = entry?.tile else { return nil }
            if let cached = images[tile] ?? next[tile] {
                next[tile] = cached
                return cached
            }
            guard let up = KeyRenderer.jpeg(tile, pressed: false),
                  let down = KeyRenderer.jpeg(tile, pressed: true) else { return nil }
            let pair = KeyBitmaps(up: up, down: down)
            next[tile] = pair
            return pair
        }
        images = next
        worker.present(DeckFrame(generation: generation, revision: revision, keys: keys))
        guard let page = screen.page else {
            status = "세션 미확인 · 화면 차단"
            return
        }
        let name = board.pages.firstIndex(of: page).map { "페이지 \($0 + 1)" } ?? "폴더"
        let mode = screen.session == .locked ? "잠금" : "일반"
        status = "MK.2 · \(mode) · \(name)"
        if zip(keys, screen.entries).contains(where: { $0.0 == nil && $0.1 != nil }) {
            status += " · 이미지 오류"
        }
    }

    private func finish() {
        observation = nil
        worker = nil
        generation = 0
        screen = DeviceScreen()
        images.removeAll()
        pressed = []
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        stopping = false
        isConnected = false
    }
}

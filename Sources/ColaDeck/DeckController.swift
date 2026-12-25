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

    // Only presentation changes on non-executable keys can reuse the input revision.
    func readOnlyChanges(_ indices: [Int]) -> Bool {
        !indices.isEmpty && indices.allSatisfy { entries.indices.contains($0) && entries[$0]?.ha?.canTogglePower == false }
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
    lazy var editor = EditorModel(store: BoardStore(url: URL.applicationSupportDirectory
        .appending(path: "ColaDeck/board.json")))
    let home = HomeAssistant()
    let discord = DiscordClient()
    let obs = OBSClient()
    private let launcher = ServiceLauncher()
    private var keys = HAKeys()
    private var holdTimer: Task<Void, Never>?
    private struct Face: Hashable {
        var tile: Tile
        var state: String? = nil
    }
    private var feedback: NeighborFeedback?
    private var feedbackTimer: Task<Void, Never>?
    private var baseFrame: DeckFrame?
    private var visibleTiles: [Face?] = []
    private var returnedToElgato = false
    private var worker: DeckWorker?
    private var screen = DeviceScreen()
    private var board = Board(first: [])
    private var observation: AnyCancellable?
    private var protection: AnyCancellable?
    private static let blockedStatus = "배치 보호 중 · 모든 키 중지"
    private var applications: NSKeyValueObservation?
    private var activity: NSObjectProtocol?
    private var generation: UInt64 = 0
    private var revision: UInt64 = 0
    private var deferredRevision = false
    private var images: [Face: KeyBitmaps] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        launcher.notice = { [weak self] message in self?.status = message }
        // Load the board before anything else can start.
        protection = editor.$diagnostic.sink { [weak self] failure in
            guard let self else { return }
            if failure != nil {
                self.blockKeys()
            } else if self.worker == nil, self.status == Self.blockedStatus {
                self.status = "배치를 불러왔습니다. MK.2를 다시 연결하세요."
            }
        }
        obs.onFeedback = { [weak self] value in
            guard let self, self.keys.folder == nil else { return }
            self.showFeedback(value)
        }
        obs.onDisplayChange = { [weak self] in self?.render(onlyIfChanged: true) }
        if UserDefaults.standard.bool(forKey: "restoreOBSOnLaunch") { obs.restore() }
        discord.onDisplayChange = { [weak self] in self?.render(onlyIfChanged: true) }
        if UserDefaults.standard.bool(forKey: "restoreDiscordOnLaunch") {
            discord.restore()
        }
        home.onDisplayChange = { [weak self] in self?.render(onlyIfChanged: true) }
        let center = NSWorkspace.shared.notificationCenter
        applications = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
            DispatchQueue.main.async { self?.checkOwnership() }
        }
        center.addObserver(self, selector: #selector(sleeping), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(waking), name: NSWorkspace.didWakeNotification, object: nil)

        let policy = StartupPolicy(defaults: .standard, session: ConsoleSession.current(),
                                   elgatoRunning: officialAppRunning)
        switch policy.usb {
        case .skip: break
        case .occupied: if editor.diagnostic == nil { status = StartupPolicy.elgatoNotice }
        case .connect: if worker == nil { toggle(editor: editor) }
        }
        if policy.restoreHA {
            Task { [weak self] in
                guard let self, self.home.generation == 0 else { return }
                await self.home.restore()
            }
        }
    }

    private var officialAppRunning: Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier?.lowercased() == "com.elgato.streamdeck"
        }
    }

    private func checkOwnership() {
        guard let worker, !stopping, officialAppRunning else { return }
        launcher.cancel()
        obs.cancelInput()
        discord.cancelInput()
        stopping = true
        returnedToElgato = true
        status = "Elgato 앱 실행 · USB 반납 중…"
        worker.stop()
    }

    @objc private func sleeping() {
        worker?.suspend(true)
        showFeedback(nil)
        keys = HAKeys()
        launcher.cancel()
        obs.sleep(true)
        discord.sleep(true)
        home.systemWillSleep()
    }
    @objc private func waking() {
        worker?.suspend(false)
        obs.sleep(false)
        discord.sleep(false)
        home.systemDidWake()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard discord.needsShutdown else { return .terminateNow }
        discord.disconnect()
        Task { @MainActor in
            let deadline = ContinuousClock.now + .seconds(5)
            while discord.active && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(30))
            }
            if discord.active || discord.warning {
                let alert = NSAlert()
                alert.messageText = "Discord 마이크 상태를 확인하지 못했습니다"
                alert.informativeText = "마이크가 열려 있을 수 있습니다. Discord에서 직접 음소거를 확인하세요."
                alert.addButton(withTitle: "종료")
                alert.runModal()
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        launcher.cancel()
        discord.disconnect()
        obs.disconnect()
        home.disconnect()
        worker?.shutdown()
        finish()
    }

    /// Releases active holds and returns USB. A reload never reconnects by itself,
    /// so no key held across the failure can reach the new board.
    private func blockKeys() {
        // Set first: cancelling input can request a feedback frame of the old board.
        if worker != nil { stopping = true }
        launcher.cancel()
        obs.cancelInput()
        discord.cancelInput()
        holdTimer?.cancel()
        keys = HAKeys()
        clearFeedback()
        baseFrame = nil
        pressed = []
        board = Board(first: [])
        screen.refresh(board)
        status = Self.blockedStatus
        worker?.stop()
    }

    func toggle(editor: EditorModel) {
        if let worker {
            launcher.cancel()
            obs.cancelInput()
            discord.cancelInput()
            stopping = true
            status = "반납 중…"
            worker.stop()
            return
        }
        guard !editor.isProtected else {
            status = editor.diagnostic == nil ? "배치 파일을 확인하세요." : Self.blockedStatus
            return
        }
        guard !officialAppRunning else {
            status = StartupPolicy.elgatoNotice
            return
        }
        status = "MK.2 연결 중…"
        isConnected = true
        board = editor.layout
        observation = editor.$layout.dropFirst().sink { [weak self] layout in
            guard let self else { return }
            self.obs.cancelInput()
            self.discord.cancelInput()
            self.keys = HAKeys()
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
            let ended = editor.diagnostic == nil ? "USB 반납 완료" : Self.blockedStatus
            status = error?.message ?? (returnedToElgato ? StartupPolicy.elgatoNotice : ended)
            returnedToElgato = false
            return
        }
        guard !stopping, editor.diagnostic == nil else { return }
        switch event {
        case .session(let state, let id):
            keys = HAKeys()
            launcher.cancel()
            obs.cancelInput()
            discord.cancelInput()
            generation = id
            screen.transition(to: state, board: board)
            render()
        case .input(let id, let version, let down, let held, let physical, let wasClear, let time):
            guard id == generation, version == revision else { return }
            pressed = held
            guard HIDReport.now - time < 0.5 else {
                keys.cancelHold()
                launcher.cancel()
                obs.cancelInput()
                discord.cancelInput()
                return
            }
            if keys.folder == nil && keys.hold == nil {
                if !discord.hasPress, !obs.hasPress, down.count == 1, physical == held, down == held, let index = down.first,
                   screen.entries.indices.contains(index), let entry = screen.entries[index],
                   launcher.consume(entry, screen: screen.session) { return }
                if !discord.hasPress {
                    obs.input(down: down, held: physical, entries: screen.entries, screen: screen.session,
                              time: time, wasClear: wasClear)
                }
                discord.input(down: down, held: held, entries: screen.entries, screen: screen.session, time: time)
            }
            if keys.folder == nil && keys.hold == nil && screen.press(down, board: board) {
                render()
                return
            }
            let originalKey = keys.hold?.key
            let action = keys.input(down: down, held: held, entries: screen.entries,
                                    locked: screen.session == .locked, generation: home.generation, now: time)
            perform(action, origin: originalKey)
            if let hold = keys.hold, !down.isEmpty {
                holdTimer?.cancel()
                holdTimer = Task { [weak self] in
                    let remaining = max(0, HAKeys.threshold - (HIDReport.now - hold.started))
                    try? await Task.sleep(for: .seconds(remaining))
                    guard !Task.isCancelled, let self, self.generation == id, self.revision == version,
                          self.pressed.contains(hold.key), !self.stopping else { return }
                    let action = self.keys.elapsed(now: HIDReport.now,
                                                   generation: self.home.generation)
                    self.perform(action, origin: hold.key)
                }
            }
        case .ended: break
        }
    }

    private func perform(_ action: HAKeys.Action, origin: Int?) {
        guard !stopping, editor.diagnostic == nil else { return }
        switch action {
        case .none: return
        case .changed:
            render()
            if let origin, keys.folder != nil {
                showFeedback(NeighborFeedback(key: origin, phase: .folderOpened))
            }
        case .power(let parent):
            home.invoke(parent.binding, visible: parent.visible, preset: nil, session: screen.session)
        case .preset(let parent, let slot):
            home.invoke(parent.binding, visible: parent.visible, preset: slot, session: screen.session)
        }
    }

    private func displayTiles() -> [Face?] {
        let locked = screen.session == .locked
        if let folder = keys.folder {
            var tiles = folder.tiles(locked: locked)
            for (slot, position) in folder.binding.presetCells.enumerated() {
                guard let item = folder.binding.presets[slot], let tile = tiles[position] else { continue }
                let text = home.label(item.entityID, server: folder.binding.serverID, preset: true)
                if !text.isEmpty { tiles[position]?.title = text + " " + tile.title }
            }
            return tiles.map { $0.map { Face(tile: $0) } }
        }
        return screen.entries.map { entry in
            guard let entry else { return nil }
            var tile = entry.tile
            if let action = entry.obs {
                let face = obs.face(tile, action: action, locked: locked)
                return Face(tile: face.0, state: face.1)
            }
            if let binding = entry.discord {
                let face = discord.face(tile, binding: binding, locked: locked)
                return Face(tile: face.0, state: face.1)
            }
            if let binding = entry.ha {
                let state = home.label(binding.entityID, server: binding.serverID)
                if binding.canTogglePower {
                    tile.colorIndex = state == "켜짐" ? 1 : state == "꺼짐" ? 0 : 3
                }
                return Face(tile: tile, state: String(state.prefix(48)))
            }
            return Face(tile: tile)
        }
    }

    private func render(onlyIfChanged: Bool = false) {
        guard worker != nil, generation != 0, !stopping, editor.diagnostic == nil else { return }
        if !onlyIfChanged { clearFeedback(); baseFrame = nil }
        let tiles = displayTiles()
        let holding = discord.hasPress || obs.hasPress || keys.hold != nil
        let flush = deferredRevision && !holding
        if onlyIfChanged && !flush && tiles == visibleTiles { return }
        // Avoid dropping a physical release while a temporary action owns the key.
        // Once released, require a fully painted frame before accepting another down.
        let samePage = onlyIfChanged && keys.folder == nil && visibleTiles.count == tiles.count
        let presentationOnly = samePage && !flush &&
            (holding || screen.readOnlyChanges(tiles.indices.filter { tiles[$0] != visibleTiles[$0] }))
        deferredRevision = presentationOnly && holding
        visibleTiles = tiles
        if !presentationOnly {
            if !onlyIfChanged { launcher.cancel(); obs.resetFrame() }
            discord.cancelInput()
            keys.cancelHold()
            holdTimer?.cancel()
            pressed = []
            revision &+= 1
        }
        var next: [Face: KeyBitmaps] = [:]
        let keys: [KeyBitmaps?] = tiles.map { tile in
            guard let tile else { return nil }
            if let cached = images[tile] ?? next[tile] {
                next[tile] = cached
                return cached
            }
            guard let up = KeyRenderer.jpeg(tile.tile, pressed: false, state: tile.state),
                  let down = KeyRenderer.jpeg(tile.tile, pressed: true, state: tile.state) else { return nil }
            let pair = KeyBitmaps(up: up, down: down)
            next[tile] = pair
            return pair
        }
        images = next
        baseFrame = DeckFrame(generation: generation, revision: revision, keys: keys)
        presentFrame()
        guard let page = screen.page else {
            status = "세션 미확인 · 화면 차단"
            return
        }
        let name = board.pages.firstIndex(of: page).map { "페이지 \($0 + 1)" } ?? "폴더"
        let mode = screen.session == .locked ? "잠금" : "일반"
        status = "MK.2 · \(mode) · \(name)"
        if self.keys.folder != nil { status += " · 프리셋" }
        if zip(keys, tiles).contains(where: { $0.0 == nil && $0.1 != nil }) {
            status += " · 이미지 오류"
        }
    }

    // Keep feedback out of render(): changing a decoration must not replace
    // the input revision, reset key gates, or cancel an in-flight service action.
    private func presentFrame() {
        guard let worker, var frame = baseFrame, !stopping,
              frame.generation == generation, frame.revision == revision, visibleTiles.count == 15 else { return }
        if let feedback {
            let visible = Set(frame.keys.indices.filter { frame.keys[$0] != nil })
            for index in feedback.positions(session: screen.session, visible: visible) {
                let face = visibleTiles[index]
                frame.feedback[index] = KeyRenderer.jpeg(face?.tile, pressed: false, state: face?.state,
                                                         feedback: feedback.phase)
            }
        }
        worker.present(frame)
    }

    private func clearFeedback() {
        feedbackTimer?.cancel()
        feedbackTimer = nil
        feedback = nil
    }

    private func showFeedback(_ value: NeighborFeedback?) {
        guard feedback != value else { return }
        clearFeedback()
        feedback = value
        presentFrame()
        guard let value, value.phase != .warning else { return }
        feedbackTimer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            guard let self, !Task.isCancelled, self.feedback == value else { return }
            self.showFeedback(nil)
        }
    }

    private func finish() {
        clearFeedback()
        baseFrame = nil
        launcher.cancel()
        obs.cancelInput()
        discord.cancelInput()
        holdTimer?.cancel()
        keys = HAKeys()
        visibleTiles = []
        deferredRevision = false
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

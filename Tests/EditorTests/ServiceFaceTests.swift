import AppKit
import Darwin
import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// Synthetic services only. No OBS, Discord, network, keychain, USB device or login session.

private struct EmptyVault: OBSCredentialStore {
    func read() async throws -> OBSLogin { throw OBSVaultError.notFound }
    func save(_ login: OBSLogin) async throws {}
    func remove() async throws {}
}

/// Answers status reads. Commands are only recorded.
@MainActor
private final class StudioWire: OBSWire {
    var recording = false
    var buffer = false
    private(set) var controls: [OBSRequest] = []
    private var closed = false
    private var queued: [OBSMessage] = []
    private var reader: CheckedContinuation<OBSMessage, any Error>?

    func open(port: UInt16, password: String) async throws {}

    func send(_ request: OBSRequest, id: String) async throws {
        guard !closed else { throw OBSFailure.offline }
        let data: OBSData
        switch request {
        case .version: data = .available(Set(OBSRequest.allCases.map(\.rawValue)))
        case .bufferStatus: data = .buffer(buffer)
        case .recordStatus: data = .recording(active: recording, paused: false)
        default:
            controls.append(request)
            // Refused, so that the key has a result to warn about.
            return emit(.response(id: id, request: request, code: 600, data: .none))
        }
        emit(.response(id: id, request: request, code: 100, data: data))
    }

    func receive() async throws -> OBSMessage {
        guard !closed else { throw OBSFailure.offline }
        if !queued.isEmpty { return queued.removeFirst() }
        return try await withCheckedThrowingContinuation { reader = $0 }
    }

    func emit(_ message: OBSMessage) {
        guard let waiting = reader else { return queued.append(message) }
        reader = nil
        waiting.resume(returning: message)
    }

    func close() {
        closed = true
        reader?.resume(throwing: OBSFailure.offline)
        reader = nil
    }
}

/// A home with one light. Nothing is sent anywhere.
@MainActor
private final class HomeWire: HASocket {
    private var callback: (@MainActor @Sendable (HAIncoming?) -> Void)?

    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) { self.callback = callback }
    func send(_ text: String) {}
    func cancel() {}

    /// Nil loses the connection.
    func emit(_ message: HAIncoming?) { callback?(message) }

    func light(_ state: String, at time: TimeInterval) -> HAEntity {
        HAEntity(id: "light.a", name: "Test", state: state, updated: Date(timeIntervalSince1970: 1_700_000_000 + time))
    }
}

/// Discord stays disconnected here. `VoicePeer` covers its live states.
@MainActor
private final class Studio {
    let wire = StudioWire()
    let homeWire = HomeWire()
    private(set) lazy var home = HomeAssistant(makeSocket: { _ in self.homeWire }, console: { .unlocked },
                                               now: { 1_000 }, automaticTimer: false)
    let discord = DiscordClient(session: { .unlocked }, open: { throw DiscordSocketError.closed },
                                load: { throw DiscordAuthError.storage })
    private(set) lazy var obs = OBSClient(wireFactory: { self.wire }, vault: EmptyVault(),
                                          session: { .unlocked }, retryDelay: .seconds(60))

    func connect() async throws {
        obs.connect(port: 4455, password: "mock", remember: false)
        try await waitUntil { self.obs.ready && self.obs.state.recording != nil && self.obs.state.buffer != nil }
    }

    /// Returns the server for bindings to the light.
    func connectHome() throws -> UUID {
        let credentials = try HACredentials(address: "https://home.invalid", token: "synthetic")
        home.connect(credentials)
        for message in [HAIncoming.challenge, .authorized, .result(1, true), .snapshot(2, [homeWire.light("on", at: 0)])] {
            homeWire.emit(message)
        }
        try #require(home.ready)
        return credentials.id
    }

    func record(_ active: Bool, paused: Bool = false) async throws {
        let expected: OBSRecording = !active ? .idle : paused ? .paused : .recording
        wire.recording = active
        wire.emit(.recording(active: active, paused: paused))
        try await waitUntil { self.obs.state.recording == expected }
    }

    func preview(_ entry: Entry, locked: Bool = false) -> (tile: Tile, state: String?) {
        DeviceFace.preview(entry, locked: locked, discord: discord, obs: obs)
    }

    func faces(_ screen: DeviceScreen, _ board: Board) -> [DeviceFace?] {
        screen.entries.enumerated().map { index, entry in
            entry.map {
                DeviceFace($0, at: index, screen: screen, board: board, home: home,
                           services: ServiceReader(discord: discord, obs: obs))
            }
        }
    }
}

/// Answers voice commands over a socketpair.
@MainActor
private final class VoicePeer {
    var mode = DiscordVoice.ptt
    var mute = true
    private(set) var controls: [String] = []
    private var peer: DiscordSocket?
    private var loop: Task<Void, Never>?
    private var settings: [String: Any] { ["mute": mute, "deaf": false, "mode": ["type": mode]] }

    init() {
        loop = Task { [weak self] in
            while !Task.isCancelled {
                self?.poll()
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
    }

    func client() -> DiscordClient {
        DiscordClient(session: { .unlocked }, open: { try self.open() }, load: {
            DiscordGrant(appID: "12345678901234567", access: "synthetic", refresh: nil,
                         expires: Date().addingTimeInterval(3600))
        })
    }

    func stop() {
        loop?.cancel()
        peer?.close()
        peer = nil
    }

    func announce() throws { try send(["cmd": "DISPATCH", "evt": "VOICE_SETTINGS_UPDATE", "data": settings]) }

    private func open() throws -> DiscordRPC {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw DiscordSocketError.closed }
        peer?.close()
        peer = try DiscordSocket(testingFD: fds[1])
        return DiscordRPC(socket: try DiscordSocket(testingFD: fds[0]))
    }

    private func send(_ body: [String: Any]) throws {
        try peer?.send(1, JSONSerialization.data(withJSONObject: body), timeout: 0)
    }

    private func poll() {
        do {
            while let (op, body) = try peer?.receive(timeout: 0) { try handle(op, body) }
        } catch {
            peer?.close()
            peer = nil
        }
    }

    private func handle(_ op: UInt32, _ body: Data) throws {
        if op == 0 { return try send(["cmd": "DISPATCH", "evt": "READY", "data": [String: Any]()]) }
        let parsed = try JSONSerialization.jsonObject(with: body)
        let object = try #require(parsed as? [String: Any])
        let command = try #require(object["cmd"] as? String)
        let nonce = try #require(object["nonce"] as? String)
        let args = object["args"] as? [String: Any] ?? [:]
        var data: Any = [String: Any]()
        switch command {
        case "AUTHENTICATE": data = ["scopes": DiscordRPC.scopes, "user": ["id": "1"]] as [String: Any]
        case "PUSH_TO_TALK":
            controls.append("ptt:\(args["active"] as? Bool ?? false)")
            data = NSNull()
        case "SET_VOICE_SETTINGS":
            if let value = args["mute"] as? Bool {
                controls.append("mute:\(value)")
                mute = value
            }
            data = settings
        case "GET_VOICE_SETTINGS": data = settings
        default: break
        }
        try send(["cmd": command, "nonce": nonce, "data": data])
    }
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition() {
        try #require(ContinuousClock.now < deadline)
        try await Task.sleep(for: .milliseconds(3))
    }
}

private let tile = Tile(title: "내 키", symbol: "star", colorIndex: 5)
private let alarm = "exclamationmark.triangle.fill"

private func key(_ service: ServiceDisplay?, _ action: KeyAction? = nil, long: KeyAction? = nil,
                 visible: Bool = true, locked: Bool? = nil) -> Entry {
    var entry = Entry(tile: tile, visible: visible)
    entry.action = action
    entry.longAction = long
    entry.serviceDisplay = service
    entry.serviceLocked = locked
    return entry
}

private func discord(_ action: DiscordAction, locked: Bool = false) -> KeyAction {
    .discord(DiscordBinding(action, muteWhileLocked: locked))
}

private func voice(mute: Bool = false, deaf: Bool = false, mode: String = DiscordVoice.activity) throws -> DiscordVoice {
    try #require(DiscordVoice(["mute": mute, "deaf": deaf, "mode": ["type": mode]]))
}

private func makeBoard(_ entries: Entry...) throws -> Board { try makeBoard(entries) }

/// One page that is switched on for the lock screen, which takes at least one visible key.
private func makeBoard(_ entries: [Entry]) throws -> Board {
    var board = Board(first: [])
    for (index, entry) in entries.enumerated() { try board.set(entry, at: index, on: board.normalStart) }
    try board.setPageLocked(board.normalStart, enabled: true)
    return board
}

private func makeScreen(_ session: ConsoleSession, _ board: Board) -> DeviceScreen {
    var screen = DeviceScreen()
    screen.transition(to: session, board: board)
    return screen
}

private func plan(_ old: [DeviceFace?], _ new: [DeviceFace?], _ screen: DeviceScreen, holding: Bool = false) -> RepaintPlan {
    RepaintPlan(from: old, to: new, onlyIfChanged: true, holding: holding, deferred: false, screen: screen)
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ServiceFaceTests {
    // MARK: States

    @Test func everyStateHasItsOwnIconAndColor() throws {
        let microphone = [
            ServiceFace.discord(try voice(mute: true, mode: DiscordVoice.ptt), warning: false, talking: false, deafen: false),
            .discord(try voice(mode: DiscordVoice.ptt), warning: false, talking: false, deafen: false),
            .discord(try voice(mode: DiscordVoice.ptt), warning: false, talking: true, deafen: false),
        ]
        #expect(microphone.map(\.status) == ["음소거", "PTT 대기", "PTT 누름"])
        let hearing = [true, false].compactMap { deaf in
            (try? voice(deaf: deaf)).map { ServiceFace.discord($0, warning: false, talking: false, deafen: true) }
        }
        #expect(hearing.map(\.status) == ["차단", "듣기"])
        let recording = [OBSRecording.idle, .paused, .recording].map { ServiceFace.recording($0) }
        #expect(recording.map(\.status) == ["대기", "일시정지", "녹화 중"])
        let replay = [false, true].map { ServiceFace.replay($0) }

        for group in [microphone, hearing, recording, replay] {
            #expect(Set(group.compactMap(\.look.symbol)).count == group.count)
            #expect(Set(group.compactMap(\.look.colorIndex)).count == group.count)
            #expect(group.allSatisfy { $0.priority == .ordinary })
        }
        let others = [ServiceFace.recording(nil), .discord(nil, warning: false, talking: false, deafen: false)]
        for face in microphone + hearing + recording + replay + others {
            let name = try #require(face.look.symbol)
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(name)")
        }
    }

    @Test func missingStatesNeverLookLive() throws {
        let open = try voice()
        let live = Set(["mic", "mic.fill", "headphones", "record.circle.fill", "arrow.counterclockwise.circle.fill"])
        for deafen in [false, true] {
            let lost = ServiceFace.discord(nil, warning: false, talking: true, deafen: deafen)
            #expect(lost.priority == .offline && lost.look == .warning)
            // The last known voice settings do not count once they are in doubt.
            for known in [open, nil] {
                let unknown = ServiceFace.discord(known, warning: true, talking: false, deafen: deafen)
                #expect(unknown.priority == .microphone && unknown.look == .warning && unknown.status == "마이크 미확인")
            }
        }
        for face in [ServiceFace.recording(nil), .replay(nil)] {
            #expect(face.priority == .progress && !live.contains(face.look.symbol ?? ""))
        }
        let unusable = ServiceFace.discord(try voice(deaf: true), warning: false, talking: false, deafen: false, temporary: true)
        #expect(unusable.priority == .blocked && unusable.status == "사용 불가")
    }

    // MARK: Composition

    @Test func warningsOfTheControlOutrankOnlyTheText() throws {
        let shown = ServiceSource(display: .microphone, face: .discord(try voice(), warning: false, talking: false, deafen: false))
        let idle = ServiceFace.recording(.idle)
        func draw(_ face: ServiceFace, _ display: ServiceDisplay = .recording, captioned: Bool) -> (tile: Tile, state: String?) {
            ServiceFace.draw(on: tile, captioned: captioned, shown: shown, controls: [ServiceSource(display: display, face: face)])
        }
        for captioned in [true, false] {
            let ordinary = draw(idle, captioned: captioned)
            #expect(ordinary.tile.title == tile.title && ordinary.state == (captioned ? "마이크 켜짐" : nil))
            for priority in [StatusPriority.progress, .offline, .failed] {
                let warned = draw(idle.replacing("거부됨", priority: priority), captioned: captioned)
                #expect(warned.tile.symbol == "mic.fill" && warned.tile.colorIndex == 1)
                #expect(warned.tile.title == "녹화" && warned.state == "거부됨")
            }
            var hold = idle.replacing("떼면 종료", priority: .hold)
            hold.instruction = "유지 시 취소"
            let held = draw(hold, captioned: captioned)
            #expect(held.tile.title == "유지 시 취소" && held.state == "떼면 종료" && held.tile.symbol == "mic.fill")
        }
    }

    @Test func unknownMicrophoneIsNeverCovered() throws {
        let unknown = ServiceFace.discord(try voice(), warning: true, talking: false, deafen: false)
        let refused = ServiceFace.replay(true).replacing("미지원", priority: .failed)
        let shown = ServiceSource(display: .microphone, face: unknown)
        let own = ServiceFace.draw(on: tile, captioned: false, shown: shown,
                                   controls: [ServiceSource(display: .replay, face: refused)])
        #expect(own.state == "마이크 미확인" && own.tile.symbol == alarm)

        // As the control, it also covers a healthy display and a refused request of the other action.
        let controls = [ServiceSource(display: .replay, face: refused), ServiceSource(display: .microphone, face: unknown)]
        for shown in [nil, ServiceSource(display: .recording, face: .recording(.recording))] {
            #expect(ServiceFace.draw(on: tile, captioned: false, shown: shown, controls: controls).state == "마이크 미확인")
        }
        // Both features of one service report the same loss, so the title stays.
        let shared = ServiceFace.draw(on: tile, captioned: true, shown: ServiceSource(display: .deafen, face: unknown),
                                      controls: [shown])
        #expect(shared.tile.title == tile.title && shared.state == "마이크 미확인")
    }

    @Test func hiddenCaptionsLeaveTheStateToTheIcon() throws {
        let muted = ServiceFace.discord(try voice(mute: true), warning: false, talking: false, deafen: false)
        #expect(muted.automatic(on: tile).state == "음소거")
        #expect(muted.automatic(on: tile, captioned: false).state == nil)
        #expect(muted.automatic(on: tile, captioned: false).tile.symbol == "mic.slash.fill")

        // An automatic OBS key keeps its icon as before, unless nothing else tells the state.
        let recording = ServiceFace.recording(.recording)
        #expect(recording.automatic(on: tile).tile == Tile(title: tile.title, symbol: tile.symbol, colorIndex: 4))
        #expect(recording.automatic(on: tile, captioned: false).tile.symbol == "record.circle.fill")
        #expect(recording.automatic(on: tile, captioned: false, hasValue: true).tile.symbol == tile.symbol)

        // The state below a badge is ordinary text, the badge is not.
        let badge = recording.replacing("거부됨", priority: .failed, withHeading: true)
        #expect(badge.automatic(on: tile).tile.title == "녹화 중")
        let quiet = badge.automatic(on: tile, captioned: false)
        #expect(quiet.tile.title == tile.title && quiet.state == "거부됨")
    }

    @Test func subtitleOrChoiceHidesTheOrdinaryStatus() {
        var entry = key(.microphone)
        #expect(entry.captionsStatus)
        entry.showStatus = false
        #expect(!entry.captionsStatus)
        for (subtitle, shows) in [("둘째 줄", false), ("", true), ("  ", true)] {
            entry.showStatus = true
            entry.tile.subtitle = subtitle
            #expect(entry.captionsStatus == shows)
        }
    }

    // MARK: OBS

    @Test func anyKeyFollowsTheChosenOutput() async throws {
        let studio = Studio()
        defer { studio.obs.disconnect() }
        let keys = [key(.recording), key(.recording, .local(.media(.playPause))), key(.recording, nil, long: .nextPage)]
        for entry in keys {
            let lost = studio.preview(entry)
            #expect(lost.state == "미연결" && lost.tile.symbol == alarm)
        }
        try await studio.connect()
        for (active, paused, symbol, state) in [(true, false, "record.circle.fill", "녹화 중"),
                                                (true, true, "pause.circle.fill", "일시정지"),
                                                (false, false, "record.circle", "대기")] {
            try await studio.record(active, paused: paused)
            for entry in keys {
                var quiet = entry
                quiet.showStatus = false
                var second = entry
                second.tile.subtitle = "둘째 줄"
                #expect(studio.preview(entry).tile.symbol == symbol && studio.preview(entry).state == state)
                #expect(studio.preview(entry).tile.title == tile.title)
                #expect(studio.preview(quiet).tile.symbol == symbol && studio.preview(quiet).state == nil)
                #expect(studio.preview(second).state == nil && studio.preview(second).tile.subtitle == "둘째 줄")
            }
        }
        studio.wire.emit(.buffer(true))
        try await waitUntil { studio.obs.state.buffer == true }
        #expect(studio.preview(key(.replay)).tile.symbol == "arrow.counterclockwise.circle.fill")
        studio.wire.emit(.recordTransition)
        try await waitUntil { studio.obs.state.recording == nil }
        #expect(studio.preview(key(.recording)).state == "확인 중")
        #expect(studio.wire.controls.isEmpty)
    }

    @Test func fixedIconStaysUntilTheActionNeedsAttention() async throws {
        let studio = Studio()
        defer { studio.obs.disconnect() }
        let fixed = key(.fixed, .obs(.record))
        #expect(studio.preview(fixed).tile == tile && studio.preview(fixed).state == "미연결")
        #expect(studio.preview(key(.fixed)).state == nil)
        try await studio.connect()
        for active in [true, false] {
            try await studio.record(active)
            #expect(studio.preview(fixed).tile == tile && studio.preview(fixed).state == nil)
        }
        // A key without a choice keeps the state of its action.
        #expect(studio.preview(key(nil, .obs(.record))).state == "대기")
        #expect(studio.preview(key(nil, .obs(.record))).tile == tile)
        #expect(studio.preview(key(nil, .obs(.launch))).state == nil)
    }

    @Test func stopHintBelongsToTheControl() async throws {
        let studio = Studio()
        defer { studio.obs.disconnect() }
        studio.wire.recording = true
        try await studio.connect()
        var pressed = key(.replay, .obs(.record))
        pressed.showStatus = false
        let start = HIDReport.now
        studio.obs.input(down: [0], held: [0], entries: [pressed], screen: .unlocked, time: start)
        #expect(studio.obs.hasPress && studio.preview(pressed).state == nil)
        studio.obs.input(down: [], held: [0], entries: [pressed], screen: .unlocked, time: start + 1.5)

        let armed = studio.preview(pressed)
        #expect(armed.state == "떼면 종료" && armed.tile.title == "유지 시 취소")
        #expect(armed.tile.symbol == "arrow.counterclockwise.circle")
        let fixed = studio.preview(key(.fixed, .obs(.record)))
        #expect(fixed.state == "떼면 종료" && fixed.tile.symbol == tile.symbol)
        // A key that only shows the recording was not pressed.
        #expect(studio.preview(key(.recording)).state == "녹화 중")
        // Drawing changed neither the press nor OBS.
        #expect(studio.obs.hasPress && studio.wire.controls.isEmpty)
        studio.obs.cancelInput()
    }

    @Test func refusedRequestShowsOnAnotherDisplay() async throws {
        let studio = Studio()
        defer { studio.obs.disconnect() }
        try await studio.connect()
        var entry = key(.replay, .obs(.record))
        entry.tile.subtitle = "둘째 줄"
        let start = HIDReport.now
        studio.obs.input(down: [0], held: [0], entries: [entry], screen: .unlocked, time: start)
        studio.obs.input(down: [], held: [], entries: [entry], screen: .unlocked, time: start + 0.1)
        #expect(studio.preview(entry).state == "확인 중" && studio.preview(entry).tile.title == "녹화")
        try await waitUntil { !studio.obs.state.recordBusy }
        #expect(studio.wire.controls == [.startRecord])
        let refused = studio.preview(entry)
        #expect(refused.state == "거부됨" && refused.tile.title == "녹화")
        #expect(refused.tile.symbol == "arrow.counterclockwise.circle")
    }

    // MARK: Discord

    @Test func microphoneFollowsDiscordWithoutCommands() async throws {
        let peer = VoicePeer(), client = peer.client()
        let obs = OBSClient(vault: EmptyVault(), session: { .unlocked })
        defer { client.disconnect(); peer.stop() }
        func preview(_ entry: Entry) -> (tile: Tile, state: String?) {
            DeviceFace.preview(entry, locked: false, discord: client, obs: obs)
        }
        let readOnly = key(.microphone), talk = key(.deafen, discord(.talk))
        #expect(preview(readOnly).state == "연결 안 됨" && preview(readOnly).tile.symbol == alarm)
        client.restore()
        try await waitUntil { client.ready }
        #expect(preview(readOnly).state == "음소거" && preview(readOnly).tile.symbol == "mic.slash.fill")
        peer.mute = false
        try peer.announce()
        try await waitUntil { client.voice?.mute == false }
        #expect(preview(readOnly).state == "PTT 대기" && preview(readOnly).tile.symbol == "mic")
        #expect(preview(talk).state == "듣기" && preview(talk).tile.symbol == "headphones")
        #expect(peer.controls.isEmpty)

        // Reading the state while a key is held leaves the hold and its release alone.
        client.input(down: [0], held: [0], entries: [talk], screen: .unlocked, time: HIDReport.now)
        try await waitUntil { preview(readOnly).state == "PTT 누름" }
        #expect(client.hasPress && preview(readOnly).tile.symbol == "mic.fill")
        client.input(down: [], held: [], entries: [talk], screen: .unlocked, time: HIDReport.now)
        try await waitUntil { !client.hasPress && client.voice?.mute == true }
        #expect(preview(readOnly).state == "음소거")
        #expect(peer.controls == ["ptt:true", "ptt:false", "mute:true"])
    }

    // MARK: Lock

    @Test func lockedStateNeedsItsOwnPermission() async throws {
        let studio = Studio()
        defer { studio.obs.disconnect() }
        studio.wire.recording = true
        try await studio.connect()
        #expect(studio.preview(key(.recording, locked: true), locked: true).state == "녹화 중")
        // Neither visibility, the choice nor a permission without a choice is enough.
        for entry in [key(.recording), key(.recording, locked: false), key(.recording, visible: false, locked: true),
                      key(.recording, .obs(.record)), key(nil, .obs(.record), locked: true),
                      key(.fixed, .obs(.record), locked: true)] {
            let hidden = studio.preview(entry, locked: true)
            #expect(hidden.tile == tile && hidden.state == nil)
        }
        // Showing one state does not reveal another one that the key controls.
        let shown = studio.preview(key(.replay, .obs(.record), locked: true), locked: true)
        #expect(shown.state == "꺼짐" && shown.tile.title == tile.title)
    }

    @Test func lockedDiscordKeysKeepTheirRestrictions() {
        let studio = Studio()
        for service in [nil, ServiceDisplay.fixed, .microphone] {
            let blocked = studio.preview(key(service, discord(.mute)), locked: true)
            #expect(blocked.tile == tile && blocked.state == "잠금")
        }
        // Permission to mute covers its own failures, but never the state that was chosen.
        let permitted = studio.preview(key(.microphone, discord(.mute, locked: true)), locked: true)
        #expect(permitted.tile == tile && permitted.state == "연결 안 됨")
        // Permission to show covers no control.
        let entry = key(.microphone, discord(.deafen), locked: true)
        #expect(studio.preview(entry, locked: true).tile.symbol == alarm)
        #expect(entry.discord?.permits(locked: true, visible: true) == false)
    }

    @Test func hiddenChangesLeaveNoTraceWhileLocked() async throws {
        let studio = Studio()
        defer { studio.obs.disconnect() }
        try await studio.connect()
        let board = try makeBoard(key(.recording, .obs(.record)), key(.recording, locked: true))
        let screen = makeScreen(.locked, board)
        #expect(screen.service(at: 0, board: board) == nil && screen.service(at: 1, board: board) == .recording)
        let before = studio.faces(screen, board)
        try await studio.record(true)
        let after = studio.faces(screen, board)
        #expect(before[0] == after[0] && after[0]?.tile == tile && after[0]?.state == nil)
        #expect(before[1]?.state == "대기" && after[1]?.state == "녹화 중")
        let unknown = makeScreen(.unknown, board)
        #expect(unknown.service(at: 1, board: board) == nil)
        #expect(studio.faces(unknown, board).allSatisfy { $0 == nil })

        // The permission of a key is not enough on a page that is off for the lock screen.
        var closed = board
        try closed.setPageLocked(board.normalStart, enabled: false)
        let blank = makeScreen(.locked, closed)
        #expect(blank.service(at: 1, board: closed) == nil)
        #expect(studio.faces(blank, closed).allSatisfy { $0 == nil })
    }

    @Test func longHomeActionNeedsPermissionToWarnWhileLocked() async throws {
        let studio = Studio()
        defer { studio.obs.disconnect() }
        try await studio.connect()
        let server = try studio.connectHome()
        // Permission to control is the opposite of permission to tell, so that neither stands in for the other.
        func light(told: Bool) -> KeyAction {
            .ha(HABinding(serverID: server, entityID: "light.a", controlLocked: !told))
        }
        func keys(told: Bool) -> [Entry] {
            let long = light(told: told)
            return [key(.fixed, .nextPage, long: long), key(.recording, .nextPage, long: long),
                    key(.recording, .nextPage, long: long, locked: true)].map { entry in
                var entry = entry
                entry.longHomeStatusLocked = told
                return entry
            }
        }
        func tap(told: Bool) -> Entry {
            var entry = key(.fixed, light(told: told))
            entry.homeStatusLocked = told
            return entry
        }
        let entries = keys(told: false) + keys(told: true) + [tap(told: true), tap(told: false)]
        let board = try makeBoard(entries)
        let locked = makeScreen(.locked, board), unlocked = makeScreen(.unlocked, board)

        let before = studio.faces(locked, board)
        #expect(before.prefix(3).map { $0?.state } == [nil, nil, "대기"])
        // First the light alone is lost, then the whole connection.
        let losses: [(HAIncoming?, String)] = [
            (.changed(1, "light.a", studio.homeWire.light("unavailable", at: 1)), "불명"), (nil, "미연결"),
        ]
        for (message, warning) in losses {
            studio.homeWire.emit(message)
            let after = studio.faces(locked, board)
            // Equal faces, including the part that is never drawn, so nothing is repainted either.
            #expect(Array(after.prefix(3)) == Array(before.prefix(3)))
            #expect(after[7] == before[7] && after[7]?.state == nil)
            #expect(plan(Array(before.prefix(3)), Array(after.prefix(3)), locked).valuesOnly)
            // Permitted long and tap actions still warn.
            for index in 3..<7 { #expect(after[index]?.state == warning, "Key \(index)") }
            let open = studio.faces(unlocked, board)
            for index in 0..<8 { #expect(open[index]?.state == warning, "Key \(index)") }
        }
    }

    // MARK: Device

    @Test func shownStatesKeepTheInputRevision() async throws {
        let studio = Studio()
        defer { studio.obs.disconnect() }
        try await studio.connect()
        let board = try makeBoard(key(.recording), key(.recording, .local(.media(.playPause)), long: .nextPage),
                                  key(.recording, .obs(.buffer)))
        let screen = makeScreen(.unlocked, board)
        let idle = studio.faces(screen, board)
        try await studio.record(true)
        let recording = studio.faces(screen, board)
        for index in 0..<3 { #expect(recording[index]?.state == "녹화 중") }
        for holding in [false, true] {
            let change = plan(idle, recording, screen, holding: holding)
            #expect(change.keepsInput && change.displayOnly && !change.isDeferred)
            // Unlike a sensor value, it is drawn at once.
            #expect(!change.valuesOnly)
        }

        // What a press would do has changed, although the key shows something else.
        studio.wire.emit(.buffer(true))
        try await waitUntil { studio.obs.state.buffer == true }
        let buffered = studio.faces(screen, board)
        #expect(buffered[2]?.tile == recording[2]?.tile && buffered[2]?.state == recording[2]?.state)
        #expect(!plan(recording, buffered, screen).keepsInput)
        let held = plan(recording, buffered, screen, holding: true)
        #expect(held.keepsInput && held.isDeferred)
    }

    @Test func deviceMatchesThePreview() async throws {
        let studio = Studio()
        defer { studio.obs.disconnect() }
        try await studio.connect()
        try await studio.record(true)
        var quiet = key(nil, .obs(.record))
        quiet.showStatus = false
        let entries = [key(nil, .obs(.record)), key(.fixed, .obs(.record)), key(.microphone, .obs(.record)),
                       key(.recording, discord(.mute, locked: true)), key(nil, nil, long: discord(.mute)), quiet,
                       key(.recording, locked: true)]
        let board = try makeBoard(entries)
        for session in [ConsoleSession.unlocked, .locked] {
            let faces = studio.faces(makeScreen(session, board), board)
            for (index, entry) in entries.enumerated() {
                let preview = studio.preview(entry, locked: session == .locked)
                #expect(faces[index]?.tile == preview.tile && faces[index]?.state == preview.state, "Key \(index)")
            }
        }
    }

    @Test func homeKeyKeepsItsWarningNextToAService() async throws {
        let studio = Studio()
        defer { studio.obs.disconnect() }
        try await studio.connect()
        let device = KeyAction.ha(HABinding(serverID: UUID(), entityID: "switch.fan"))
        let board = try makeBoard(key(.recording, device), key(.fixed, device))
        let faces = studio.faces(makeScreen(.unlocked, board), board)
        #expect(faces[0]?.tile.symbol == "record.circle" && faces[0]?.tile.title == "가전")
        #expect(faces[0]?.state == "미연결")
        #expect(faces[1]?.tile == tile && faces[1]?.state == "미연결")
    }
}

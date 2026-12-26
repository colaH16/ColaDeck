import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-049: the color of a press covers its key and all neighbors, so while locked it must not tell what the
// key itself may not. Synthetic home only: nothing reaches a network, keychain or device.

@MainActor private final class RecordingSocket: HASocket {
    private var sent: [String] = []
    private var callback: (@MainActor @Sendable (HAIncoming?) -> Void)?
    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) { self.callback = callback }
    func send(_ text: String) { sent.append(text) }
    func cancel() {}
    func emit(_ message: HAIncoming?) { callback?(message) }
    var serviceCalls: Int { sent.filter { $0.contains("call_service") }.count }
}

enum HomeGesture: CaseIterable, Sendable { case tap, long, preset }

enum HomeCondition: CaseIterable, Sendable {
    case accepted, unavailable
    /// Lost before or after the key-down.
    case offline, lost
}

@MainActor private final class Rig {
    static let started: TimeInterval = 100
    let socket: RecordingSocket
    let home: HomeAssistant
    let feedback = FeedbackLifecycle(clock: { Rig.started }, pause: { _ in throw CancellationError() })
    let gesture: HomeGesture
    var board: Board
    var screen: DeviceScreen
    /// The page or folder that holds the key.
    let page: UUID
    let index: Int

    /// Control is always permitted. `status` is the separate permission to tell the state.
    init(_ gesture: HomeGesture, session: ConsoleSession, status: Bool, hidesValue: Bool = false) throws {
        self.gesture = gesture
        let socket = RecordingSocket()
        self.socket = socket
        let home = HomeAssistant(makeSocket: { _ in socket }, console: { session }, now: { 1_000 }, automaticTimer: false)
        self.home = home
        let credentials = try HACredentials(address: "https://home.invalid", token: "synthetic")
        home.connect(credentials)
        socket.emit(.challenge)
        socket.emit(.authorized)
        socket.emit(.result(1, true))
        socket.emit(.snapshot(2, [Rig.entity("light.room", "off"), Rig.entity("climate.room", "off"),
                                  Rig.entity("scene.cool", "unknown")]))

        var entry = Entry(tile: Tile(title: "방", symbol: "star", colorIndex: 1), visible: true)
        var board = Board(first: []), screen = DeviceScreen()
        let root = board.normalStart
        // Of the devices that can be controlled, only a climate also has a value to show.
        let device = HABinding(serverID: credentials.id, entityID: hidesValue ? "climate.room" : "light.room",
                               controlLocked: true)
        if hidesValue {
            entry.display = KeyDisplay(kind: .temperature, serverID: credentials.id, entityID: "climate.room",
                                       attribute: "current_temperature", showLocked: false)
        }
        switch gesture {
        case .tap:
            (page, index) = (root, 7)
            entry.action = .ha(device)
            entry.homeStatusLocked = status
            entry.longHomeStatusLocked = !status
            try board.set(entry, at: 7, on: root)
        case .long:
            (page, index) = (root, 7)
            entry.longAction = .ha(device)
            entry.homeStatusLocked = !status
            entry.longHomeStatusLocked = status
            try board.set(entry, at: 7, on: root)
        case .preset:
            var climate = HABinding(serverID: credentials.id, entityID: "climate.room", controlLocked: true)
            climate.presets[0] = HAPreset(entityID: "scene.cool", title: "냉방", visible: true, controlLocked: true)
            try board.setClimateKey(entry, binding: climate, at: 0, on: root)
            let folder = try #require(board.folderIDs.first)
            var preset = try #require(board.slots(folder)[1])
            preset.homeStatusLocked = status
            try board.set(preset, at: 1, on: folder)
            (page, index) = (folder, 1)
        }
        try board.setPageLocked(root, enabled: true)
        screen.transition(to: session, board: board)
        if gesture == .preset {
            let opened = screen.open(0, longPress: true, board: board)
            try #require(opened)
        }
        self.board = board
        self.screen = screen
    }

    static func entity(_ id: String, _ state: String, at time: TimeInterval = 0) -> HAEntity {
        HAEntity(id: id, name: "Test", state: state, updated: Date(timeIntervalSince1970: 1_700_000_000 + time))
    }

    func followHome() { feedback.follow(.home, connection: home.generation) }

    func loseHome() {
        socket.emit(nil)
        followHome()
    }

    /// A key-down as the controller records it.
    func pressKey() throws -> HAKeys.Press {
        followHome()
        feedback.press([index], at: Self.started)
        let entry = try #require(screen.entries[index])
        return HAKeys.Press(key: index, entry: entry, started: Self.started, timing: .common,
                            generation: home.generation, outputs: OBSKeys.Targets())
    }

    func run(_ press: HAKeys.Press) {
        screen.runHome(press, longPress: gesture == .long, board: board, home: home, feedback: feedback)
    }

    /// Presses and runs the key under `condition`, and returns what is visible on it and its neighbors.
    func appearance(under condition: HomeCondition) throws -> [PressFeedback.Press] {
        switch condition {
        case .unavailable:
            let id = gesture == .preset ? "scene.cool" : "light.room"
            socket.emit(.changed(1, id, Self.entity(id, "unavailable", at: 1)))
        case .offline: loseHome()
        case .accepted, .lost: break
        }
        let press = try pressKey()
        if condition == .lost { loseHome() }
        run(press)
        return feedback.state.appearance
    }

    func warn(_ press: HAKeys.Press) {
        feedback.mark(.warning, key: press.key, started: press.started,
                      service: screen.warningService(for: press, board: board))
    }

    var phase: NeighborFeedback.Phase? { feedback.state.presses.first?.phase }
}

@MainActor
struct LockedFeedbackTests {
    // MARK: Requests

    @Test(arguments: HomeGesture.allCases, HomeCondition.allCases)
    func privateRequestLooksLikeAnyPress(_ gesture: HomeGesture, _ condition: HomeCondition) throws {
        let rig = try Rig(gesture, session: .locked, status: false)
        let shown = try rig.appearance(under: condition)
        #expect(shown == [PressFeedback.Press(key: rig.index, started: Rig.started)])
        // The device is still controlled.
        #expect(rig.socket.serviceCalls == (condition == .accepted ? 1 : 0))
    }

    @Test(arguments: HomeGesture.allCases, HomeCondition.allCases)
    func permittedOrUnlockedRequestStillShows(_ gesture: HomeGesture, _ condition: HomeCondition) throws {
        for (session, status) in [(.locked, true), (.unlocked, true), (.unlocked, false)] as [(ConsoleSession, Bool)] {
            let rig = try Rig(gesture, session: session, status: status)
            let shown = try rig.appearance(under: condition)
            #expect(shown.map(\.phase) == [condition == .accepted ? .stopRequested : .pressed])
            #expect(rig.socket.serviceCalls == (condition == .accepted ? 1 : 0))
        }
    }

    @Test func repeatedPrivateRequestLooksTheSame() throws {
        let rig = try Rig(.tap, session: .locked, status: false)
        let first = try rig.appearance(under: .accepted)
        // Refused, because the first request is still in progress.
        #expect(try rig.appearance(under: .accepted) == first)
        #expect(rig.socket.serviceCalls == 1)
    }

    @Test func hiddenValueOfTheSameDeviceHidesTheRequest() throws {
        let cases: [(ConsoleSession, NeighborFeedback.Phase)] = [(.locked, .pressed), (.unlocked, .stopRequested)]
        for (session, phase) in cases {
            let rig = try Rig(.tap, session: session, status: true, hidesValue: true)
            #expect(try rig.appearance(under: .accepted).map(\.phase) == [phase])
            #expect(rig.socket.serviceCalls == 1)
        }
    }

    @Test(arguments: [HomeGesture.tap, .long])
    func withdrawnPermissionCountsBeforeTheScreenRefreshes(_ gesture: HomeGesture) throws {
        let rig = try Rig(gesture, session: .locked, status: true)
        let press = try rig.pressKey()
        var entry = press.entry
        entry.homeStatusLocked = false
        entry.longHomeStatusLocked = false
        try rig.board.set(entry, at: rig.index, on: rig.page)
        #expect(rig.screen.warningService(for: press, board: rig.board) == nil)
        rig.run(press)
        #expect(rig.phase == .pressed && rig.socket.serviceCalls == 1)
    }

    // MARK: Warning before a long action

    @Test func privateWarningIgnoresTheConnection() throws {
        for losesFirst in [true, false] {
            let rig = try Rig(.long, session: .locked, status: false)
            let press = try rig.pressKey()
            if losesFirst { rig.loseHome() }
            rig.warn(press)
            #expect(rig.phase == .warning)
            if !losesFirst { rig.loseHome() }
            #expect(rig.phase == .warning)
            // The release ends it whether or not the request is sent.
            rig.feedback.disarm()
            rig.run(press)
            #expect(rig.phase == .pressed && rig.socket.serviceCalls == 0)
        }
    }

    @Test func permittedOrUnlockedWarningFollowsTheConnection() throws {
        for (session, status) in [(.locked, true), (.unlocked, false)] as [(ConsoleSession, Bool)] {
            for losesFirst in [true, false] {
                let rig = try Rig(.long, session: session, status: status)
                let press = try rig.pressKey()
                if losesFirst { rig.loseHome() }
                rig.warn(press)
                #expect(rig.phase == (losesFirst ? .pressed : .warning))
                rig.loseHome()
                #expect(rig.phase == .pressed)
            }
        }
    }

    @Test func otherServicesWarnOnlyByTheirOwnPermission() throws {
        let cases: [(KeyAction, FeedbackService?, FeedbackService?)] = [
            (.discord(DiscordBinding(.mute)), nil, .discord),
            (.discord(DiscordBinding(.mute, muteWhileLocked: true)), .discord, .discord),
            (.obs(.record), nil, .obs),
            (.nextPage, nil, nil),
        ]
        for (action, locked, unlocked) in cases {
            for (session, expected) in [(.locked, locked), (.unlocked, unlocked)] as [(ConsoleSession, FeedbackService?)] {
                let rig = try Rig(.tap, session: session, status: false)
                var entry = try #require(rig.screen.entries[rig.index])
                entry.longAction = action
                try rig.board.set(entry, at: rig.index, on: rig.page)
                rig.screen.refresh(rig.board)
                let press = try rig.pressKey()
                #expect(rig.screen.warningService(for: press, board: rig.board) == expected)
            }
        }
    }
}

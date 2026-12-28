import DeckCore
import Foundation
import XCTest
@testable import ColaDeck

// AC-049: the isolated lock preview. Synthetic boards and dead transports only.

@MainActor private final class Counter {
    var attempts = 0
    var reads: [QuotaTarget] = []
    var times: Set<Date> = []
}

@MainActor private final class DeadSocket: HASocket {
    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) {}
    func send(_ text: String) {}
    func cancel() {}
}

@MainActor private final class DeadWire: OBSWire {
    func open(port: UInt16, password: String) async throws { throw OBSFailure.offline }
    func send(_ request: OBSRequest, id: String) async throws {}
    func receive() async throws -> OBSMessage { throw OBSFailure.offline }
    func close() {}
}

private struct Refused: LocalizedError {
    var errorDescription: String? { "합성 오류" }
}

/// Real clients that count every attempt to reach something outside.
@MainActor private struct Sources {
    static let usage = QuotaPresentation(account: "Codex", primary: "5h 80%", countdown: "3시간", secondary: nil,
                                         note: nil, detail: "그리지 않는 설명")
    let counter: Counter
    let home: HomeAssistant
    let services: ServiceReader
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    init() {
        let counter = Counter()
        self.counter = counter
        home = HomeAssistant(makeSocket: { _ in
            counter.attempts += 1
            return DeadSocket()
        }, console: { .unlocked }, now: { 1_000 }, automaticTimer: false)
        let discord = DiscordClient(session: { .unlocked }, open: {
            counter.attempts += 1
            throw DiscordSocketError.closed
        }, load: { throw DiscordAuthError.storage }, renew: { $0 }, saveGrant: { _ in }, deleteGrant: {})
        let obs = OBSClient(wireFactory: {
            counter.attempts += 1
            return DeadWire()
        }, session: { .unlocked })
        services = ServiceReader(discord: discord, obs: obs, quota: { target, now in
            counter.reads.append(target)
            counter.times.insert(now)
            return Self.usage
        })
    }

    func faces(_ session: LockPreviewSession) -> [DeviceFace?] {
        session.faces(home: home, services: services, now: now)
    }
}

@MainActor
final class LockPreviewTests: XCTestCase {
    private struct Fixture {
        var board: Board
        /// The locked start: a plain key at 0, a hidden one at 1, and one at 2 with a page on tap and
        /// `folder` on long press.
        let first: UUID
        /// The normal start, with a page key at 4.
        let second: UUID
        /// Off for the lock screen.
        let closed: UUID
        let folder: UUID
    }

    private func key(_ title: String, _ tap: KeyAction? = nil, long: KeyAction? = nil,
                     visible: Bool = true) -> Entry {
        var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 1), visible: visible)
        entry.action = tap
        entry.longAction = long
        return entry
    }

    private func fixture() throws -> Fixture {
        var board = Board(first: [])
        let first = board.normalStart
        let closed = try board.addPage()
        let second = try board.addPage()
        let folder = try board.createFolder(name: "방")
        try board.set(key("안쪽"), at: 3, on: folder)
        try board.set(key("보임"), at: 0, on: first)
        try board.set(key("비밀", visible: false), at: 1, on: first)
        try board.set(key("이동", .nextPage, long: .folder(folder)), at: 2, on: first)
        try board.set(key("닫힘"), at: 0, on: closed)
        try board.set(key("둘째", .nextPage), at: 4, on: second)
        try board.setPageLocked(first, enabled: true)
        try board.setPageLocked(second, enabled: true)
        try board.setStart(second, locked: false)
        return Fixture(board: board, first: first, second: second, closed: closed, folder: folder)
    }

    func testBatteryPreviewChecksPermissionBeforeReadingAndDrawing() throws {
        let sources = Sources()
        let target = BatteryTarget(kind: .mouse, id: String(repeating: "c", count: 64))
        var board = Board(first: [])
        let page = board.normalStart
        var entry = Entry(tile: Tile(title: "Mouse", symbol: "magicmouse", colorIndex: 0), visible: true)
        entry.serviceDisplay = .fixed
        entry.battery = BatteryRule(target: target, icon: true, background: BatteryPalette())
        try board.set(entry, at: 0, on: page)
        try board.setPageLocked(page, enabled: true)
        let hidden = preview(board)
        XCTAssertFalse(hidden.showsBattery)
        let plain = hidden.faces(home: sources.home, services: sources.services, now: sources.now) { _ in
            XCTFail("Hidden reading requested")
            return 12
        }
        XCTAssertNil(plain[0]?.value)
        XCTAssertNil(plain[0]?.backgroundRGB)
        let permitted = preview(try LockPolicy.plan(.battery(page, 0, true), in: board).after)
        XCTAssertTrue(permitted.showsBattery)
        let shown = permitted.faces(home: sources.home, services: sources.services, now: sources.now) { _ in 12 }
        XCTAssertEqual(shown[0]?.value, "12%")
        XCTAssertEqual(shown[0]?.backgroundRGB, BatteryPalette().low)
        XCTAssertEqual(sources.counter.attempts, 0)
    }

    private func preview(_ board: Board) -> LockPreviewSession {
        var session = LockPreviewSession()
        session.show(.success(board), from: .saved)
        return session
    }

    private func using(_ board: Board, _ check: (EditorModel) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(board)
        try check(EditorModel(store: store))
    }

    // MARK: Navigation

    func testOnlyKeysMoveFromTheLockedStart() throws {
        let made = try fixture()
        var session = preview(made.board)
        XCTAssertEqual(session.screen.session, .locked)
        XCTAssertEqual(session.screen.page, made.first)

        XCTAssertFalse(session.press(0), "A key that leads nowhere is only selected")
        XCTAssertEqual(session.selection, 0)
        XCTAssertFalse(session.press(1), "A hidden key does not even react")
        XCTAssertFalse(session.press(99))
        XCTAssertEqual(session.selection, 0)
        XCTAssertEqual(session.screen.page, made.first)

        XCTAssertTrue(session.press(2))
        XCTAssertEqual(session.screen.page, made.second, "Skips the page that is off")
        XCTAssertNil(session.selection)
        XCTAssertTrue(session.press(4))
        XCTAssertEqual(session.screen.page, made.first)

        XCTAssertTrue(session.press(2, longPress: true))
        XCTAssertEqual(session.screen.page, made.folder)
        XCTAssertTrue(session.press(0))
        XCTAssertEqual(session.screen.page, made.first)
        XCTAssertEqual(session.selection, 2, "Back returns to the key that opened the folder")

        XCTAssertTrue(session.press(2))
        session.restart()
        XCTAssertEqual(session.screen.page, made.first)
        XCTAssertNil(session.selection)
    }

    func testActionsNeverMoveOrRun() throws {
        var made = try fixture()
        try made.board.set(key("녹화", .obs(.record)), at: 5, on: made.first)
        var session = preview(made.board)
        XCTAssertFalse(session.press(5))
        XCTAssertFalse(session.press(5, longPress: true))
        XCTAssertEqual(session.selection, 5)
        XCTAssertEqual(session.screen.page, made.first)
        XCTAssertEqual(session.inputs(at: 5).map(\.longPress), [false, true], "Stopping is a long press of its own")
    }

    func testInputsDescribeVisibleKeysOnly() throws {
        let session = preview(try fixture().board)
        let inputs = session.inputs(at: 2)
        XCTAssertEqual(inputs.map(\.longPress), [false, true])
        XCTAssertTrue(inputs.allSatisfy { $0.opens && !$0.reason.isEmpty })
        XCTAssertEqual(session.inputs(at: 0).map(\.opens), [false])
        XCTAssertTrue(session.inputs(at: 1).isEmpty)
        XCTAssertTrue(session.inputs(at: 9).isEmpty)
    }

    func testArrowsSkipDarkKeys() throws {
        var session = preview(try fixture().board)
        session.moveSelection(.right)
        XCTAssertEqual(session.selection, 0)
        session.moveSelection(.right)
        XCTAssertEqual(session.selection, 2)
        session.moveSelection(.right)
        XCTAssertEqual(session.selection, 2)
        session.select(1)
        XCTAssertEqual(session.selection, 2)
    }

    // MARK: Hidden content

    func testBlackoutShowsAndReadsNothing() throws {
        var made = try fixture()
        var shown = key("사용량")
        shown.serviceDisplay = .codex
        shown.serviceLocked = true
        try made.board.set(shown, at: 6, on: made.first)
        try made.board.setLockedStart(nil)

        let sources = Sources()
        var session = preview(made.board)
        XCTAssertTrue(session.isBlackout)
        for index in 0..<15 {
            XCTAssertFalse(session.press(index))
            XCTAssertFalse(session.press(index, longPress: true))
            XCTAssertTrue(session.inputs(at: index).isEmpty)
        }
        session.moveSelection(.down)
        XCTAssertNil(session.selection)
        XCTAssertNil(session.screen.page)
        XCTAssertEqual(sources.faces(session), [DeviceFace?](repeating: nil, count: 15))
        XCTAssertEqual(session.place, preview(Board(first: [])).place, "Looks like a board without any keys")
        XCTAssertTrue(sources.counter.reads.isEmpty)
        XCTAssertEqual(sources.counter.attempts, 0)
    }

    func testHiddenContentLeavesNoTrace() throws {
        var made = try fixture()
        var permitted = key("허용"), refused = key("거부")
        permitted.serviceDisplay = .codex
        permitted.serviceLocked = true
        refused.serviceDisplay = .claudeMax
        try made.board.set(permitted, at: 6, on: made.first)
        try made.board.set(refused, at: 7, on: made.first)

        let sources = Sources()
        let faces = sources.faces(preview(made.board))
        XCTAssertNil(faces[1])
        XCTAssertNil(faces[7]?.quota)
        XCTAssertEqual(faces[7]?.spokenText, "거부")
        XCTAssertEqual(faces[6]?.quota, Sources.usage)
        XCTAssertEqual(faces[6]?.spokenText, "허용, Codex, 5h 80%, 3시간", "Speaks what is drawn, not the details")
        XCTAssertEqual(sources.counter.reads, [.codex])
        XCTAssertEqual(sources.counter.times, [sources.now])

        try made.board.set(key("다른 비밀", .obs(.buffer), visible: false), at: 1, on: made.first)
        try made.board.set(nil, at: 0, on: made.closed)
        XCTAssertEqual(sources.faces(preview(made.board)), faces)
        XCTAssertEqual(sources.counter.attempts, 0)
    }

    func testFacesMatchTheDevice() throws {
        var made = try fixture()
        try made.board.set(key("녹화", .obs(.record)), at: 5, on: made.first)
        try made.board.set(key("음소거", .discord(DiscordBinding(.mute))), at: 6, on: made.first)
        let sources = Sources()
        var screen = DeviceScreen()
        screen.transition(to: .locked, board: made.board)
        let device = screen.entries.enumerated().map { index, entry in
            entry.map {
                DeviceFace($0, at: index, screen: screen, board: made.board, home: sources.home, now: sources.now,
                           services: sources.services)
            }
        }
        XCTAssertEqual(sources.faces(preview(made.board)), device)
    }

    // MARK: Boards

    func testAnotherSourceStartsOver() throws {
        let made = try fixture()
        var draft = made.board
        try draft.set(key("바뀜"), at: 0, on: made.first)
        var session = preview(made.board)
        XCTAssertTrue(session.press(2))

        session.show(.success(draft), from: .draft)
        XCTAssertEqual(session.source, .draft)
        XCTAssertEqual(session.screen.page, made.first)
        XCTAssertEqual(session.screen.entries[0]?.tile.title, "바뀜")
        session.press(0)

        session.show(.failure(Refused()), from: .draft)
        XCTAssertEqual(session.failure, "합성 오류")
        XCTAssertNil(session.selection)
        XCTAssertFalse(session.isBlackout, "A failure must not pass for a dark lock screen")
        XCTAssertTrue(session.screen.entries.allSatisfy { $0 == nil })
        XCTAssertFalse(session.press(2))

        session.show(.success(made.board), from: .saved)
        XCTAssertNil(session.failure)
        XCTAssertEqual(session.screen.entries[0]?.tile.title, "보임")
    }

    func testChangedBoardKeepsOnlyAnAllowedRoute() throws {
        var made = try fixture()
        var session = preview(made.board)
        XCTAssertTrue(session.press(2, longPress: true))
        session.press(3)

        try made.board.set(key("새 이름"), at: 3, on: made.folder)
        session.show(.success(made.board), from: .saved)
        XCTAssertEqual(session.screen.page, made.folder)
        XCTAssertEqual(session.selectedEntry?.tile.title, "새 이름")

        try made.board.set(key("이동", .nextPage), at: 2, on: made.first)
        session.show(.success(made.board), from: .saved)
        XCTAssertEqual(session.screen.page, made.first)
        XCTAssertNil(session.selection)

        session.press(0)
        try made.board.set(key("보임", visible: false), at: 0, on: made.first)
        session.show(.success(made.board), from: .saved)
        XCTAssertNil(session.selection, "A key that became hidden is not described any longer")
    }

    func testEditorStaysUntouched() throws {
        let made = try fixture()
        try using(made.board) { model in
            model.navigate(to: made.first)
            model.select(0)
            model.draft.title = "바뀜"
            let layout = model.layout

            var session = LockPreviewSession()
            session.load(.saved, from: model)
            XCTAssertEqual(session.screen.entries[0]?.tile.title, "보임")
            session.load(.draft, from: model)
            XCTAssertNil(session.failure)
            XCTAssertEqual(session.screen.entries[0]?.tile.title, "바뀜")
            XCTAssertTrue(session.press(2))

            XCTAssertEqual(model.layout, layout)
            XCTAssertEqual(model.activeProfile, .normal)
            XCTAssertEqual(model.page, made.first)
            XCTAssertEqual(model.selection, 0)
            XCTAssertEqual(model.draftEntries.count, 1)
            XCTAssertEqual(model.draft.title, "바뀜")
        }
    }
}

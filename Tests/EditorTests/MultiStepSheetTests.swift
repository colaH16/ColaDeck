import DeckCore
import Foundation
import Testing
@testable import ColaDeck

private let chord = ShortcutChord(keyCode: 40, modifiers: .command) // ⌘K
private let appPath = "/Missing-ColaDeck/Private/Example.app"
private let webApp = AppTarget(path: "/Missing-ColaDeck/Private/Portal.app",
                               bundleID: "com.apple.Safari.WebApp.00000000-0000-4000-8000-000000000001",
                               identity: "fixture", isWebApp: true)

private func makeBoard() throws -> (board: Board, folder: UUID, page: UUID) {
    var board = Board(first: [])
    let page = try board.addPage()
    let folder = try board.createFolder(name: "작업")
    return (board, folder, page)
}

/// Covers the choices behind the step sheet. No view, panel, key event or service is involved.
struct MultiStepDraftTests {
    private func problem(_ draft: MultiStepDraft, earlier: [MultiStep] = [],
                         in board: Board = Board(first: [])) -> MultiStepDraft.Problem? {
        guard case .failure(let problem) = draft.command(earlier: earlier, board: board) else { return nil }
        return problem
    }

    // AC-064. Restore exact app identities and retain legacy paths and failure policies.
    @Test func savedStepsReopenUnchanged() throws {
        let (board, folder, page) = try makeBoard()
        let opener = MultiStep(command: .local(.app(appPath), wait: true))
        let receiver = ShortcutTarget.application(bundleID: "test.example", path: appPath)
        var commands: [MultiCommand] = [
            .local(.app(appPath), wait: false), .local(.app(appPath), wait: true),
            .local(.openApp(webApp), wait: false), .local(.openApp(webApp), wait: true),
            .local(.quit(webApp), wait: false),
            .local(.file("/Missing-ColaDeck/a.pdf"), wait: false),
            .local(.folder("/Missing-ColaDeck/work"), wait: false),
            .local(.url("https://example.com/a?b=c"), wait: false),
            .local(.shortcut(ShortcutBinding(chord: chord)), wait: false),
            .local(.shortcut(ShortcutBinding(chord: chord, target: receiver)), wait: false),
            .shortcut(chord, openedBy: opener.id),
            .delay(1), .delay(37), .delay(100),
            .ha(UUID(), "scene.night", .run), .ha(UUID(), "script.night", .run),
            .folder(folder), .page(page)
        ]
        commands += MediaAction.allCases.map { MultiCommand.local(.media($0), wait: false) }
        commands += [MultiPower.on, .off, .toggle].map { MultiCommand.ha(UUID(), "light.room", $0) }
        commands += MultiVoice.allCases.map { MultiCommand.discord($0) }
        commands += MultiOutput.allCases.map { MultiCommand.obs($0) }
        for command in commands {
            for goesOn in [false, true] {
                let step = MultiStep(command: command, continueOnFailure: goesOn)
                #expect(MultiStepDraft(step).step(earlier: [opener], board: board) == step)
            }
        }
    }

    @Test func aNewStepIsIncompleteStopsOnFailureAndDoesNotWait() {
        let draft = MultiStepDraft()
        #expect(draft.kind == .local(.app) && !draft.wait && !draft.continueOnFailure)
        #expect(draft.step(earlier: [], board: Board(first: [])) == nil)
    }

    @Test func newDelayIsHalfASecond() {
        #expect(MultiStepDraft().tenths == 5)
    }

    // AC-064
    @Test func everyKindSaysWhatIsMissing() {
        let expected: [(MultiStepKind, MultiStepDraft.Problem?)] = [
            (.local(.app), .target(.app)), (.local(.quit), .target(.quit)),
            (.local(.file), .target(.file)), (.local(.folder), .target(.folder)),
            (.local(.url), .address), (.local(.media), .media), (.local(.shortcut), .key),
            (.home, .device), (.discord, .voice), (.obs, .output), (.delay, nil), (.folder, .folder), (.page, .page)
        ]
        #expect(Set(expected.map { $0.0 }) == Set(MultiStepKind.mac + MultiStepKind.services + MultiStepKind.flow))
        for (kind, missing) in expected {
            var draft = MultiStepDraft()
            draft.kind = kind
            #expect(problem(draft) == missing)
        }
    }

    // AC-064. A legacy step stays path-only until a new verified choice replaces it.
    @Test func waitingAppliesOnlyToAppOpeners() throws {
        var draft = MultiStepDraft(MultiStep(command: .local(.app(appPath), wait: false)))
        draft.choose(.file("/Missing-ColaDeck/a.pdf"))
        draft.choose(.quit(webApp))
        draft.wait = true
        let board = Board(first: [])
        #expect(draft.step(earlier: [], board: board)?.command == .local(.app(appPath), wait: true))
        draft.kind = .local(.file)
        #expect(draft.step(earlier: [], board: board)?.command == .local(.file("/Missing-ColaDeck/a.pdf"), wait: false))
        draft.kind = .local(.app)
        #expect(draft.step(earlier: [], board: board)?.command == .local(.app(appPath), wait: true),
                "Switching the kind back keeps its choices")
        draft.choose(.openApp(webApp))
        draft.kind = .local(.quit)
        #expect(draft.step(earlier: [], board: board)?.command == .local(.quit(webApp), wait: false))
        draft.kind = .local(.app)
        #expect(draft.step(earlier: [], board: board)?.command == .local(.openApp(webApp), wait: true))
    }

    @Test func addressIsTrimmedAndChecked() {
        var draft = MultiStepDraft()
        draft.kind = .local(.url)
        for text in ["", "example.com", "file:///etc", "https://user@example.com"] {
            draft.address = text
            #expect(problem(draft) == .address)
        }
        draft.address = " https://example.com\n"
        #expect(draft.step(earlier: [], board: Board(first: []))?.command
            == .local(.url("https://example.com"), wait: false))
    }

    // MARK: Shortcuts

    // AC-064
    @Test func onlyEarlierAppStepsCanReceiveAShortcut() {
        let delay = MultiStep(command: .delay(5))
        let file = MultiStep(command: .local(.file("/Missing-ColaDeck/a.pdf"), wait: false))
        let app = MultiStep(command: .local(.app(appPath), wait: false))
        let quit = MultiStep(command: .local(.quit(webApp), wait: false))
        let open = MultiStep(command: .local(.openApp(webApp), wait: false))
        let ready = MultiStep(command: .local(.openApp(webApp), wait: true))
        let earlier = [delay, file, app, quit, open, ready]
        #expect(MultiStepOrigin.all(in: earlier)
            == [MultiStepOrigin(id: app.id, number: 3, name: "Example"),
                MultiStepOrigin(id: open.id, number: 5, name: "Portal"),
                MultiStepOrigin(id: ready.id, number: 6, name: "Portal")])

        var draft = MultiStepDraft()
        draft.kind = .local(.shortcut)
        draft.shortcut.record(chord)
        for source in [app, open, ready] {
            draft.receiver = .step(source.id)
            #expect(draft.step(earlier: earlier, board: Board(first: []))?.command == .shortcut(chord, openedBy: source.id))
        }
        // Must not silently fall back to the current app.
        #expect(problem(draft, earlier: [delay, file]) == .origin)
        for other in [delay, file, quit] {
            draft.receiver = .step(other.id)
            #expect(problem(draft, earlier: earlier) == .origin)
        }
    }

    @Test func designatedAppIsRequiredAndKept() throws {
        var draft = MultiStepDraft()
        draft.kind = .local(.shortcut)
        draft.shortcut.record(chord)
        draft.receiver = .application
        #expect(problem(draft) == .receiver && draft.shownTarget == nil)
        let app = try #require(ShortcutApp(bundleID: "test.example", path: appPath))
        draft.shortcut.app = app
        #expect(draft.shownTarget == .app(appPath))
        #expect(draft.step(earlier: [], board: Board(first: []))?.command
            == .local(.shortcut(ShortcutBinding(chord: chord, target: app.target)), wait: false))
        draft.receiver = .current
        #expect(draft.shownTarget == nil)
        #expect(draft.step(earlier: [], board: Board(first: []))?.command
            == .local(.shortcut(ShortcutBinding(chord: chord)), wait: false))
    }

    // MARK: Devices

    @Test func devicesOfferOnlyWhatTheySupport() {
        for id in ["light.a", "fan.a", "switch.a", "climate.a"] {
            #expect(MultiPower.choices(for: id) == [.on, .off, .toggle])
        }
        #expect(MultiPower.choices(for: "scene.a") == [.run] && MultiPower.choices(for: "script.a") == [.run])
        for id in ["sensor.a", "lock.a", "cover.a", "light.all", "light", ""] {
            #expect(MultiPower.choices(for: id).isEmpty)
        }
    }

    @Test func changingTheDeviceKeepsAPossiblePower() {
        let server = UUID()
        var draft = MultiStepDraft()
        draft.kind = .home
        draft.choose(MultiStepDraft.Device(server: server, entity: "light.a"))
        draft.power = .off
        draft.choose(MultiStepDraft.Device(server: server, entity: "fan.a"))
        #expect(draft.power == .off)
        draft.choose(MultiStepDraft.Device(server: server, entity: "scene.a"))
        #expect(draft.power == .run)
        draft.choose(MultiStepDraft.Device(server: server, entity: "light.a"))
        #expect(draft.power == .on)
        draft.choose(MultiStepDraft.Device(server: server, entity: "sensor.a"))
        #expect(problem(draft) == .device)
    }

    @Test func searchListsControllableEntitiesInOrder() {
        let entities = [
            HAEntity(id: "light.b", name: "거실 조명", state: "on"),
            HAEntity(id: "scene.a", name: "거실 취침", state: "unknown"),
            HAEntity(id: "sensor.a", name: "거실 온도", state: "20"),
            HAEntity(id: "switch.c", name: "선풍기", state: "unavailable")
        ]
        func ids(_ query: String) -> [String] { MultiStepDraft.devices(in: entities, matching: query).map(\.id) }
        #expect(ids(" ") == ["light.b", "scene.a", "switch.c"])
        #expect(ids("거실") == ["light.b", "scene.a"])
        #expect(ids("SWITCH") == ["switch.c"])
        #expect(ids("온도").isEmpty)
    }

    // MARK: Navigation

    @Test func destinationsMustExistAndFit() throws {
        let (board, folder, page) = try makeBoard()
        var draft = MultiStepDraft()
        draft.kind = .folder
        for id in [UUID(), page] {
            draft.folder = id
            #expect(problem(draft, in: board) == .folder)
        }
        draft.folder = folder
        #expect(problem(draft, in: board) == nil)
        draft.kind = .page
        for id in [UUID(), folder] {
            draft.page = id
            #expect(problem(draft, in: board) == .page)
        }
        draft.page = page
        #expect(problem(draft, in: board) == nil)
    }
}

/// Never opens a connection; tests deliver the frames.
@MainActor private final class StepSocket: HASocket {
    private var callback: (@MainActor @Sendable (HAIncoming?) -> Void)?

    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) { self.callback = callback }
    func send(_ text: String) {}
    func cancel() {}
    func emit(_ frame: HAIncoming) { callback?(frame) }
}

@MainActor
struct MultiStepTitleTests {
    // AC-064
    @Test func titlesNameTheItemWithoutPathsAddressesOrIDs() {
        let id = UUID()
        let receiver = ShortcutTarget.application(bundleID: "test.hidden", path: appPath)
        let titles: [(MultiCommand, String)] = [
            (.local(.app(appPath), wait: false), "앱 열기 · Example"),
            (.local(.app(appPath), wait: true), "앱 열고 기다리기 · Example"),
            (.local(.openApp(webApp), wait: false), "앱 열기 · Portal"),
            (.local(.openApp(webApp), wait: true), "앱 열고 기다리기 · Portal"),
            (.local(.quit(webApp), wait: false), "앱 종료 · Portal"),
            (.local(.file("/Users/hidden/a.pdf"), wait: false), "파일 열기 · a.pdf"),
            (.local(.folder("/Users/hidden/work/"), wait: false), "Finder 폴더 열기 · work"),
            (.local(.url("https://example.com/hidden?token=hidden"), wait: false), "웹 주소 열기 · example.com"),
            (.local(.media(.next), wait: false), "미디어 · 다음 곡"),
            (.local(.shortcut(ShortcutBinding(chord: chord)), wait: false), "단축키 ⌘K → 현재 앱"),
            (.local(.shortcut(ShortcutBinding(chord: chord, target: receiver)), wait: false), "단축키 ⌘K → Example"),
            (.shortcut(chord, openedBy: id), "단축키 ⌘K → 앞 단계의 앱"),
            (.delay(5), "0.5초 기다리기"), (.delay(20), "2초 기다리기"), (.delay(100), "10초 기다리기"),
            (.ha(id, "light.hidden", .off), "Home Assistant · 조명 끄기"),
            (.ha(id, "scene.hidden", .run), "Home Assistant · 장면 실행"),
            (.discord(.unmute), "Discord · 마이크 켜기"), (.obs(.saveBuffer), "OBS · 리플레이 저장"),
            (.folder(id), "ColaDeck 폴더 열기"), (.page(id), "페이지로 이동")
        ]
        for (command, title) in titles {
            #expect(command.multiTitle == title)
            #expect(!title.contains("hidden") && !title.contains(id.uuidString))
        }
    }

    @Test func detailsUseNamesOfTheBoardAndTheConnectedServerOnly() throws {
        let (board, folder, page) = try makeBoard()
        let socket = StepSocket()
        let home = HomeAssistant(makeSocket: { _ in socket }, console: { .unlocked }, now: { 1_000 },
                                 automaticTimer: false)
        #expect(MultiCommand.folder(folder).multiDetail(in: board, home: home) == "ColaDeck 폴더 열기 · 작업")
        #expect(MultiCommand.page(page).multiDetail(in: board, home: home) == "페이지로 이동 · 페이지 2")
        #expect(MultiCommand.page(folder).multiDetail(in: board, home: home) == "페이지로 이동 · 찾을 수 없음")

        let credentials = try HACredentials(address: "https://home.invalid", token: "synthetic-key-a")
        let light = MultiCommand.ha(credentials.id, "light.a", .on)
        #expect(light.multiDetail(in: board, home: home) == light.multiTitle, "Offline")
        home.connect(credentials)
        socket.emit(.challenge)
        socket.emit(.authorized)
        socket.emit(.result(1, true))
        socket.emit(.snapshot(2, [HAEntity(id: "light.a", name: "거실 조명", state: "off"),
                                  HAEntity(id: "light.unnamed", name: "light.unnamed", state: "off")]))
        #expect(home.ready)
        #expect(light.multiDetail(in: board, home: home) == "거실 조명 켜기")
        for command in [MultiCommand.ha(UUID(), "light.a", .on), .ha(credentials.id, "light.unnamed", .on)] {
            #expect(command.multiDetail(in: board, home: home) == "Home Assistant · 조명 켜기")
        }
    }

    // AC-064
    @Test func warnsAboutExactlyTheSensitiveSteps() {
        let id = UUID()
        let letter = ShortcutChord(keyCode: 40, modifiers: [])
        var commands: [MultiCommand] = [
            .local(.openApp(webApp), wait: true), .local(.quit(webApp), wait: false),
            .ha(id, "switch.a", .on), .ha(id, "light.a", .toggle), .ha(id, "script.a", .run),
            .shortcut(letter, openedBy: id), .shortcut(chord, openedBy: id),
            .local(.shortcut(ShortcutBinding(chord: letter)), wait: false),
            .local(.shortcut(ShortcutBinding(chord: chord)), wait: false),
            .local(.app(appPath), wait: true), .local(.media(.mute), wait: false), .delay(1), .folder(id), .page(id)
        ]
        commands += MultiVoice.allCases.map { MultiCommand.discord($0) }
        commands += MultiOutput.allCases.map { MultiCommand.obs($0) }
        for command in commands {
            let list = MultiAction(name: "목록", steps: [MultiStep(command: command)])
            #expect((command.multiWarning != nil) == list.sensitive)
        }
        #expect(MultiCommand.discord(.unmute).multiWarning?.contains("마이크") == true)
        #expect(MultiCommand.local(.quit(webApp), wait: false).multiWarning?.contains("정상 종료") == true)
        #expect(MultiCommand.shortcut(letter, openedBy: id).multiWarning
            != MultiCommand.shortcut(chord, openedBy: id).multiWarning, "Typing text has a warning of its own")
    }
}

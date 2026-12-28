import Foundation
import Testing
import DeckCore
@testable import ColaDeck

/// Pages and folders browsed together by the editor and the device.
@MainActor
struct EditorBrowseTests {
    private typealias Place = DeviceScreen.Place
    private typealias Step = DeviceScreen.Step

    private struct Setup {
        var board = Board(first: [])
        let first: UUID, second: UUID, third: UUID
        /// Opened by a tap on both `first` and `second`.
        let shared: UUID
        /// Opened by a key in `shared`.
        let inner: UUID
        /// Opened only by holding a key.
        let held: UUID
        /// Opened only by a multi-action.
        let listed: UUID
        /// No key opens it.
        let unused: UUID

        init() throws {
            first = board.pages[0]
            second = try board.addPage()
            third = try board.addPage()
            shared = try board.createFolder(name: "공용")
            inner = try board.createFolder(name: "안")
            held = try board.createFolder(name: "길게")
            listed = try board.createFolder(name: "목록")
            unused = try board.createFolder(name: "미사용")
            let list = MultiAction(name: "이동", steps: [
                MultiStep(command: .delay(1)), MultiStep(command: .folder(listed))
            ])
            try board.saveMulti(list)

            func key(_ action: KeyAction? = nil, long: KeyAction? = nil) -> Entry {
                var entry = Entry(tile: Tile(title: "키", symbol: "star", colorIndex: 0), visible: true)
                entry.action = action
                entry.longAction = long
                return entry
            }
            var folderKey = Entry(tile: Tile(title: "폴더", symbol: "folder", colorIndex: 0),
                                  kind: .folder, visible: true)
            folderKey.child = shared
            try board.set(folderKey, at: 1, on: first)
            try board.set(key(.nextPage, long: .folder(held)), at: 2, on: first)
            try board.set(key(.multi(list.id)), at: 3, on: first)
            try board.set(key(.nextPage), at: 4, on: first)
            try board.set(key(.folder(shared)), at: 7, on: second)
            try board.set(key(.folder(inner)), at: 5, on: shared)
            try board.set(key(), at: 6, on: shared)
            try board.setPageLocked(first, enabled: true)
            try board.setPageLocked(second, enabled: true)
        }
    }

    private final class Log {
        var places: [DeviceScreen.Place] = []
    }

    private func usingModel(_ check: (EditorModel, Setup, Log) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        let setup = try Setup()
        try store.save(setup.board)
        let model = EditorModel(store: store)
        let log = Log()
        model.onBrowse = { log.places.append($0) }
        try check(model, setup, log)
    }

    private func place(_ page: UUID, _ path: [DeviceScreen.Step] = []) -> DeviceScreen.Place {
        Place(session: .unlocked, page: page, path: path)
    }

    @Test func pagesCycleInARingFromThePageOrTheRootOfAFolder() throws {
        try usingModel { model, setup, log in
            #expect(model.canCyclePage)
            model.cyclePage(forward: false)
            #expect(model.page == setup.third)
            model.cyclePage(forward: true)
            #expect(model.page == setup.first)
            model.follow(1)
            model.cyclePage(forward: true)
            #expect(model.page == setup.second && !model.canGoBack)
            #expect(log.places == [
                place(setup.third), place(setup.first),
                place(setup.shared, [Step(page: setup.first, index: 1, longPress: false)]), place(setup.second)
            ])
        }
    }

    @Test func eachUserMoveIsReportedOnceWithItsRoute() throws {
        try usingModel { model, setup, log in
            let tap = Step(page: setup.first, index: 1, longPress: false)
            model.follow(1)
            model.follow(5)
            model.goBack()
            model.follow(0) // The Back key.
            #expect(model.page == setup.first && model.selection == 1)
            #expect(log.places == [
                place(setup.shared, [tap]),
                place(setup.inner, [tap, Step(page: setup.shared, index: 5, longPress: false)]),
                place(setup.shared, [tap]), place(setup.first)
            ])

            log.places = []
            model.goBack()
            model.follow(9)
            #expect(log.places.isEmpty)
            model.browsePage(setup.unused)
            model.browsePage(setup.first)
            #expect(log.places == [
                place(setup.unused, [Step(page: setup.first, index: 1, longPress: false, manager: true)]),
                place(setup.first)
            ])
        }
    }

    @Test func doubleClickOpensTheSavedFolderByTapOrElseByHolding() throws {
        try usingModel { model, setup, log in
            model.openFolderOnDoubleClick(1)
            #expect(model.page == setup.shared)
            model.goBack()
            model.openFolderOnDoubleClick(2)
            #expect(model.navigationPlace
                == place(setup.held, [Step(page: setup.first, index: 2, longPress: true)]))
            model.goBack()
            log.places = []
            model.openFolderOnDoubleClick(4) // A page key.
            model.openFolderOnDoubleClick(9)
            model.openFolderOnDoubleClick(99)
            #expect(model.page == setup.first && log.places.isEmpty)
        }
    }

    @Test func followingTheDeviceKeepsRoutesAndSelectsTheEnteringKeyOnReturn() throws {
        try usingModel { model, setup, log in
            let tap = Step(page: setup.second, index: 7, longPress: false)
            let deeper = place(setup.inner, [tap, Step(page: setup.shared, index: 5, longPress: false)])
            model.followDevice(deeper)
            #expect(model.navigationPlace == deeper && model.selection == 0)
            model.followDevice(place(setup.shared, [tap]))
            #expect(model.selection == 5)
            model.select(6)
            model.followDevice(place(setup.shared, [tap]))
            #expect(model.selection == 6)
            model.followDevice(place(setup.second))
            #expect(model.page == setup.second && model.selection == 7)

            let held = place(setup.held, [Step(page: setup.first, index: 2, longPress: true)])
            model.followDevice(held)
            #expect(model.navigationPlace == held)

            model.browsePage(setup.first)
            model.browsePage(setup.unused)
            let managed = try #require(model.navigationPlace)
            model.browsePage(setup.third)
            log.places = []
            model.followDevice(managed)
            #expect(model.navigationPlace == managed && log.places.isEmpty)
        }
    }

    @Test func aFolderEnteredByAListStaysOpenAfterASave() throws {
        try usingModel { model, setup, log in
            let listed = place(setup.listed, [Step(page: setup.first, index: 3, longPress: false)])
            model.followDevice(listed)
            #expect(model.navigationPlace == listed)
            model.select(2)
            model.draft.title = "저장"
            model.saveDraft()
            #expect(model.navigationPlace == listed && !model.isDirty && log.places.isEmpty)
            model.goBack()
            #expect(model.page == setup.first && model.selection == 3)
        }
    }

    @Test func draftsSurviveAndUnsafePlacesAreIgnored() throws {
        try usingModel { model, setup, log in
            model.select(8)
            model.draft.title = "입력 중"
            model.followDevice(place(setup.second))
            model.followDevice(place(setup.first))
            model.select(8)
            #expect(model.draft.title == "입력 중" && model.isDirty)

            let start = model.navigationPlace
            model.followDevice(Place(session: .locked, page: setup.second, path: []))
            model.followDevice(place(setup.shared, [Step(page: setup.first, index: 9, longPress: false)]))
            model.followDevice(place(UUID()))
            model.setIncomplete(true)
            model.followDevice(place(setup.second))
            #expect(model.navigationPlace == start && model.selection == 8 && model.hasIncompleteInput)
            #expect(log.places.isEmpty)
        }
    }

    @Test func unlinkedAndPreviewNavigationStaysLocal() throws {
        try usingModel { model, setup, log in
            model.navigationLinked = false
            model.follow(1)
            model.goBack()
            model.cyclePage(forward: true)
            #expect(model.page == setup.second)
            model.followDevice(place(setup.third))
            #expect(model.page == setup.second && log.places.isEmpty)

            model.navigationLinked = true
            model.activeProfile = .locked
            #expect(model.navigationPlace == nil && model.page == setup.first)
            model.followDevice(place(setup.second))
            #expect(model.page == setup.first)
            model.browsePage(setup.third)
            #expect(model.page == setup.first)
            model.cyclePage(forward: true)
            #expect(model.page == setup.second)
            model.cyclePage(forward: true)
            #expect(model.page == setup.first)
            model.openFolderOnDoubleClick(1)
            #expect(model.page == setup.shared)
            model.goBack()
            #expect(log.places.isEmpty)
        }
    }

    @Test func editsAndAutomaticJumpsAreNotReported() throws {
        try usingModel { model, setup, log in
            model.navigate(to: setup.second)
            model.select(8)
            model.draft.title = "입력"
            model.navigate(to: setup.first)
            model.undo()
            #expect(model.page == setup.second)
            model.redo()
            model.saveDraft()
            model.addPage()
            model.undo()
            model.redo()
            model.activeProfile = .locked
            model.activeProfile = .normal
            model.reload()
            #expect(log.places.isEmpty)
        }
    }

    @Test func bothDirectionsUseTheSavedBoardAndTheActualReturnPath() throws {
        try usingModel { model, setup, log in
            var screen = DeviceScreen()
            screen.transition(to: .unlocked, board: setup.board)
            model.onBrowse = { destination in
                log.places.append(destination)
                let accepted = screen.browse(to: destination, board: setup.board)
                #expect(accepted)
            }
            model.select(8)
            model.draft.title = "미저장"
            model.cyclePage(forward: true)
            #expect(screen.page == setup.second)
            let entered = screen.press([7], board: setup.board)
            #expect(entered)
            model.receiveDevicePlace(screen.place)
            #expect(model.page == setup.shared && log.places.count == 1)
            model.openFolderOnDoubleClick(5)
            #expect(screen.page == setup.inner && screen.path.count == 2)
            let returned = screen.press([0], board: setup.board)
            #expect(returned)
            model.receiveDevicePlace(screen.place)
            #expect(model.page == setup.shared && model.selection == 5)
            model.goBack()
            #expect(screen.page == setup.second && screen.path.isEmpty)
            model.cyclePage(forward: false)
            #expect(screen.page == setup.first && screen.entries[8] == nil)
            model.select(8)
            #expect(model.isDirty && model.draft.title == "미저장")
            #expect(log.places.count == 4)
        }
    }

    @Test func aSheetDefersOnlyUntilTheControllerSuppliesItsCurrentLocation() throws {
        try usingModel { model, setup, log in
            model.isEditingNavigationTarget = { true }
            model.receiveDevicePlace(place(setup.second))
            model.receiveDevicePlace(place(setup.third))
            #expect(model.page == setup.first && model.needsDeviceLocation)
            model.isEditingNavigationTarget = { false }
            model.receiveDevicePlace(place(setup.third))
            #expect(!model.needsDeviceLocation && model.page == setup.third)
            model.setIncomplete(true)
            model.receiveDevicePlace(place(setup.first))
            #expect(model.hasIncompleteInput && model.needsDeviceLocation)
            model.receiveDevicePlace(nil)
            model.setIncomplete(false)
            #expect(!model.needsDeviceLocation && model.page == setup.third)
            model.receiveDevicePlace(Place(session: .locked, page: setup.first, path: []))
            #expect(model.page == setup.third && log.places.isEmpty)
        }
    }

    @Test func aMenuKeepsTheSameSlotUntilAllTrackingEnds() throws {
        try usingModel { model, setup, log in
            let menu = NSObject()
            let submenu = NSObject()
            model.select(4)
            model.trackNavigationMenu(menu, active: true)
            model.trackNavigationMenu(submenu, active: true)
            model.receiveDevicePlace(place(setup.second))
            model.trackNavigationMenu(submenu, active: false)
            model.receiveDevicePlace(place(setup.third))
            #expect(model.page == setup.first && model.selection == 4 && model.needsDeviceLocation)
            model.trackNavigationMenu(menu, active: false)
            model.receiveDevicePlace(place(setup.third))
            #expect(model.page == setup.third && !model.needsDeviceLocation && log.places.isEmpty)
        }
    }

    @Test func deviceRoundTripCancelsAnUnconfirmedKeyboardMove() throws {
        try usingModel { model, setup, log in
            model.select(0)
            model.draft.title = "이동할 키"
            model.saveDraft()
            let move = try #require(GridMove(model, toward: .right))
            #expect(move.isCurrent(in: model))
            model.receiveDevicePlace(place(setup.second))
            model.receiveDevicePlace(place(setup.first))
            #expect(model.page == setup.first && model.selection == move.source)
            #expect(!move.isCurrent(in: model) && log.places.isEmpty)
        }
    }

    @Test func savingWhileDeferredStillFollowsTheRefreshedDevice() throws {
        try usingModel { model, setup, log in
            var screen = DeviceScreen()
            screen.transition(to: .unlocked, board: setup.board)
            model.select(8)
            model.draft.title = "저장할 이름"
            model.isEditingNavigationTarget = { true }
            let moved = screen.press([4], board: setup.board)
            #expect(moved)
            model.receiveDevicePlace(screen.place)
            model.saveDraft()
            screen.refresh(model.layout)
            #expect(!model.isDirty && model.page == setup.first && model.needsDeviceLocation)
            model.isEditingNavigationTarget = { false }
            if model.needsDeviceLocation { model.receiveDevicePlace(screen.place) }
            #expect(model.page == setup.second && !model.needsDeviceLocation && log.places.isEmpty)
        }
    }

    @Test func reconnectFollowsTheCurrentDeviceAndNeverSendsOfflineEdits() throws {
        try usingModel { model, setup, log in
            model.onBrowse = nil
            model.browsePage(setup.third)
            model.select(8)
            model.draft.title = "다시 연결"
            model.onBrowse = { log.places.append($0) }
            model.receiveDevicePlace(place(setup.second))
            #expect(model.page == setup.second && log.places.isEmpty)
            model.isEditingNavigationTarget = { true }
            model.receiveDevicePlace(place(setup.first))
            model.browsePage(setup.third)
            #expect(!model.needsDeviceLocation && log.places == [place(setup.third)])
            model.select(8)
            #expect(model.draft.title == "다시 연결")
        }
    }
}

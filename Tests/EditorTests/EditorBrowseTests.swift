import Foundation
import Testing
import DeckCore
@testable import ColaDeck

/// AC-068 · Pages and folders browsed together by the editor and the device.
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
            try board.set(key(.local(.folder("/tmp")), long: .folder(held)), at: 7, on: first)
            var lookalike = key(.local(.folder("/tmp")), long: .local(.media(.previous)))
            lookalike.tile = Tile(title: "이전", symbol: "arrow.left", colorIndex: 0)
            try board.set(lookalike, at: 10, on: first)
            try board.set(Entry(tile: folderKey.tile, kind: .previous), at: 12, on: first)
            try board.set(key(.obs(.launch), long: .previousPage), at: 13, on: first)
            try board.set(key(.previousPage), at: 2, on: second)
            try board.set(key(.nextPage), at: 4, on: second)
            try board.set(key(.folder(shared)), at: 7, on: second)
            try board.set(Entry(tile: folderKey.tile, kind: .next), at: 14, on: third)
            try board.set(key(.folder(inner)), at: 5, on: shared)
            try board.set(key(), at: 6, on: shared)
            try board.set(key(.nextPage), at: 11, on: shared)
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

    private func doubleClick(_ model: EditorModel, _ index: Int) {
        let nonce = model.dragNonce
        #expect(model.selectGridSlot(index, nonce: nonce))
        model.browseOnDoubleClick(index, nonce: nonce)
    }

    @Test func clickSelectsAndDoubleClickFollowsOnlyOnceOnItsOriginalGrid() throws {
        try usingModel { model, setup, log in
            let nonce = model.dragNonce
            #expect(model.selectGridSlot(2, nonce: nonce))
            #expect(model.selection == 2 && model.page == setup.first && log.places.isEmpty)
            model.browseOnDoubleClick(4, nonce: nonce) // A different key.
            #expect(model.page == setup.first && log.places.isEmpty)
            model.browseOnDoubleClick(2, nonce: nonce) // Tap next wins over hold folder.
            #expect(model.page == setup.second && model.selection == 0)
            #expect(!model.selectGridSlot(2, nonce: nonce))
            #expect(model.selection == 0)
            model.select(2)
            model.browseOnDoubleClick(2, nonce: nonce) // Same position, now bound to previous.
            #expect(model.page == setup.second && log.places == [place(setup.second)])
            doubleClick(model, 2)
            #expect(model.page == setup.first && log.places.count == 2)
        }
    }

    @Test func pageKeysWrapAndOnlyDirectSavedLinksAreFollowed() throws {
        try usingModel { model, setup, log in
            for index in [3, 9, 10] { doubleClick(model, index) } // Multi-action, blank, lookalike.
            #expect(!model.selectGridSlot(99, nonce: model.dragNonce))
            #expect(model.page == setup.first && log.places.isEmpty)
            doubleClick(model, 12)
            doubleClick(model, 14)
            doubleClick(model, 13) // Ordinary tap, hold previous.
            doubleClick(model, 14)
            #expect(log.places == [place(setup.third), place(setup.first), place(setup.third), place(setup.first)])
            doubleClick(model, 7) // Finder folder on tap, internal folder on hold.
            #expect(model.navigationPlace
                == place(setup.held, [Step(page: setup.first, index: 7, longPress: true)]))
            doubleClick(model, 0)
            #expect(model.page == setup.first && model.selection == 7 && log.places.count == 6)
        }
    }

    @Test func onePageDoesNotResetSelectionOrFallThroughToTheHoldLink() throws {
        try usingModel { existing, _, log in
            var board = Board(first: [])
            let root = board.normalStart
            let folder = try board.createFolder(name: "폴더")
            var key = Entry(tile: Tile(title: "키", symbol: "star", colorIndex: 0))
            key.action = .nextPage
            key.longAction = .folder(folder)
            try board.set(key, at: 6, on: root)
            key.longAction = nil
            try board.set(key, at: 6, on: folder)
            let model = EditorModel(store: existing.store, load: { board })
            model.onBrowse = { log.places.append($0) }
            doubleClick(model, 6)
            #expect(model.page == root && model.selection == 6 && log.places.isEmpty)
            model.navigate(to: folder)
            doubleClick(model, 6)
            #expect(model.page == folder && model.selection == 6 && log.places.isEmpty)
            doubleClick(model, 0)
            #expect(model.page == root && model.selection == 6 && log.places == [place(root)])
        }
    }

    // AC-044, AC-068 · Two different routes share one unsaved folder slot.
    @Test(arguments: [true, false])
    func doubleClicksKeepDraftsAndUseTheActualRootAndReturnKey(linked: Bool) throws {
        try usingModel { model, setup, log in
            model.navigationLinked = linked
            model.select(8)
            model.draft.action = .nextPage
            doubleClick(model, 8)
            #expect(model.page == setup.first && model.isDirty && log.places.isEmpty)
            doubleClick(model, 1)
            model.select(11)
            model.draft.title = "수정 중"
            model.draft.symbol = "heart.fill"
            model.draft.action = .previousPage
            let draft = model.draft
            doubleClick(model, 0)
            #expect(model.page == setup.first && model.selection == 1)
            doubleClick(model, 4)
            doubleClick(model, 7)
            model.select(11)
            #expect(model.isDirty && model.draft == draft && model.draftEntries.count == 2)
            doubleClick(model, 5)
            doubleClick(model, 0)
            #expect(model.page == setup.shared && model.selection == 5)
            doubleClick(model, 0)
            #expect(model.page == setup.second && model.selection == 7)
            doubleClick(model, 7)
            doubleClick(model, 11)
            #expect(model.page == setup.third && !model.canGoBack)
            let first = Step(page: setup.first, index: 1, longPress: false)
            let second = Step(page: setup.second, index: 7, longPress: false)
            let nested = Step(page: setup.shared, index: 5, longPress: false)
            let moves = [
                place(setup.shared, [first]), place(setup.first), place(setup.second),
                place(setup.shared, [second]), place(setup.inner, [second, nested]),
                place(setup.shared, [second]), place(setup.second), place(setup.shared, [second]), place(setup.third)
            ]
            #expect(log.places == (linked ? moves : []))
            #expect(model.draftEntries.count == 2 && model.layout == setup.board)
            let saved = try model.store.load()
            #expect(saved == setup.board)
            model.undo()
            #expect(model.page == setup.shared && model.selection == 11 && model.draft.action == .nextPage)
            #expect(model.draft.title == draft.title && model.draft.symbol == draft.symbol)
            model.redo()
            #expect(model.draft == draft && model.isDirty)
            #expect(log.places == (linked ? moves : []))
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
            doubleClick(model, 1)
            #expect(model.page == setup.first)
            model.follow(1) // Preview uses its own single-click path.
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
            doubleClick(model, 5)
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

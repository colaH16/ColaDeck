import AppKit
import DeckCore
import Testing
@testable import ColaDeck

// AC-044, AC-068. The only simulated input is the editor's own binding.
@MainActor
struct NavigationInputTests {
    private typealias Place = DeviceScreen.Place

    private final class Input {
        var state = NavigationInput.idle
        var finished = 0
        var sent: [Place] = []
    }

    private func usingModel(_ check: (EditorModel, Input, Place, Place, Place) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        var board = Board(first: [])
        let first = board.normalStart
        let second = try board.addPage()
        let third = try board.addPage()
        let folder = try board.createFolder(name: "공용")
        var key = Entry(tile: Tile(title: "공용", symbol: "folder", colorIndex: 0))
        key.action = .folder(folder)
        try board.set(key, at: 1, on: first)
        try board.set(key, at: 2, on: second)
        try store.save(board)
        let model = EditorModel(store: store)
        let input = Input()
        model.onBrowse = { input.sent.append($0) }
        model.navigationInput = { input.state }
        func place(_ page: UUID) -> Place { Place(session: .unlocked, page: page, path: []) }
        try check(model, input, place(first), place(second), place(third))
    }

    @Test func cursorFinishesAtSourceAndLateTextNeverFollowsToDestination() throws {
        try usingModel { model, input, first, second, _ in
            model.select(3)
            let scope = model.modeScope
            input.state = .text
            model.finishTextInput = { [weak model] in
                input.finished += 1
                model?.typeCaption("마지막", into: \.title, session: nil, scope: scope)
                input.state = .idle
                return true
            }
            model.receiveDevicePlace(first)
            #expect(input.finished == 0)
            model.receiveDevicePlace(second)
            #expect(model.page == second.page && input.finished == 1 && model.navigationPause == nil)
            model.typeCaption("늦게 도착", into: \.title, session: nil, scope: scope)
            #expect(!model.isDirty && model.draft.title.isEmpty && input.sent.isEmpty)
            model.receiveDevicePlace(first)
            model.select(3)
            #expect(model.isDirty && model.draft.title == "마지막" && model.draftEntries.count == 1)
            let saved = try model.store.load()
            #expect(saved == model.layout)
            #expect(model.slots[3] == nil)
        }
    }

    @Test func compositionUsesOnlyTheLiveLocationOnceTheLastCharacterIsCommitted() throws {
        try usingModel { model, input, first, second, third in
            input.state = .composing
            model.finishTextInput = { [weak model] in
                input.finished += 1
                model?.typeCaption("한글", into: \.subtitle, session: nil)
                input.state = .idle
                return true
            }
            model.receiveDevicePlace(second)
            model.receiveDevicePlace(third)
            #expect(model.navigationPause == .composition && model.needsDeviceLocation)
            #expect(model.navigationPlace == first && input.finished == 0)
            input.state = .text
            model.resumeNavigation { model.receiveDevicePlace(second) }
            model.resumeNavigation { Issue.record("Already followed the latest location") }
            #expect(model.navigationPlace == second && input.finished == 1 && input.sent.isEmpty)
            #expect(!model.isDirty && !model.needsDeviceLocation)
            model.receiveDevicePlace(first)
            #expect(model.draft.subtitle == "한글" && model.draftEntries.count == 1)
        }
    }

    @Test func manualPagesAndGridLinksWaitForTheOriginalBinding() throws {
        try usingModel { model, input, first, second, _ in
            model.select(3)
            input.state = .composing
            let nonce = model.dragNonce
            #expect(!model.selectGridSlot(1, nonce: nonce))
            model.browseOnDoubleClick(1, nonce: nonce)
            #expect(model.selection == 3 && model.navigationPlace == first && input.sent.isEmpty)
            model.draft.title = "키 이름"
            input.state = .idle
            model.resumeNavigation { Issue.record("Manual navigation must not query a device") }
            #expect(model.canGoBack && input.sent.count == 1)
            model.select(4)
            input.state = .composing
            model.goBack()
            #expect(model.canGoBack && model.navigationPause == .composition)
            model.draft.symbol = "star"
            input.state = .idle
            model.resumeNavigation {}
            #expect(model.selection == 1 && model.navigationPlace == first)
            input.state = .composing
            model.cyclePage(forward: true)
            #expect(model.navigationPlace == first)
            input.state = .idle
            model.resumeNavigation {}
            #expect(model.navigationPlace == second && input.sent.count == 3)
            model.follow(2)
            model.select(4)
            #expect(model.draft.symbol == "star" && model.isDirty && model.draftEntries.count == 2)
            model.undo()
            #expect(!model.isDirty && model.draftEntries.count == 1)
            model.undo()
            #expect(model.navigationPlace == first && model.selection == 3 && !model.hasUnsavedInput)
            let saved = try model.store.load()
            #expect(saved == model.layout)
        }
    }

    @Test func compositionThatRestartsDuringRefreshWaitsAgain() throws {
        try usingModel { model, input, first, second, third in
            input.state = .composing
            model.receiveDevicePlace(second)
            input.state = .idle
            #expect(model.navigationInput() != .composing)
            let selected = model.resumeNavigation {
                input.state = .composing
                model.receiveDevicePlace(second)
            }
            #expect(!selected && model.navigationPause == .composition && model.navigationPlace == first)
            model.draft.title = "한글"
            input.state = .idle
            let moved = model.resumeNavigation { model.receiveDevicePlace(third) }
            #expect(!moved && model.navigationPlace == third && model.navigationPause == nil)
            model.receiveDevicePlace(first)
            #expect(model.draft.title == "한글" && input.sent.isEmpty)
        }
    }

    @Test func anUnchangedDeviceReportKeepsAManualRequestAndOnlySelectionTakesFocus() throws {
        try usingModel { model, input, first, second, _ in
            input.state = .composing
            model.cyclePage(forward: true)
            model.receiveDevicePlace(first)
            #expect(model.navigationPause == .composition && !model.needsDeviceLocation)
            input.state = .idle
            let pageFocus = model.resumeNavigation { Issue.record("Manual page move was replaced") }
            #expect(!pageFocus && input.sent == [second] && model.navigationPlace == second)
            input.state = .composing
            #expect(!model.selectGridSlot(2, nonce: model.dragNonce))
            model.receiveDevicePlace(second)
            #expect(model.pendingGridSelection == 2)
            input.state = .idle
            let gridFocus = model.resumeNavigation { Issue.record("Manual selection was replaced") }
            #expect(gridFocus && model.selection == 2 && model.navigationPause == nil)
            #expect(!model.resumeNavigation(refreshDevice: {}))
        }
    }

    @Test func aSingleClickCannotOverrideAPendingDeviceMoveButADoubleClickCan() throws {
        try usingModel { model, input, first, second, _ in
            input.state = .composing
            model.receiveDevicePlace(second)
            #expect(!model.selectGridSlot(1, nonce: model.dragNonce))
            #expect(model.pendingGridSelection == 1 && model.needsDeviceLocation)
            input.state = .idle
            let gridFocus = model.resumeNavigation { model.receiveDevicePlace(second) }
            #expect(!gridFocus && model.navigationPlace == second && model.selection == 0)
            #expect(model.pendingGridSelection == nil && model.navigationPause == nil)

            input.state = .composing
            model.receiveDevicePlace(first)
            let nonce = model.dragNonce
            #expect(!model.selectGridSlot(2, nonce: nonce))
            model.browseOnDoubleClick(2, nonce: nonce)
            #expect(!model.needsDeviceLocation && model.navigationPause == .composition)
            input.state = .idle
            model.resumeNavigation { Issue.record("Explicit navigation supersedes the old device move") }
            #expect(model.canGoBack && input.sent.count == 1)
            model.goBack()
            #expect(model.navigationPlace == second && model.selection == 2)
        }
    }

    @Test func aDeviceRoundTripLeavesTheDeferredClickOnItsOriginalGrid() throws {
        try usingModel { model, input, first, second, _ in
            input.state = .composing
            model.receiveDevicePlace(second)
            #expect(!model.selectGridSlot(1, nonce: model.dragNonce))
            input.state = .idle
            let gridFocus = model.resumeNavigation { model.receiveDevicePlace(first) }
            #expect(gridFocus && model.navigationPlace == first && model.selection == 1)
            #expect(!model.needsDeviceLocation && model.navigationPause == nil && input.sent.isEmpty)
        }
    }

    @Test func everyBlockMustEndAndARefusedCommitKeepsTheInitialKey() throws {
        try usingModel { model, input, first, second, third in
            let menu = NSObject()
            model.trackNavigationMenu(menu, active: true)
            model.receiveDevicePlace(second)
            #expect(model.navigationPause == .menu)
            model.trackNavigationMenu(menu, active: false)
            model.isEditingNavigationTarget = { true }
            model.resumeNavigation { model.receiveDevicePlace(third) }
            #expect(model.navigationPause == .sheet)
            model.isEditingNavigationTarget = { false }
            model.setIncomplete(true)
            model.resumeNavigation { model.receiveDevicePlace(third) }
            #expect(model.navigationPause == .action)
            model.setIncomplete(false)
            input.state = .recording
            model.resumeNavigation { model.receiveDevicePlace(third) }
            #expect(model.navigationPause == .recording)
            input.state = .text
            model.finishTextInput = { false }
            model.resumeNavigation { model.receiveDevicePlace(third) }
            #expect(model.navigationPause == .text && model.navigationPlace == first)
            input.state = .idle
            model.resumeNavigation { model.receiveDevicePlace(second) }
            #expect(model.navigationPlace == second && model.navigationPause == nil && input.sent.isEmpty)
        }
    }

    @Test func unlinkedPageTurnsLeaveLocalCompositionAloneButSessionBreaksStillCancelIt() throws {
        try usingModel { model, input, first, second, _ in
            model.navigationLinked = false
            input.state = .composing
            #expect(!model.selectGridSlot(1, nonce: model.dragNonce))
            model.deviceDidBrowse {
                Issue.record("An unlinked page turn must not request a refresh")
                model.receiveDevicePlace(nil)
            }
            model.receiveDevicePlace(second)
            #expect(model.navigationPause == .composition && model.pendingGridSelection == 1)
            input.state = .idle
            let focus = model.resumeNavigation { Issue.record("Local selection must not query the device") }
            #expect(focus && model.navigationPlace == first && model.selection == 1 && input.sent.isEmpty)

            input.state = .composing
            model.cyclePage(forward: true)
            model.receiveDevicePlace(nil)
            #expect(model.navigationPause == nil)
            model.cyclePage(forward: true)
            model.receiveDevicePlace(Place(session: .locked, page: second.page, path: []))
            #expect(model.navigationPause == nil)
            input.state = .idle
            model.navigationLinked = true
            model.deviceDidBrowse { model.receiveDevicePlace(second) }
            #expect(model.navigationPlace == second && input.sent.isEmpty)
        }
    }

    @Test func disconnectionLockAndUnlinkDiscardBothKindsOfPendingMove() throws {
        try usingModel { model, input, first, second, _ in
            input.state = .composing
            for direct in [true, false] {
                for interruption in 0..<4 {
                    if direct { model.cyclePage(forward: true) } else { model.receiveDevicePlace(second) }
                    #expect(model.navigationPause == .composition)
                    switch interruption {
                    case 0: model.receiveDevicePlace(nil)
                    case 1: model.receiveDevicePlace(Place(session: .locked, page: second.page, path: []))
                    case 2:
                        model.navigationLinked = false
                        model.navigationLinked = true
                    default:
                        model.activeProfile = .locked
                        model.activeProfile = .normal
                    }
                    #expect(model.navigationPause == nil)
                    model.resumeNavigation { Issue.record("Cancelled request must not run") }
                    #expect(model.navigationPlace == first && input.sent.isEmpty)
                }
            }
        }
    }

    @Test func textAndRecorderKeepTheirOwnShortcuts() {
        let text = NSTextView()
        #expect(NavigationInput(text) == .text && HistoryKeysView.yields(to: text))
        let recorder = ShortcutFieldView(session: ShortcutSession(isUnlocked: { true }))
        #expect(NavigationInput(recorder) == .recording && HistoryKeysView.yields(to: recorder))
        #expect(NavigationInput(nil) == .idle && !HistoryKeysView.yields(to: nil))
    }
}

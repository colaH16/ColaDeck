import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Editing AI usage displays and refresh actions. Uses temporary boards only, and never reads an account.
@MainActor
struct QuotaEditorTests {
    private let mute = KeyAction.discord(DiscordBinding(.mute))
    private let usage = QuotaPresentation(account: "Max", primary: "5h 80%", countdown: "3시간 25분",
                                          secondary: "주84% 4일", note: nil, detail: "Claude Max 사용량")

    private func usingStore(allowingExposure: Bool = false, _ check: (EditorModel, BoardStore) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BoardStore(url: folder.appending(path: "board.json"))
        try store.save(Board(first: []))
        try check(EditorModel(store: store, confirmPageExposure: { _ in allowingExposure }), store)
    }

    private func refresh(_ target: QuotaTarget, allowLocked: Bool = false) -> KeyAction {
        .quota(QuotaBinding(target, allowLocked: allowLocked))
    }

    /// A visible key that refreshes one account with each gesture, both allowed while locked.
    private func enterPermittedKey(in model: EditorModel) {
        model.draft.title = "내 키"
        model.draft.visible = true
        model.chooseQuota(.claudeMax, longPress: false)
        model.chooseQuota(.codex, longPress: true)
        model.setQuotaLocked(true, longPress: false)
        model.setQuotaLocked(true, longPress: true)
        #expect(model.draft.action == refresh(.claudeMax, allowLocked: true))
        #expect(model.draft.longAction == refresh(.codex, allowLocked: true))
    }

    /// A saved key that turns pages and shows one account, also while locked.
    private func saveLockedUsageKey(in model: EditorModel) throws {
        model.draft.title = "내 키"
        model.draft.visible = true
        model.draft.action = .nextPage
        model.draft.longAction = .previousPage
        model.chooseServiceDisplay(.codex)
        model.setServiceLocked(true)
        model.saveDraft()
        let saved = try #require(model.selectedEntry)
        #expect(!model.isDirty && saved.serviceDisplay == .codex && saved.serviceLocked == true)
    }

    /// Updates the mark that blocks saving, as the inspector does after every change.
    private func syncInspector(_ model: EditorModel, _ modeSwitch: InputModeSwitch) {
        model.setIncomplete(modeSwitch.isUnfinished(for: model.draft))
    }

    // MARK: Display

    @Test func usageIsChosenLikeAnyOtherState() throws {
        try usingStore { model, store in
            model.draft.title = "내 키"
            model.draft.subtitle = "둘째 줄"
            model.draft.action = .nextPage
            model.chooseInformation(.aiUsage, server: nil)
            #expect(model.draft.serviceDisplay == .claudeMax && model.draft.displayInformation == .aiUsage)
            model.chooseServiceDisplay(.codex)
            model.saveDraft()
            let saved = try #require(try store.load().slots(model.page)[0])
            #expect(saved.serviceDisplay == .codex && saved.serviceLocked != true && saved.action == .nextPage)
            #expect(saved.tile.title == "내 키" && saved.tile.subtitle == "둘째 줄")
        }
    }

    @Test func usageStartsWithTheAccountOfTheAction() throws {
        try usingStore { model, _ in
            model.chooseQuota(.claudePro, longPress: false)
            model.chooseStaticDisplay()
            model.chooseInformation(.aiUsage, server: nil)
            #expect(model.draft.serviceDisplay == .claudePro)
        }
    }

    // MARK: Action

    // AC-047
    @Test(arguments: [false, true], QuotaTarget.allCases)
    func refreshWaitsForAnExplicitAccount(longPress: Bool, target: QuotaTarget) throws {
        try usingStore { model, store in
            let before = model.draft
            var modeSwitch = InputModeSwitch()
            model.chooseInput(.press, with: &modeSwitch)
            model.openQuota(longPress: longPress, with: &modeSwitch)
            #expect(model.draft == before && !model.isDirty)
            #expect(modeSwitch.service(longPress: longPress) == .quota)
            #expect(modeSwitch.awaitsTarget(in: model.draft, longPress: longPress))
            #expect(!modeSwitch.awaitsTarget(in: model.draft, longPress: !longPress))
            #expect(model.needsReview && !model.saveAll())
            #expect(try store.load().slots(model.page)[0] == nil)

            model.chooseQuota(target, longPress: longPress)
            syncInspector(model, modeSwitch)
            #expect(!modeSwitch.isUnfinished(for: model.draft))
            #expect(model.draft.boundAction(longPress: longPress) == refresh(target))
            #expect(model.draft.boundAction(longPress: !longPress) == nil)
            #expect(model.draft.title == target.suggestedTitle && !model.draft.serviceLocked)
            #expect(model.draft.effectiveService == ServiceDisplay.suggested(for: refresh(target)))
            model.saveDraft()
            let saved = try #require(try store.load().slots(model.page)[0])
            #expect((longPress ? saved.longAction : saved.action) == refresh(target))
        }
    }

    // AC-047
    @Test(arguments: [false, true])
    func openedRefreshKeepsTheKeyAndBlocksEverySave(longPress: Bool) throws {
        try usingStore { model, store in
            try saveLockedUsageKey(in: model)
            model.select(3)
            model.draft.title = "다른 키"
            model.select(0)
            let session = EditorSession(), before = model.draft, board = try store.load()

            model.openQuota(longPress: longPress, with: &session.modeSwitch)
            #expect(model.draft == before && !model.isDirty && session.isUnfinished(in: model))
            #expect(!model.saveAll())
            model.draft.title = "새 이름"
            let edited = model.draft
            model.saveDraft()
            #expect(!model.saveAll())
            #expect(try store.load() == board)
            #expect(model.draft == edited && model.unsavedLocations.count == 2)

            // Cancelling only drops the selection.
            session.cancelSelection(in: model)
            #expect(model.draft == edited && !session.isUnfinished(in: model))
            #expect(model.saveAll())
            let slots = try store.load().slots(model.page)
            let saved = try #require(slots[0])
            #expect(saved.tile.title == "새 이름" && slots[3]?.tile.title == "다른 키")
            #expect(saved.action == .nextPage && saved.longAction == .previousPage)
            #expect(saved.visible && saved.serviceDisplay == .codex && saved.serviceLocked == true)
        }
    }

    // AC-047
    @Test func undoCancelsAnOpenedRefresh() throws {
        try usingStore { model, store in
            try saveLockedUsageKey(in: model)
            let session = EditorSession(), before = model.draft, board = try store.load()
            model.openQuota(longPress: false, with: &session.modeSwitch)
            #expect(session.perform(.undo, in: model))
            #expect(model.draft == before && !model.needsReview && !session.isUnfinished(in: model))
            #expect(try store.load() == board)
        }
    }

    // AC-047
    @Test func chosenAccountReplacesOnlyItsGesture() throws {
        try usingStore { model, _ in
            try saveLockedUsageKey(in: model)
            var modeSwitch = InputModeSwitch()
            model.openQuota(longPress: false, with: &modeSwitch)
            model.chooseQuota(.all, longPress: false)
            #expect(model.draft.action == refresh(.all) && model.draft.longAction == .previousPage)
            #expect(model.draft.title == "내 키" && model.draft.visible)
            #expect(model.draft.serviceDisplay == .codex && model.draft.serviceLocked)
        }
    }

    // AC-047
    @Test func bothGesturesNeedTheirOwnAccount() throws {
        try usingStore { model, store in
            var modeSwitch = InputModeSwitch()
            model.openQuota(longPress: false, with: &modeSwitch)
            model.openQuota(longPress: true, with: &modeSwitch)
            model.chooseQuota(.codex, longPress: false)
            syncInspector(model, modeSwitch)
            #expect(!modeSwitch.awaitsTarget(in: model.draft, longPress: false))
            #expect(modeSwitch.awaitsTarget(in: model.draft, longPress: true) && model.draft.longAction == nil)

            // Opening the finished gesture again does not unblock the other one.
            model.openQuota(longPress: false, with: &modeSwitch)
            model.saveDraft()
            #expect(!model.saveAll())
            #expect(try store.load().slots(model.page)[0] == nil)

            model.chooseQuota(.all, longPress: true)
            syncInspector(model, modeSwitch)
            model.saveDraft()
            let saved = try #require(try store.load().slots(model.page)[0])
            #expect(saved.action == refresh(.codex) && saved.longAction == refresh(.all))
        }
    }

    // AC-047
    @Test func shownAccountIsNeverAssigned() throws {
        try usingStore { model, store in
            model.draft.title = "내 키"
            model.chooseInformation(.aiUsage, server: nil)
            model.chooseServiceDisplay(.codex)
            let session = EditorSession(), before = model.draft
            for longPress in [false, true] {
                model.chooseInput(.press, with: &session.modeSwitch)
                model.openQuota(longPress: longPress, with: &session.modeSwitch)
                #expect(model.draft == before && session.isUnfinished(in: model))
                session.cancelSelection(in: model)
            }
            model.saveDraft()
            let saved = try #require(try store.load().slots(model.page)[0])
            #expect(saved.serviceDisplay == .codex && saved.action == nil && saved.longAction == nil)
        }
    }

    // AC-047
    @Test(arguments: QuotaTarget.allCases)
    func savedAccountStaysWhenReopened(target: QuotaTarget) throws {
        try usingStore { model, store in
            model.draft.title = "내 키"
            model.draft.visible = true
            for longPress in [false, true] {
                model.chooseQuota(target, longPress: longPress)
                model.setQuotaLocked(true, longPress: longPress)
            }
            model.saveDraft()

            let reopened = EditorModel(store: store)
            var modeSwitch = InputModeSwitch()
            for longPress in [false, true] {
                reopened.openQuota(longPress: longPress, with: &modeSwitch)
                reopened.chooseQuota(target, longPress: longPress)
                #expect(reopened.draft.boundAction(longPress: longPress) == refresh(target, allowLocked: true))
            }
            #expect(modeSwitch == InputModeSwitch() && !reopened.needsReview)

            let other = try #require(QuotaTarget.allCases.first { $0 != target })
            reopened.chooseQuota(other, longPress: false)
            #expect(reopened.draft.action == refresh(other)) // Without the permission of the previous one.
            #expect(reopened.draft.longAction == refresh(target, allowLocked: true))
        }
    }

    // AC-047
    @Test func holdKeyNeverWaitsForALongRefresh() throws {
        try usingStore { model, _ in
            model.draft.action = .discord(DiscordBinding(.talk))
            let before = model.draft
            var modeSwitch = InputModeSwitch()
            model.openQuota(longPress: true, with: &modeSwitch)
            #expect(modeSwitch == InputModeSwitch() && model.draft == before)
        }
    }

    @Test func reopeningTheRefreshKeepsIt() throws {
        try usingStore { model, _ in
            enterPermittedKey(in: model)
            let before = model.draft
            var modeSwitch = InputModeSwitch()
            model.chooseService(.obs, longPress: false, with: &modeSwitch)
            #expect(modeSwitch.awaitsTarget(in: model.draft, longPress: false))
            model.openQuota(longPress: false, with: &modeSwitch)
            #expect(modeSwitch == InputModeSwitch() && model.draft == before)
            model.chooseQuota(.claudeMax, longPress: false)
            #expect(model.draft == before)
        }
    }

    @Test func suggestionsFollowTheAccountButChoicesStay() throws {
        try usingStore { model, _ in
            model.chooseQuota(.claudeMax, longPress: false)
            model.chooseQuota(.codex, longPress: false)
            #expect(model.draft.title == QuotaTarget.codex.suggestedTitle && model.draft.serviceDisplay == .codex)
            model.chooseQuota(.all, longPress: false)
            #expect(model.draft.title == QuotaTarget.all.suggestedTitle && model.draft.effectiveService == nil)
        }
        for service in [ServiceDisplay.fixed, .recording, .claudePro] {
            try usingStore { model, _ in
                model.draft.title = "내 키"
                model.draft.symbol = "heart.fill"
                model.chooseServiceDisplay(service)
                for target in QuotaTarget.allCases {
                    model.chooseQuota(target, longPress: false)
                    #expect(model.draft.action == refresh(target) && model.draft.serviceDisplay == service)
                    #expect(model.draft.title == "내 키" && model.draft.symbol == "heart.fill")
                }
            }
        }
    }

    @Test func holdKeyTakesNoRefreshAsLongPress() {
        var draft = TileDraft.blank
        draft.action = .discord(DiscordBinding(.talk))
        let accepted = draft.chooseQuota(.codex, longPress: true)
        #expect(!accepted && draft.longAction == nil)
    }

    @Test func refreshIsNamedWithItsAccount() throws {
        #expect(Set(QuotaTarget.allCases.map(\.refreshTitle)).count == QuotaTarget.allCases.count)
        #expect(QuotaTarget.allCases.allSatisfy { $0.suggestedTitle.count <= DeckSpec.maxTitleLength })

        var board = Board(first: [])
        board.usesCommonTiming = false
        var next = board
        next.usesCommonTiming = true
        var entry = Entry(tile: Tile(title: "키", symbol: "star.fill", colorIndex: 0))
        entry.longAction = refresh(.all)
        try next.set(entry, at: 0, on: next.normalStart)
        let text = TimingComparison.text(board: board, saving: next, at: 0, on: board.normalStart)
        #expect(text.contains(QuotaTarget.all.refreshTitle))
    }

    // MARK: Lock permission

    @Test func eachGestureHasItsOwnPermission() throws {
        try usingStore { model, store in
            model.draft.title = "내 키"
            model.chooseQuota(.claudeMax, longPress: false)
            model.chooseQuota(.codex, longPress: true)
            model.setQuotaLocked(true, longPress: false) // The key is hidden while locked.
            #expect(model.draft.action == refresh(.claudeMax))

            model.draft.visible = true
            model.setQuotaLocked(true, longPress: true)
            #expect(model.draft.action == refresh(.claudeMax))
            #expect(model.draft.longAction == refresh(.codex, allowLocked: true))
            #expect(!model.draft.serviceLocked) // Refreshing does not show anything.
            model.saveDraft()
            let saved = try #require(try store.load().slots(model.page)[0])
            #expect(saved.action == refresh(.claudeMax) && saved.longAction == refresh(.codex, allowLocked: true))
            #expect(saved.serviceLocked != true)

            model.setQuotaLocked(false, longPress: true)
            model.setServiceLocked(true) // Showing does not permit a refresh either.
            #expect(model.draft.serviceLocked && model.draft.action == refresh(.claudeMax))
            #expect(model.draft.longAction == refresh(.codex))
        }
    }

    @Test func permissionEndsWithItsAccountAndVisibility() throws {
        try usingStore { model, _ in
            enterPermittedKey(in: model)
            model.saveDraft()
            model.chooseQuota(.all, longPress: false)
            #expect(model.draft.action == refresh(.all))
            #expect(model.draft.longAction == refresh(.codex, allowLocked: true)) // The other gesture keeps its own.
            model.chooseQuota(.claudeMax, longPress: false)
            #expect(model.draft.action == refresh(.claudeMax))

            // Account and permission never arrive together.
            model.draft.action = refresh(.claudePro, allowLocked: true)
            #expect(model.draft.action == refresh(.claudePro))

            model.revertDraft()
            model.draft.visible = false
            model.draft.visible = true
            #expect(model.draft.action == refresh(.claudeMax) && model.draft.longAction == refresh(.codex))
        }
    }

    @Test func readOnlyAndBackRestoresPermissionsOnlyIfNothingWasHidden() throws {
        for isHidden in [false, true] {
            try usingStore { model, _ in
                enterPermittedKey(in: model)
                let before = model.draft
                var modeSwitch = InputModeSwitch()
                model.chooseInput(.readOnly, with: &modeSwitch)
                #expect(model.draft.action == nil && model.draft.longAction == nil)
                if isHidden {
                    model.draft.visible = false
                    model.draft.visible = true
                }
                model.chooseInput(.press, with: &modeSwitch)
                if isHidden {
                    #expect(model.draft.action == refresh(.claudeMax) && model.draft.longAction == refresh(.codex))
                } else {
                    #expect(model.draft == before)
                }
            }
        }
    }

    @Test func lockedPreviewChangesNothing() throws {
        try usingStore(allowingExposure: true) { model, _ in
            enterPermittedKey(in: model)
            model.saveDraft()
            #expect(model.setPageLocked(model.page, enabled: true))
            model.activeProfile = .locked
            #expect(model.selectedEntry?.action != nil)
            let before = model.draft
            var modeSwitch = InputModeSwitch()
            model.openQuota(longPress: false, with: &modeSwitch)
            model.chooseQuota(.all, longPress: false)
            model.setQuotaLocked(false, longPress: false)
            #expect(model.draft == before && modeSwitch == InputModeSwitch())
        }
    }

    // MARK: Preview

    @Test func lockedPreviewNeedsAChosenAndPermittedDisplay() {
        var entry = Entry(tile: Tile(title: "키", symbol: "star.fill", colorIndex: 0), visible: true)
        entry.action = refresh(.claudeMax, allowLocked: true)
        #expect(entry.followsService && entry.previewQuota(locked: false) == .claudeMax)
        #expect(entry.previewQuota(locked: true) == nil) // Only follows the action.
        entry.serviceDisplay = .codex
        #expect(entry.previewQuota(locked: false) == .codex && entry.previewQuota(locked: true) == nil)
        entry.serviceLocked = true
        #expect(entry.previewQuota(locked: true) == .codex)
        entry.visible = false
        #expect(entry.previewQuota(locked: true) == nil)

        for service in [ServiceDisplay.fixed, .microphone] {
            entry.serviceDisplay = service
            #expect(entry.previewQuota(locked: false) == nil)
        }
        entry.serviceDisplay = nil
        entry.action = refresh(.all)
        #expect(!entry.followsService && entry.previewQuota(locked: false) == nil)
    }

    @Test func usageGivesWayToWarnings() {
        let entry = Entry(tile: Tile(title: "내 키", symbol: "star.fill", colorIndex: 0))
        let shown = KeyPreview(entry, face: (entry.tile, nil), quota: usage)
        #expect(shown.quota == usage && shown.title == "내 키")
        #expect(shown.accessibilityText == "내 키, Claude Max 사용량")
        #expect(KeyPreview(entry, face: (entry.tile, "연결 안 됨"), quota: usage).quota == nil)

        var warning = entry.tile
        warning.title = "마이크"
        #expect(KeyPreview(entry, face: (warning, nil), quota: usage).quota == nil)
    }
}

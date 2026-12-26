import DeckCore
import Foundation
import Testing
@testable import ColaDeck

private let mute = KeyAction.discord(DiscordBinding(.mute))
private let deafen = KeyAction.discord(DiscordBinding(.deafen))
private let talk = KeyAction.discord(DiscordBinding(.talk))

/// Which Discord or OBS state a key shows after edits, and the second caption. Uses temporary files only.
@MainActor
struct ServiceDraftTests {
    private let server = UUID()
    private var sensor: KeyDisplay { KeyDisplay(kind: .sensor, serverID: server, entityID: "sensor.room") }

    /// Opens a board whose first key has the given actions and, as in old files, no chosen state.
    private func using(
        tap: KeyAction? = nil, long: KeyAction? = nil, visible: Bool = false, allowingExposure: Bool = false,
        _ check: (EditorModel, BoardStore) throws -> Void
    ) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BoardStore(url: folder.appending(path: "board.json"))
        var board = Board(first: [])
        if tap != nil || long != nil {
            var entry = Entry(tile: Tile(title: "내 키", symbol: "heart.fill", colorIndex: 2), visible: visible)
            entry.action = tap
            entry.longAction = long
            try board.set(entry, at: 0, on: board.normalStart)
        }
        try store.save(board)
        try check(EditorModel(store: store, confirmPageExposure: { _ in allowingExposure }), store)
    }

    private func bind(_ model: EditorModel, _ action: KeyAction?, long: Bool = false) {
        var draft = model.draft
        draft.bind(action, longPress: long)
        if draft.trimmedTitle.isEmpty { draft.title = "내 키" }
        model.draft = draft
    }

    private func stored(_ store: BoardStore, at index: Int = 0) throws -> Entry {
        let board = try store.load()
        return try #require(board.slots(board.normalStart)[index])
    }

    // MARK: First action

    @Test func firstLiveActionBringsItsState() throws {
        let cases: [(KeyAction, Bool, ServiceDisplay)] = [
            (mute, false, .microphone), (talk, false, .microphone), (deafen, false, .deafen),
            (.obs(.record), false, .recording), (.obs(.buffer), false, .replay),
            (mute, true, .microphone), (.obs(.record), true, .recording)
        ]
        for (action, long, service) in cases {
            try using { model, store in
                bind(model, action, long: long)
                #expect(model.draft.serviceDisplay == service && !model.draft.showStatus && !model.draft.serviceLocked)
                model.saveDraft()
                let entry = try stored(store)
                #expect(entry.serviceDisplay == service && entry.effectiveService == service)
                #expect(entry.showStatus == false && entry.serviceLocked != true)
                #expect(!model.isDirty && model.draft == TileDraft(entry: entry))
            }
        }
    }

    @Test func otherActionsBringNoState() throws {
        for action in [KeyAction.obs(.launch), .nextPage, .ha(HABinding(serverID: server, entityID: "light.a"))] {
            try using { model, store in
                bind(model, action)
                model.saveDraft()
                let entry = try stored(store)
                #expect(entry.serviceDisplay == nil && entry.showStatus == nil && entry.serviceLocked == nil)
            }
        }
    }

    // AC-047
    @Test func firstLiveActionOfASavedKeyLeavesItStatic() throws {
        try using(tap: .nextPage) { model, _ in
            bind(model, mute)
            #expect(model.draft.serviceDisplay == .fixed && model.draft.effectiveService == nil)
            bind(model, .nextPage)
            #expect(model.draft.showStatus && !model.isDirty)
        }
    }

    @Test func unsavedDefaultFollowsItsAction() throws {
        try using { model, store in
            bind(model, mute)
            bind(model, .obs(.record))
            #expect(model.draft.serviceDisplay == .recording && !model.draft.showStatus)
            model.draft.showStatus = true
            bind(model, deafen)
            #expect(model.draft.serviceDisplay == .deafen && model.draft.showStatus)
            bind(model, nil)
            #expect(model.draft.serviceDisplay == nil && model.draft.effectiveService == nil)

            bind(model, mute, long: true)
            bind(model, .nextPage)
            #expect(model.draft.serviceDisplay == .microphone) // Its action is still there.
            model.saveDraft()
            bind(model, nil, long: true)
            #expect(model.draft.serviceDisplay == .microphone) // Saved, so it no longer follows.
            let entry = try stored(store)
            #expect(entry.serviceDisplay == .microphone)
        }
    }

    @Test func firstLiveLongPressNextToAStaticTapBringsItsState() throws {
        for tap in [KeyAction.nextPage, .obs(.launch), .ha(HABinding(serverID: server, entityID: "light.a"))] {
            // AC-047. Only a new key takes a state from its input.
            try using { model, store in
                bind(model, tap)
                model.draft.visible = true
                bind(model, mute, long: true)
                #expect(model.draft.serviceDisplay == .microphone && !model.draft.showStatus)
                #expect(!model.draft.serviceLocked && model.draft.visible)
                bind(model, .obs(.record), long: true)
                #expect(model.draft.serviceDisplay == .recording) // Still only a default.
                bind(model, .previousPage, long: true)
                #expect(model.draft.serviceDisplay == nil && model.draft.showStatus)

                bind(model, mute, long: true)
                model.draft.title = "새 이름"
                #expect(model.draft.serviceDisplay == .microphone)
                model.setServiceLocked(true) // Has to be given separately.
                #expect(model.draft.serviceLocked)
                model.setServiceLocked(false)
                model.saveDraft()
                if model.timingComparison != nil { model.confirmTimingChange() }
                let entry = try stored(store)
                #expect(entry.action == tap && entry.longAction == mute)
                #expect(entry.serviceDisplay == .microphone && entry.serviceLocked != true)
            }
        }
    }

    @Test func firstLiveLongPressOfAPageKeyBringsItsState() throws {
        try using { model, _ in
            model.chooseKind(.next)
            bind(model, mute, long: true)
            #expect(model.draft.kind == .regular && model.draft.action == .nextPage)
            #expect(model.draft.serviceDisplay == .microphone && !model.draft.serviceLocked)
        }
    }

    @Test func liveLongPressKeepsAnEarlierDisplay() throws {
        for service in [ServiceDisplay.fixed, .deafen] {
            try using(tap: .nextPage) { model, _ in
                model.chooseServiceDisplay(service)
                bind(model, mute, long: true)
                #expect(model.draft.serviceDisplay == service)
            }
        }
        try using(tap: .nextPage) { model, _ in
            model.draft.display = sensor
            bind(model, mute, long: true)
            #expect(model.draft.display == sensor && model.draft.serviceDisplay == nil)
        }
        // An older key that was static with a live long press stays static.
        try using(tap: .nextPage, long: mute) { model, _ in
            model.draft.title = "새 이름"
            #expect(model.draft.serviceDisplay == nil)
            bind(model, .obs(.record), long: true)
            #expect(model.draft.effectiveService == nil)
            bind(model, nil, long: true)
            bind(model, mute, long: true)
            #expect(model.draft.effectiveService == nil && model.draft.showStatus)
        }
    }

    // MARK: Chosen state

    @Test func chosenDisplaySurvivesRebinding() throws {
        for service in [ServiceDisplay.fixed, .deafen] {
            try using { model, store in
                model.draft.title = "내 키"
                model.draft.symbol = "heart.fill"
                model.chooseServiceDisplay(service)
                for action in [mute, .obs(.record), .nextPage, nil, .obs(.buffer)] {
                    bind(model, action)
                    #expect(model.draft.serviceDisplay == service)
                }
                model.saveDraft()
                bind(model, talk)
                model.saveDraft()
                let entry = try stored(store)
                #expect(entry.serviceDisplay == service && entry.action == talk)
                #expect(entry.tile.title == "내 키" && entry.tile.symbol == "heart.fill")
            }
        }
    }

    @Test func choosingTheDefaultMakesItStay() throws {
        try using { model, _ in
            bind(model, mute)
            model.chooseServiceDisplay(.microphone)
            bind(model, .obs(.record))
            #expect(model.draft.serviceDisplay == .microphone)
        }
    }

    @Test func statusLineStartsOffAndComesBack() throws {
        try using { model, _ in
            model.draft.title = "내 키"
            model.saveDraft()
            model.chooseServiceDisplay(.recording)
            #expect(!model.draft.showStatus && model.draft.action == nil && model.canSave)
            model.chooseServiceDisplay(.fixed)
            #expect(model.draft.showStatus)

            model.chooseServiceDisplay(.recording)
            model.draft.showStatus = true
            model.saveDraft()
            model.chooseServiceDisplay(.fixed)
            model.chooseServiceDisplay(.recording)
            #expect(!model.isDirty) // The saved state comes back with its status line.
        }
        try using(tap: mute) { model, _ in
            model.chooseServiceDisplay(.microphone)
            #expect(model.draft.serviceDisplay == .microphone && model.draft.showStatus)
        }
    }

    @Test func valueAndStateExcludeEachOther() throws {
        try using(tap: mute, visible: true) { model, store in
            model.chooseServiceDisplay(.recording)
            model.setServiceLocked(true)
            model.draft.display = sensor
            #expect(model.draft.serviceDisplay == nil && !model.draft.serviceLocked)
            #expect(model.draft.effectiveService == nil)
            bind(model, .obs(.buffer)) // A value is no state to replace.
            #expect(model.draft.display == sensor && model.draft.serviceDisplay == nil)
            model.saveDraft()
            let entry = try stored(store)
            #expect(entry.display == sensor && entry.serviceDisplay == nil && entry.serviceLocked != true)

            model.chooseServiceDisplay(.replay)
            #expect(model.draft.display == nil && model.draft.serviceDisplay == .replay)
            model.saveDraft()
            #expect(try stored(store).display == nil)
        }
    }

    // MARK: Older keys

    @Test func unrelatedEditsLeaveOlderKeysAutomatic() throws {
        try using(tap: mute, visible: true) { model, store in
            var expected = try stored(store)
            #expect(model.draft.effectiveService == .microphone && model.draft.serviceDisplay == nil)
            let unchanged = model.draft
            model.draft = unchanged
            #expect(!model.isDirty)

            model.draft.title = "새 이름"
            model.draft.colorIndex = 4
            bind(model, .nextPage, long: true)
            model.saveDraft()
            expected.tile.title = "새 이름"
            expected.tile.colorIndex = 4
            expected.longAction = .nextPage
            #expect(try stored(store) == expected)
        }
    }

    @Test func rebindingKeepsWhatAnOlderKeyShows() throws {
        for action in [KeyAction.obs(.record), deafen, .nextPage, nil] {
            try using(tap: mute) { model, store in
                bind(model, action)
                #expect(model.draft.serviceDisplay == .microphone && model.draft.showStatus)
                bind(model, mute)
                #expect(!model.isDirty)

                bind(model, action)
                model.saveDraft()
                let entry = try stored(store)
                #expect(entry.action == action && entry.effectiveService == .microphone)
                #expect(entry.showStatus != false && entry.serviceLocked != true)
            }
        }
    }

    @Test func staticOlderKeyStaysStatic() throws {
        try using(tap: .nextPage, long: mute) { model, store in
            #expect(model.draft.effectiveService == nil)
            bind(model, nil) // The long press alone would show the microphone.
            #expect(model.draft.serviceDisplay == .fixed && model.draft.effectiveService == nil)
            bind(model, .nextPage)
            #expect(!model.isDirty)
            bind(model, nil)
            model.saveDraft()
            let entry = try stored(store)
            #expect(entry.effectiveService == nil)
        }
    }

    // AC-047
    @Test func firstLiveTapOfAStaticOlderKeyLeavesItStatic() throws {
        let light = KeyAction.ha(HABinding(serverID: server, entityID: "light.a"))
        for tap in [KeyAction.nextPage, light] {
            for long in [mute, .obs(.record)] {
                for removesTapFirst in [false, true] {
                    try using(tap: tap, long: long) { model, store in
                        if removesTapFirst {
                            bind(model, nil)
                            #expect(model.draft.serviceDisplay == .fixed)
                        }
                        for action in [KeyAction.obs(.record), deafen, nil, .obs(.record)] {
                            bind(model, action)
                            #expect(model.draft.serviceDisplay == .fixed && model.draft.showStatus)
                        }
                        model.draft.title = "새 이름"
                        #expect(model.draft.effectiveService == nil)
                        model.draft.title = "내 키"
                        bind(model, tap)
                        #expect(model.draft.serviceDisplay == nil && !model.isDirty)

                        bind(model, .obs(.record))
                        model.saveDraft()
                        let entry = try stored(store)
                        #expect(entry.action == .obs(.record) && entry.longAction == long)
                        #expect(entry.serviceDisplay == .fixed && entry.effectiveService == nil)
                        #expect(entry.serviceLocked != true)
                    }
                }
            }
        }
    }

    @Test func firstLiveTapKeepsAChosenDisplayOfAnOlderKey() throws {
        for service in [ServiceDisplay.fixed, .deafen] {
            for removesTapFirst in [false, true] {
                try using(tap: .nextPage, long: mute) { model, _ in
                    model.chooseServiceDisplay(service)
                    if removesTapFirst { bind(model, nil) }
                    bind(model, .obs(.record))
                    #expect(model.draft.serviceDisplay == service)
                }
            }
        }
        // Chosen while the key was already kept static.
        try using(tap: .nextPage, long: mute) { model, _ in
            bind(model, nil)
            model.chooseServiceDisplay(.fixed)
            bind(model, .obs(.record))
            #expect(model.draft.serviceDisplay == .fixed)
        }
    }

    @Test func removedFolderLinkRevealsNoState() throws {
        try using { model, _ in
            let folder = try #require(model.createFolder(name: "폴더"))
            var draft = model.draft
            draft.title = "내 키"
            draft.bind(.folder(folder), longPress: false)
            draft.bind(mute, longPress: true)
            model.draft = draft
            #expect(model.draft.effectiveService == nil)
            // AC-046. The unsaved link keeps the folder until it is removed.
            let linked = model.draft
            model.deleteFolder(folder)
            #expect(model.layout.contains(folder) && model.draft == linked)
            #expect(model.draft.effectiveService == nil)
            bind(model, nil)
            #expect(model.draft.effectiveService == nil)
            model.deleteFolder(folder)
            #expect(!model.layout.contains(folder))
            #expect(model.draft.action == nil && model.draft.longAction == mute)
            #expect(model.draft.effectiveService == nil)
        }
    }

    // MARK: Lock screen

    @Test func permissionNeedsAChosenStateOnAVisibleKey() throws {
        try using(tap: mute, visible: true) { model, store in
            model.setServiceLocked(true) // Merely follows the action.
            #expect(!model.draft.serviceLocked && !model.isDirty)
            model.chooseServiceDisplay(.fixed)
            model.setServiceLocked(true)
            #expect(!model.draft.serviceLocked)

            model.chooseServiceDisplay(.microphone)
            #expect(!model.draft.serviceLocked)
            model.setServiceLocked(true)
            #expect(model.draft.serviceLocked && model.draft.discord?.muteWhileLocked == false)
            model.saveDraft()
            let entry = try stored(store)
            #expect(entry.serviceLocked == true && entry.action == mute)

            model.draft.title = "새 이름"
            bind(model, .obs(.record)) // Independent of what the key does.
            #expect(model.draft.serviceLocked)
            model.setServiceLocked(false)
            model.saveDraft()
            #expect(try stored(store).serviceLocked != true)
        }
        try using(tap: mute) { model, _ in
            model.chooseServiceDisplay(.microphone)
            model.setServiceLocked(true)
            #expect(!model.draft.serviceLocked && !model.draft.visible)
        }
    }

    @Test func permissionEndsWithItsStateAndVisibility() throws {
        try using(tap: mute, visible: true) { model, _ in
            model.chooseServiceDisplay(.microphone)
            model.setServiceLocked(true)
            model.saveDraft()
            #expect(model.draft.serviceLocked)
            let withdrawals: [@MainActor (EditorModel) -> Void] = [
                { $0.draft.visible = false; $0.draft.visible = true },
                { $0.chooseServiceDisplay(.deafen); $0.chooseServiceDisplay(.microphone) },
                { $0.chooseServiceDisplay(.fixed); $0.chooseServiceDisplay(.microphone) },
                { $0.chooseKind(.next) }
            ]
            for withdraw in withdrawals {
                withdraw(model)
                #expect(!model.draft.serviceLocked && model.draft.serviceDisplay == .microphone)
                model.revertDraft()
                #expect(model.draft.serviceLocked)
            }
            // State and permission never arrive together.
            var draft = model.draft
            draft.serviceDisplay = .recording
            draft.serviceLocked = true
            model.draft = draft
            #expect(model.draft.serviceDisplay == .recording && !model.draft.serviceLocked)
        }
    }

    @Test func permittedDefaultNoLongerFollowsTheAction() throws {
        try using { model, _ in
            bind(model, mute)
            model.draft.visible = true
            model.setServiceLocked(true)
            #expect(model.draft.serviceLocked)
            bind(model, .obs(.record))
            #expect(model.draft.serviceDisplay == .microphone && model.draft.serviceLocked)
        }
    }

    /// Saves whether the only key in the folder is visible, then returns to the first key of the page.
    private func showKey(in folder: UUID, _ visible: Bool, _ model: EditorModel) {
        model.navigate(to: folder)
        model.select(1)
        if model.selectedEntry == nil { bind(model, .nextPage) }
        model.draft.visible = visible
        model.saveDraft()
        #expect(model.selectedEntry?.visible == visible)
        model.navigate(to: model.layout.normalStart)
    }

    /// Saves a folder key that shows a state while locked, and returns its folder.
    private func savePermittedFolder(_ model: EditorModel) throws -> UUID {
        model.chooseKind(.folder)
        model.saveDraft()
        let folder = try #require(model.selectedEntry?.child)
        showKey(in: folder, true, model)
        model.chooseServiceDisplay(.replay)
        model.setServiceLocked(true)
        model.saveDraft()
        #expect(model.selectedEntry?.serviceLocked == true)
        return folder
    }

    @Test func hiddenFolderWithdrawsThePermissionOfItsDraft() throws {
        try using { model, store in
            let folder = try savePermittedFolder(model)
            model.draft.title = "새 폴더"
            showKey(in: folder, false, model)
            let hidden = try stored(store)
            #expect(hidden.serviceLocked != true && !model.draft.serviceLocked)
            showKey(in: folder, true, model)
            #expect(model.isDirty && model.draft.title == "새 폴더" && model.draft.serviceDisplay == .replay)
            model.saveDraft()
            let saved = try stored(store)
            #expect(saved.tile.title == "새 폴더" && saved.visible && saved.serviceLocked != true)

            model.setServiceLocked(true)
            model.saveDraft()
            let permitted = try stored(store)
            #expect(permitted.serviceLocked == true)
        }
    }

    @Test func redirectedFolderDraftLosesARevokedPermission() throws {
        try using { model, _ in
            let folder = try savePermittedFolder(model)
            let other = try #require(model.createFolder(name: "다른 폴더"))
            showKey(in: other, true, model)
            bind(model, .folder(other))
            #expect(model.draft.child == other && model.draft.serviceLocked)
            showKey(in: folder, false, model)
            #expect(model.draft.child == other && !model.draft.serviceLocked)
        }
    }

    @Test func newFolderPermissionSurvivesOtherSaves() throws {
        try using { model, store in
            let folder = try savePermittedFolder(model)
            showKey(in: folder, false, model)
            model.setServiceLocked(true) // Given anew, while the key is still hidden.
            #expect(model.draft.serviceLocked)
            _ = model.createFolder(name: "다른 폴더")
            showKey(in: folder, true, model)
            #expect(model.draft.serviceLocked)
            model.saveDraft()
            let entry = try stored(store)
            #expect(entry.serviceLocked == true)
        }
    }

    @Test func lockedPreviewChangesNothing() throws {
        try using(tap: mute, visible: true, allowingExposure: true) { model, _ in
            #expect(model.setPageLocked(model.page, enabled: true))
            model.activeProfile = .locked
            #expect(model.selectedEntry?.action != nil)
            let layout = model.layout
            model.chooseServiceDisplay(.recording)
            model.setServiceLocked(true)
            #expect(model.draft.serviceDisplay == nil && !model.draft.serviceLocked && model.layout == layout)
        }
    }

    // MARK: Read only and back

    @Test func returningFromReadOnlyRestoresTheState() throws {
        try using(tap: mute) { model, _ in
            var modeSwitch = InputModeSwitch()
            model.chooseInput(.readOnly, with: &modeSwitch)
            #expect(model.draft.effectiveService == .microphone)
            model.chooseInput(.press, with: &modeSwitch)
            #expect(!model.isDirty)
        }
        try using { model, _ in
            bind(model, mute)
            model.draft.showStatus = true
            let before = model.draft
            var modeSwitch = InputModeSwitch()
            model.chooseInput(.readOnly, with: &modeSwitch)
            #expect(model.draft.serviceDisplay == nil)
            model.chooseInput(.press, with: &modeSwitch)
            #expect(model.draft == before)
            bind(model, .obs(.record))
            #expect(model.draft.serviceDisplay == .recording) // Still only a default.
        }
    }

    @Test func withdrawnPermissionStaysWithdrawnAfterReadOnly() throws {
        for isWithdrawn in [false, true] {
            try using(tap: mute, visible: true) { model, _ in
                model.chooseServiceDisplay(.microphone)
                model.setServiceLocked(true)
                var modeSwitch = InputModeSwitch()
                model.chooseInput(.readOnly, with: &modeSwitch)
                #expect(model.draft.serviceLocked)
                if isWithdrawn { model.setServiceLocked(false) }
                model.chooseInput(.press, with: &modeSwitch)
                #expect(model.draft.action == mute && model.draft.serviceDisplay == .microphone)
                #expect(model.draft.serviceLocked == !isWithdrawn)
            }
        }
    }

    // MARK: Other kinds of keys

    @Test func navigationKeysAndPresetsKeepTheirMeaning() throws {
        try using { model, store in
            let climate = HABinding(serverID: server, entityID: "climate.a")
            let folder = try #require(model.createFolder(name: "에어컨", climate: climate))
            model.navigate(to: folder)
            #expect(model.draft.kind == .back)
            model.chooseServiceDisplay(.microphone)
            model.setServiceLocked(true)
            model.draft.subtitle = "위로"
            model.saveDraft()

            model.select(1)
            let preset = ClimatePreset(serverID: server, climateID: "climate.a",
                                       item: HAPreset(entityID: "scene.cool", title: "냉방"))
            model.draft.preset = preset
            #expect(model.draft.serviceDisplay == nil && model.draft.showStatus)
            model.chooseServiceDisplay(.recording)
            model.draft.subtitle = "거실"
            model.saveDraft()

            let slots = try store.load().slots(folder)
            #expect(slots[0]?.kind == .back && slots[0]?.serviceDisplay == .microphone)
            #expect(slots[0]?.serviceLocked == true && slots[0]?.tile.subtitle == "위로")
            #expect(slots[1]?.action == .preset(preset) && slots[1]?.serviceDisplay == .recording)
            #expect(slots[1]?.tile.subtitle == "거실" && slots[1]?.serviceLocked != true)
        }
    }

    @Test func folderKeyKeepsItsFolder() throws {
        try using { model, store in
            model.chooseKind(.folder)
            model.saveDraft()
            let child = try stored(store).child
            model.chooseServiceDisplay(.replay)
            model.saveDraft()
            let entry = try stored(store)
            #expect(child != nil && entry.child == child && entry.kind == .folder)
            #expect(entry.serviceDisplay == .replay)
        }
    }

    // MARK: Titles and icons

    @Test func onlySuggestedNamesFollowTheAction() throws {
        try using { model, _ in
            var draft = model.draft
            let first = draft.chooseOBS(.record, longPress: false)
            let again = draft.chooseOBS(.record, longPress: false)
            #expect(first && !again)
            model.draft = draft
            #expect(model.draft.title == OBSAction.record.title)

            draft = model.draft
            let followed = draft.chooseOBS(.buffer, longPress: false)
            #expect(followed)
            model.draft = draft
            #expect(model.draft.title == OBSAction.buffer.title && model.draft.symbol == OBSAction.buffer.symbol)
            #expect(model.draft.serviceDisplay == .replay)
            model.saveDraft()

            // The saved state stays, and so do the name and icon that describe it.
            draft = model.draft
            let changed = draft.chooseOBS(.record, longPress: false)
            #expect(changed)
            model.draft = draft
            #expect(model.draft.obs == .record && model.draft.serviceDisplay == .replay)
            #expect(model.draft.title == OBSAction.buffer.title && model.draft.symbol == OBSAction.buffer.symbol)
        }
    }

    @Test func staticKeyIsRenamedWithItsAction() {
        var draft = TileDraft.blank
        draft.serviceDisplay = .fixed
        let first = draft.chooseDiscord(.mute, mode: .press, longPress: false)
        let second = draft.chooseDiscord(.deafen, mode: .press, longPress: false)
        #expect(first && second)
        #expect(draft.title == DiscordAction.deafen.title && draft.symbol == DiscordAction.deafen.symbol)
    }

    /// Names a key for a light, as the Home Assistant editor does before binding it.
    private func suggestLight(_ draft: inout TileDraft, replacing id: String? = nil, named title: String? = nil) {
        let light = KeyAction.ha(HABinding(serverID: server, entityID: "light.a"))
        draft.suggestHA("light.a", title: "거실 조명", for: light, replacing: id, oldTitle: title)
    }

    @Test func pickedDeviceNamesOnlyBlankOrAutomaticKeys() {
        var draft = TileDraft.blank
        suggestLight(&draft)
        #expect(draft.title == "거실 조명" && draft.symbol == "lightbulb.fill")

        // Left over from the replaced device.
        draft.title = "선풍기"
        draft.symbol = "fan.fill"
        suggestLight(&draft, replacing: "fan.a", named: "선풍기")
        #expect(draft.title == "거실 조명" && draft.symbol == "lightbulb.fill")

        // The user's own, over nothing, another action or another device.
        for (action, id) in [(nil, nil), (KeyAction.nextPage, nil), (nil, "fan.a")] as [(KeyAction?, String?)] {
            draft = TileDraft(title: "내 키", symbol: "heart.fill", colorIndex: 2)
            draft.action = action
            suggestLight(&draft, replacing: id, named: id.map { _ in "선풍기" })
            #expect(draft.title == "내 키" && draft.symbol == "heart.fill")
        }
    }

    @Test func pickedPresetKeepsACustomIcon() {
        let preset = KeyAction.preset(ClimatePreset(serverID: server, climateID: "climate.a",
                                                    item: HAPreset(entityID: "scene.cool", title: "")))
        var draft = TileDraft(title: "", symbol: "heart.fill", colorIndex: 2)
        draft.action = .nextPage
        draft.suggestHA("scene.cool", title: "냉방", for: preset, replacing: nil, oldTitle: nil)
        #expect(draft.title == "냉방" && draft.symbol == "heart.fill")
        draft.symbol = "sparkles"
        draft.suggestHA("script.dry", title: "제습", for: preset, replacing: "scene.cool", oldTitle: "냉방")
        #expect(draft.title == "제습" && draft.symbol == "play.rectangle.fill")
    }

    @Test func pickedDeviceKeepsTheFallbackOfAStateThatStays() {
        var draft = TileDraft(title: "선풍기", symbol: "fan.fill", colorIndex: 2)
        draft.serviceDisplay = .microphone
        suggestLight(&draft, replacing: "fan.a", named: "선풍기")
        #expect(draft.title == "선풍기" && draft.symbol == "fan.fill")
    }

    // MARK: Second caption

    @Test func secondCaptionIsOptionalAndTrimmed() throws {
        try using(tap: .nextPage) { model, store in
            #expect(model.draft.subtitle.isEmpty)
            model.draft.subtitle = "  거실 불 \n"
            #expect(model.draft.trimmedSubtitle == "거실 불")
            model.saveDraft()
            let trimmed = try stored(store)
            #expect(trimmed.tile.subtitle == "거실 불")
            #expect(EditorModel(store: store).draft.subtitle == "거실 불")

            model.draft.colorIndex = 1
            bind(model, mute)
            model.saveDraft()
            let rebound = try stored(store)
            #expect(rebound.tile.subtitle == "거실 불")
            model.draft.subtitle = " \t"
            model.saveDraft()
            let cleared = try stored(store)
            #expect(cleared.tile.subtitle == nil)
        }
    }

    @Test func secondCaptionHasTheLimitsOfTheTitle() throws {
        try using(tap: .nextPage) { model, store in
            let before = model.layout
            let longest = String(repeating: "가", count: DeckSpec.maxTitleLength)
            let large = "e" + String(repeating: "\u{301}", count: Tile.maxTitleBytes)
            let cases: [(String, SaveBlock)] = [
                (longest + "나다", .subtitleTooLong(excess: 2)), (large, .subtitleTooLarge)
            ]
            for (text, reason) in cases {
                model.draft.subtitle = text
                #expect(!model.canSave && model.saveBlock(awaitsAction: false) == reason)
                #expect(reason.place == .display && !reason.isNeutral && reason.text.contains("둘째 줄"))
                model.saveDraft()
                #expect(model.layout == before && model.draft.subtitle == text) // The input stays.
            }
            #expect(SaveBlock.subtitleTooLong(excess: 2).text.contains("2자"))
            model.draft.title = ""
            #expect(model.saveBlock(awaitsAction: false) == .subtitleTooLarge) // The title is optional.

            model.draft.title = "내 키"
            model.draft.subtitle = " \(longest) "
            #expect(model.canSave && model.saveBlock(awaitsAction: false) == nil)
            model.saveDraft()
            let entry = try stored(store)
            #expect(entry.tile.subtitle == longest)
        }
    }
}

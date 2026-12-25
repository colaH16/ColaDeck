import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Which keys offer a cancellation choice, and which times the inspector shows for them.
@MainActor
struct TimingInspectorTests {
    private let settings = LongPressSettings(recognition: 90, cancellation: 250)
    private let climate = HABinding(serverID: UUID(), entityID: "climate.a")
    private var light: KeyAction { .ha(HABinding(serverID: climate.serverID, entityID: "light.a")) }

    private func usingModel(common: Bool = true, settings: LongPressSettings? = nil, saved: KeyAction? = nil,
                            _ check: (EditorModel, BoardStore) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BoardStore(url: folder.appending(path: "board.json"))
        var board = Board(first: [])
        board.usesCommonTiming = common
        board.timing = settings ?? self.settings
        if let saved {
            var entry = Entry(tile: Tile(title: "키", symbol: "star", colorIndex: 0))
            entry.action = saved
            try board.set(entry, at: 0, on: board.normalStart)
        }
        try store.save(board)
        try check(EditorModel(store: store), store)
    }

    private func edit(_ model: EditorModel, _ change: (inout TileDraft) -> Void) {
        var draft = model.draft
        change(&draft)
        if draft.trimmedTitle.isEmpty { draft.title = "키" }
        model.draft = draft
    }

    @Test func onlyKeysWithALongPressHaveTiming() throws {
        try usingModel { model, _ in
            #expect(model.longPressState == nil)
            for tap in [light, .obs(.launch), .discord(DiscordBinding(.mute)), .discord(DiscordBinding(.talk))] {
                edit(model) { $0.bind(tap, longPress: false) }
                #expect(model.longPressState == nil)
            }
            for tap in [KeyAction.obs(.record), .obs(.buffer), .ha(climate)] {
                model.revertDraft()
                edit(model) { $0.bind(tap, longPress: false) }
                #expect(model.longPressState?.timing == .configured(settings))
                edit(model) { $0.bind(nil, longPress: true) }
                #expect(model.longPressState == nil)
            }
            model.revertDraft()
            edit(model) { $0.bind(.nextPage, longPress: true) }
            #expect(model.longPressState?.timing == .configured(settings))
            model.chooseKind(.folder)
            #expect(model.longPressState == nil)
        }
    }

    @Test func savedClimateWithoutLongPressHasNoTiming() throws {
        try usingModel(saved: .ha(climate)) { model, _ in
            #expect(model.longPressState == nil)
        }
    }

    @Test func overrideDecidesAgainstTheBoardDefault() throws {
        for enabled in [true, false] {
            let settings = LongPressSettings(recognition: 90, cancellation: 250, cancellationEnabled: enabled)
            try usingModel(settings: settings) { model, _ in
                edit(model) { $0.bind(.nextPage, longPress: true) }
                for choice in [nil, true, false] as [Bool?] {
                    edit(model) { $0.cancelOverride = choice }
                    let state = try #require(model.longPressState)
                    #expect(!state.needsConfirmation && state.previous == nil)
                    #expect(state.timing.actsWhileHeld == !(choice ?? enabled))
                }
            }
        }
    }

    @Test func textShowsTheActualTimes() {
        let released = PressTiming.configured(settings)
        let held = PressTiming.configured(settings, override: false)
        for text in [released.inspectorText, OBSAction.record.integratedHelp(timing: released)] {
            #expect(text.contains("0.90초") && text.contains("2.50초") && !text.contains("손을 떼기 전에"))
        }
        for text in [held.inspectorText, OBSAction.record.integratedHelp(timing: held)] {
            #expect(text.contains("0.90초") && text.contains("손을 떼기 전에") && !text.contains("inf"))
        }
        #expect(PressTiming.legacyClimate.inspectorText.contains("0.65초"))
        #expect(PressTiming.legacyClimate.inspectorText.contains("손을 떼기 전에"))
    }

    @Test func overrideSurvivesUnrelatedEdits() throws {
        try usingModel { model, store in
            edit(model) {
                $0.bind(.obs(.record), longPress: false)
                $0.cancelOverride = false
            }
            model.saveDraft()
            edit(model) { $0.title = "녹화"; $0.colorIndex = 3; $0.visible = true }
            #expect(model.draft.cancelOverride == false)
            model.saveDraft()
            let saved = try store.load()
            #expect(saved.slots(model.page)[0]?.cancelOverride == false)
            #expect(model.longPressState?.timing.actsWhileHeld == true)
        }
    }

    // MARK: Boards that keep their old timing

    @Test func legacyDefaultsKeepTheirTimes() throws {
        try usingModel(common: false, saved: .obs(.record)) { model, _ in
            #expect(model.longPressState == LongPressState(timing: .legacyOBS))
            edit(model) { $0.title = "녹화" }
            #expect(model.longPressState == LongPressState(timing: .legacyOBS))
            model.select(1)
            edit(model) { $0.bind(.ha(climate), longPress: false) }
            #expect(model.longPressState == LongPressState(timing: .legacyClimate))
            model.saveDraft()
            #expect(!model.isDirty && !model.layout.usesCommonTiming)
            #expect(model.longPressState == LongPressState(timing: .legacyClimate))
        }
    }

    @Test func legacyOverrideShowsBothTimesUntilConfirmed() throws {
        try usingModel(common: false, saved: .obs(.record)) { model, store in
            edit(model) { $0.cancelOverride = false }
            let proposed = PressTiming.configured(settings, override: false)
            let state = LongPressState(previous: .legacyOBS, timing: proposed, needsConfirmation: true)
            #expect(model.longPressState == state)

            model.saveDraft()
            #expect(model.timingComparison != nil)
            let unconfirmed = try store.load()
            #expect(!unconfirmed.usesCommonTiming)
            #expect(model.longPressState == state)

            model.confirmTimingChange()
            let confirmed = try store.load()
            #expect(confirmed.usesCommonTiming)
            #expect(model.longPressState == LongPressState(timing: proposed))
        }
    }

    @Test func newCustomLongPressOnALegacyBoardHasNoPreviousTime() throws {
        try usingModel(common: false) { model, _ in
            edit(model) { $0.bind(.nextPage, longPress: true) }
            #expect(model.longPressState
                    == LongPressState(timing: .configured(settings), needsConfirmation: true))
        }
    }
}

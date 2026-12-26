import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-047: common action search and a summary of what each gesture really does.
@MainActor
struct ActionSearchTests {
    private let server = UUID()
    private var climate: HABinding { HABinding(serverID: server, entityID: "climate.a") }
    private var light: KeyAction { .ha(HABinding(serverID: server, entityID: "light.a")) }

    private func usingStore(_ check: (EditorModel, BoardStore) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BoardStore(url: folder.appending(path: "board.json"))
        try store.save(Board(first: []))
        try check(EditorModel(store: store), store)
    }

    private func found(_ query: String, longPress: Bool = false) -> Set<ActionChoice> {
        Set(ActionSearchItem.search(query, longPress: longPress).map(\.id))
    }

    private func bind(_ action: KeyAction?, longPress: Bool = false, in model: EditorModel) {
        var draft = model.draft
        draft.bind(action, longPress: longPress)
        model.draft = draft
    }

    // MARK: Search

    // AC-047
    @Test func firstResultAnnouncesTheReturnTargetAndAnyRestriction() throws {
        var results = ActionSearchResults(longPress: false)
        results.search("음소거") { _ in false }
        let first = try #require(results.items.first { $0.id == results.highlight })
        let message = first.announcement(current: first.id, blockedReason: nil)
        #expect(message.contains(first.service) && message.contains(first.title) && message.contains("현재 동작"))
        results.search("PTT") { _ in true }
        let blocked = try #require(results.items.first { $0.id == results.highlight })
        let reason = blocked.announcement(current: nil, blockedReason: "누르는 동안 전용")
        #expect(reason.contains("Discord") && reason.contains(blocked.title) && reason.contains("누르는 동안 전용"))
    }


    // AC-047
    @Test func servicesActionsAndAliasesAreFound() {
        #expect(found("OBS") == Set(OBSAction.allCases.map(ActionChoice.obs)))
        #expect(found("음소거") == [.discord(.mute), .discord(.silence), .media(.mute)])
        #expect(found("discord 음소거") == [.discord(.mute), .discord(.silence)])
        #expect(found("PTT") == [.discord(.talk)])
        #expect(found("ptm") == [.discord(.silence)])
        #expect(found("push-to-talk") == [.discord(.talk)])
        #expect(found("일시정지") == [.media(.playPause)])
        #expect(found("클로드") == [.service(.quota)])
        #expect(found("없는동작이름").isEmpty)
    }

    // AC-047
    @Test func searchIgnoresCaseSpacingAndHangulComposition() {
        #expect(found("  obs  ") == found("OBS"))
        #expect(found("홈어시스턴트") == [.service(.ha)] && found("홈 어시스턴트") == [.service(.ha)])
        #expect(found("녹화".decomposedStringWithCanonicalMapping) == [.obs(.record)])
        #expect(found("   ") == found(""))
    }

    // AC-047
    @Test func foldersOfFinderAndColaDeckAreToldApart() throws {
        let deck = ActionChoice.service(.folder), finder = ActionChoice.service(.local(.folder))
        #expect(found("폴더") == [deck, finder])
        #expect(found("ColaDeck 폴더") == [deck] && found("파인더") == [finder] && found("Finder 폴더") == [finder])
        let items = ActionSearchItem.search("폴더", longPress: false)
        #expect(Set(items.map(\.service)).count == 2 && Set(items.map(\.title)).count == 2)
    }

    // AC-047
    @Test func everyActionIsListedOnce() {
        var expected: Set<ActionChoice> = [
            .service(.standard), .service(.unassigned), .service(.ha), .service(.folder), .service(.previousPage),
            .service(.nextPage), .service(.multi), .service(.quota)
        ]
        expected.formUnion(LocalKind.allCases.filter { $0 != .media }.map { ActionChoice.service(.local($0)) })
        expected.formUnion(DiscordAction.allCases.map(ActionChoice.discord))
        expected.formUnion(OBSAction.allCases.map(ActionChoice.obs))
        expected.formUnion(MediaAction.allCases.map(ActionChoice.media))
        #expect(found("", longPress: true) == expected)
        #expect(ActionSearchItem.all.count == expected.count)
        #expect(found("") == expected.subtracting([.service(.standard)]))
    }

    // MARK: Keyboard

    // AC-047
    @Test func returnPicksOnlyWhatIsHighlighted() {
        var results = ActionSearchResults(longPress: false)
        #expect(results.highlight == nil)
        results.search("음소거") { $0 == .discord(.mute) }
        #expect(results.highlight == .discord(.silence)) // The first one that is not blocked.
        #expect(results.isCurrent(for: "음소거") && !results.isCurrent(for: "음소거 "))

        // A blocked action stays reachable, so that its reason is shown.
        results.search("PTT") { _ in true }
        #expect(results.highlight == .discord(.talk))
        results.search("") { _ in false }
        #expect(results.highlight == nil)
    }

    // AC-047
    @Test func arrowsStayInsideTheList() {
        var results = ActionSearchResults(longPress: false)
        let ids = results.items.map(\.id)
        let first = results.move(1)
        #expect(first?.id == ids[0])
        let second = results.move(1)
        #expect(second?.id == ids[1] && results.highlight == ids[1])
        _ = results.move(-1)
        let top = results.move(-1)
        #expect(top?.id == ids[0])
        let bottom = results.move(ids.count * 2)
        #expect(bottom?.id == ids.last)
        results.search("없는동작이름") { _ in false }
        let none = results.move(1)
        #expect(none == nil && results.highlight == nil)
    }

    // MARK: Modes

    // AC-047
    @Test func modesAreNeverMixed() throws {
        try usingStore { model, _ in
            for item in ActionSearchItem.search("", longPress: false) {
                let isTemporary = item.id == .discord(.talk) || item.id == .discord(.silence)
                #expect((model.blockedReason(for: item.id, longPress: false, mode: .press) != nil) == isTemporary)
                #expect((model.blockedReason(for: item.id, longPress: false, mode: .hold) != nil) == !isTemporary)
            }
            var modeSwitch = InputModeSwitch()
            let mixed = model.chooseAction(.discord(.talk), longPress: false, mode: .press, with: &modeSwitch)
            // The sheet of a mode that is not open anymore.
            let stale = model.chooseAction(.discord(.talk), longPress: false, mode: .hold, with: &modeSwitch)
            #expect(!mixed && !stale && !model.isDirty && modeSwitch == InputModeSwitch())

            model.chooseInput(.hold, with: &modeSwitch)
            let other = model.chooseAction(.obs(.record), longPress: false, mode: .hold, with: &modeSwitch)
            #expect(!other && !model.isDirty)
            let talk = model.chooseAction(.discord(.talk), longPress: false, mode: .hold, with: &modeSwitch)
            #expect(talk && model.draft.isHoldKey)
        }
    }

    // AC-047
    @Test func holdKeysTakeNoLongPress() throws {
        try usingStore { model, _ in
            bind(.discord(DiscordBinding(.talk)), in: model)
            let before = model.draft
            var modeSwitch = InputModeSwitch()
            modeSwitch.request(.press, for: before)
            for choice in [ActionChoice.obs(.launch), .media(.mute), .service(.ha), .discord(.mute)] {
                let accepted = model.chooseAction(choice, longPress: true, mode: .press, with: &modeSwitch)
                #expect(!accepted && model.draft == before)
            }
            #expect(!modeSwitch.awaitsTarget(in: model.draft, longPress: true))
        }
    }

    // AC-047
    @Test func defaultIsOfferedOnlyWhereThereIsOne() throws {
        try usingStore { model, _ in
            let standard = ActionChoice.service(.standard)
            #expect(model.blockedReason(for: standard, longPress: true, mode: .press) != nil)
            bind(.obs(.record), in: model)
            bind(nil, longPress: true, in: model)
            #expect(model.currentChoice(longPress: true) == .service(.unassigned))
            var modeSwitch = InputModeSwitch()
            let accepted = model.chooseAction(standard, longPress: true, mode: .press, with: &modeSwitch)
            #expect(accepted && !model.draft.suppressDefaultLong && model.draft.longAction == nil)
            #expect(model.currentChoice(longPress: true) == standard)
        }
    }

    // AC-047
    @Test func protectedKeysCannotBeChanged() throws {
        try usingStore { model, _ in
            let folder = try #require(model.createFolder(name: "폴더"))
            model.navigate(to: folder)
            #expect(model.draft.kind == .back)
            var modeSwitch = InputModeSwitch()
            let back = model.chooseAction(.obs(.launch), longPress: false, mode: .press, with: &modeSwitch)
            model.activeProfile = .locked
            let locked = model.chooseAction(.service(.ha), longPress: false, mode: .press, with: &modeSwitch)
            #expect(!back && !locked && modeSwitch == InputModeSwitch())
        }
    }

    // MARK: Picking

    // AC-047
    @Test func specificActionsAreAssignedDirectly() throws {
        let choices: [(ActionChoice, KeyAction)] = [
            (.obs(.buffer), .obs(.buffer)), (.discord(.deafen), .discord(DiscordBinding(.deafen))),
            (.media(.volumeUp), .local(.media(.volumeUp))), (.service(.nextPage), .nextPage)
        ]
        for longPress in [false, true] {
            for (choice, action) in choices {
                try usingStore { model, _ in
                    var modeSwitch = InputModeSwitch()
                    // Another service was opened before.
                    model.chooseService(.ha, longPress: longPress, with: &modeSwitch)
                    let accepted = model.chooseAction(choice, longPress: longPress, mode: .press, with: &modeSwitch)
                    #expect(accepted && model.draft.boundAction(longPress: longPress) == action)
                    #expect(model.draft.boundAction(longPress: !longPress) == nil)
                    #expect(model.currentChoice(longPress: longPress) == choice)
                    #expect(modeSwitch == InputModeSwitch() && !model.draft.trimmedTitle.isEmpty)

                    let before = model.draft
                    model.chooseService(.folder, longPress: longPress, with: &modeSwitch)
                    let again = model.chooseAction(choice, longPress: longPress, mode: .press, with: &modeSwitch)
                    #expect(again && model.draft == before && modeSwitch == InputModeSwitch())
                }
            }
        }
    }

    // AC-047
    @Test func servicesKeepTheActionUntilTheirTargetIsChosen() throws {
        try usingStore { model, _ in
            bind(.obs(.launch), in: model)
            let before = model.draft
            for service in [ActionService.ha, .folder, .multi, .local(.app), .local(.folder), .local(.shortcut)] {
                var modeSwitch = InputModeSwitch()
                let accepted = model.chooseAction(.service(service), longPress: false, mode: .press, with: &modeSwitch)
                #expect(accepted && model.draft == before)
                #expect(modeSwitch.service(longPress: false) == service)
                #expect(modeSwitch.isUnfinished(for: model.draft))
            }
        }
    }

    // AC-047
    @Test func quotaOpensLikeInThePicker() throws {
        try usingStore { searched, _ in
            try usingStore { browsed, _ in
                var search = InputModeSwitch(), browse = InputModeSwitch()
                let accepted = searched.chooseAction(.service(.quota), longPress: false, mode: .press, with: &search)
                browsed.openQuota(longPress: false, with: &browse)
                #expect(accepted && search == browse && searched.draft == browsed.draft)
            }
        }
    }

    // AC-047
    @Test func choosingTheCurrentServiceIsNeverStuck() throws {
        try usingStore { model, _ in
            let folder = try #require(model.createFolder(name: "작업"))
            let actions: [KeyAction] = [light, .folder(folder), .local(.app("/Applications/Safari.app")),
                                        .quota(QuotaBinding(.codex)), .previousPage]
            for longPress in [false, true] {
                for action in actions {
                    bind(action, longPress: longPress, in: model)
                    let before = model.draft
                    let current = try #require(model.currentChoice(longPress: longPress))
                    var modeSwitch = InputModeSwitch()
                    model.chooseService(.obs, longPress: longPress, with: &modeSwitch)
                    let accepted = model.chooseAction(current, longPress: longPress, mode: .press, with: &modeSwitch)
                    #expect(accepted && model.draft == before && modeSwitch == InputModeSwitch())
                }
            }
        }
    }

    // AC-047
    @Test func newFolderKeyAndPresetFolderRequireExplicitHomeAssistantSelection() throws {
        try usingStore { model, _ in
            model.chooseKind(.folder)
            let before = model.draft
            #expect(before.child == nil && model.currentChoice(longPress: false) == .service(.folder))
            var modeSwitch = InputModeSwitch()
            let folder = model.chooseAction(.service(.folder), longPress: false, mode: .press, with: &modeSwitch)
            #expect(folder && model.draft == before && modeSwitch == InputModeSwitch())
            model.revertDraft()

            let presets = try #require(model.createFolder(name: "에어컨", climate: climate))
            model.navigate(to: presets)
            model.select(1)
            let preset = model.chooseAction(.service(.ha), longPress: false, mode: .press, with: &modeSwitch)
            #expect(preset && !model.isDirty)
            #expect(model.shownService(longPress: false, with: modeSwitch) == .ha)
            #expect(modeSwitch.isUnfinished(for: model.draft))
            #expect(!model.saveAll())
        }
    }

    // AC-047
    @Test func replacingAPageKeyGrantsNothingWhileLocked() throws {
        try usingStore { model, _ in
            model.chooseKind(.next)
            model.saveDraft()
            var modeSwitch = InputModeSwitch()
            let accepted = model.chooseAction(.discord(.mute), longPress: false, mode: .press, with: &modeSwitch)
            #expect(accepted && model.draft.kind == .regular && !model.draft.visible)
            #expect(model.draft.action == .discord(DiscordBinding(.mute)))
        }
    }

    // MARK: Summary

    // AC-047
    @Test func summaryNamesTheTargetAndNotTheTitle() throws {
        try usingStore { model, _ in
            let folder = try #require(model.createFolder(name: "작업"))
            let cases: [(KeyAction, [String])] = [
                (light, ["Home Assistant", "조명", "light.a"]),
                (.ha(HABinding(serverID: server, entityID: "sensor.a")), ["상태만 표시", "sensor.a"]),
                (.local(.app("/Applications/Safari.app")), ["앱 열기", "Safari"]),
                (.local(.folder("/Users/Shared")), ["Finder 폴더", "Shared"]),
                (.local(.media(.mute)), ["미디어", "음소거"]),
                (.folder(folder), ["ColaDeck 폴더", "작업"]),
                (.discord(DiscordBinding(.mute)), ["Discord", "음소거"]),
                (.obs(.record), ["OBS", "녹화"]),
                (.quota(QuotaBinding(.codex)), ["Codex"]),
                (.multi(UUID()), ["찾을 수 없음"])
            ]
            model.draft.title = "엉뚱한 이름"
            for longPress in [false, true] {
                for (action, parts) in cases {
                    bind(action, longPress: longPress, in: model)
                    let summary = model.gestureSummary(longPress: longPress)
                    for part in parts { #expect(summary.contains(part)) }
                    #expect(!summary.contains("엉뚱한 이름"))
                }
                bind(nil, longPress: longPress, in: model)
            }
        }
    }

    // AC-047
    @Test func longSummaryTellsDefaultNoneAndExplicitApart() throws {
        try usingStore { model, _ in
            #expect(model.gestureSummary(longPress: false) == "없음" && model.gestureSummary(longPress: true) == "없음")
            let defaults: [(KeyAction, String)] = [
                (.obs(.record), "기본 동작 · OBS 녹화 종료"),
                (.obs(.buffer), "기본 동작 · OBS 리플레이 버퍼 종료"),
                (.ha(climate), "기본 동작 · 에어컨 프리셋 폴더 열기")
            ]
            for (tap, text) in defaults {
                model.revertDraft()
                bind(tap, in: model)
                #expect(model.gestureSummary(longPress: true) == text)
                bind(nil, longPress: true, in: model)
                #expect(model.gestureSummary(longPress: true) == "없음 · 기본 동작 끔")
                bind(.nextPage, longPress: true, in: model)
                #expect(model.gestureSummary(longPress: true) == "다음 페이지")
            }
            model.revertDraft()
            bind(.obs(.launch), in: model)
            #expect(model.gestureSummary(longPress: true) == "없음")
            bind(.discord(DiscordBinding(.talk)), in: model)
            #expect(model.gestureSummary(longPress: true).hasPrefix("사용 안 함"))
        }
    }

    // AC-047
    @Test func savedClimateShowsItsPresetFolder() throws {
        try usingStore { model, _ in
            model.draft.title = "거실"
            bind(.ha(climate), in: model)
            model.saveDraft()
            #expect(!model.isDirty)
            #expect(model.gestureSummary(longPress: true) == "ColaDeck 폴더 ‘거실’ 열기 · 에어컨 프리셋")
        }
    }

    // AC-047
    @Test func navigationKeysShowTheirBuiltInTap() throws {
        try usingStore { model, _ in
            model.chooseKind(.next)
            #expect(model.gestureSummary(longPress: false) == "다음 페이지")
            #expect(model.gestureSummary(longPress: true) == "없음")
            model.chooseKind(.folder)
            #expect(model.gestureSummary(longPress: false).contains("새 폴더"))
        }
    }
}

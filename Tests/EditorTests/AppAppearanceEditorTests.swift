import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-061, AC-062. Synthetic icons and temporary boards only.
@MainActor
struct AppAppearanceEditorTests {
    let target = AppTarget(path: "/Apps/Paint.app", bundleID: "test.paint", identity: "first")
    let other = AppTarget(path: "/Apps/Other.app", bundleID: "test.other", identity: "second")

    private func withModel(_ check: (EditorModel, BoardStore, AppIcon) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = BoardStore(url: directory.appending(path: "board.json"))
        var board = Board(first: [])
        board.usesCommonTiming = true
        try store.save(board)
        let icon = try #require(AppIcon(rgba: Data(repeating: 255, count: AppIcon.side * AppIcon.side * 4)))
        try check(EditorModel(store: store), store, icon)
    }

    @Test(arguments: AppFacePart.allCases)
    func appRecommendationsAreIndependent(_ part: AppFacePart) throws {
        try withModel { model, store, icon in
            let action = LocalAction.quit(target)
            model.draft.setLocal(.media(.mute), longPress: false)
            model.draft.setLocal(action, longPress: true)
            model.draft.title = ""
            model.draft.subtitle = "둘째"
            model.draft.chooseIcon("heart.fill", isNew: true)
            model.draft.visible = true
            model.draft.selectBackground(other)
            model.draft.appBackground?.showLocked = true
            model.draft.appBackground?.running = 0xFA40AB
            model.draft.appBackground?.stopped = 0x001122
            try #require(model.canSave)
            model.saveDraft()
            try #require(!model.isDirty, "\(model.status)")
            let original = model.draft
            #expect(original.appBackground?.showLocked == true)
            let suggestion = try #require(AppFaceChange(in: model, action: action, longPress: true, icon: icon,
                                                        background: target))
            #expect(suggestion.apply(part, in: model))
            var expected = original
            if [.icon, .both, .all].contains(part) { expected.chooseAppIcon(icon, isNew: false) }
            if [.name, .both, .all].contains(part) { expected.title = "Paint 종료" }
            if [.background, .all].contains(part) {
                // Custom colors stay, but the new app is not shown on the lock screen.
                expected.appBackground = AppBackground(target: target, running: 0xFA40AB, stopped: 0x001122)
            }
            #expect(model.draft == expected)
            model.undo()
            #expect(model.draft == original)
            model.redo()
            #expect(model.draft == expected)
            try #require(model.canSave)
            model.saveDraft()
            try #require(!model.isDirty, "\(model.status)")
            #expect(EditorModel(store: store).draft == expected)
        }
    }

    @Test func fourButtonsAreOfferedInOrder() {
        #expect(AppFacePart.offered.map(\.button) == ["이름만", "앱 아이콘만", "동적 배경 적용", "전부 적용"])
    }

    @Test func anyTwoRecommendationsCombineInEitherOrder() throws {
        try withModel { model, _, icon in
            let action = LocalAction.openApp(target)
            model.draft.setLocal(action, longPress: false)
            model.draft.title = "내 키"
            model.draft.subtitle = "둘째"
            model.draft.chooseIcon("heart.fill", isNew: true)
            try #require(model.canSave)
            model.saveDraft()
            try #require(!model.isDirty, "\(model.status)")
            let original = model.draft
            let parts: [AppFacePart] = [.name, .icon, .background]
            for first in parts {
                for second in parts where second != first {
                    for part in [first, second] {
                        let change = try #require(AppFaceChange(in: model, action: action, longPress: false,
                                                                icon: icon, background: target))
                        #expect(change.apply(part, in: model))
                    }
                    var expected = original
                    if first == .name || second == .name { expected.title = "Paint" }
                    if first == .icon || second == .icon { expected.chooseAppIcon(icon, isNew: false) }
                    if first == .background || second == .background {
                        expected.appBackground = AppBackground(target: target)
                    }
                    #expect(model.draft == expected, "\(first), \(second)")
                    model.revertDraft()
                    try #require(model.draft == original)
                }
            }
        }
    }

    @Test func backgroundWorksWithoutAnIconAndReplacesOnlyTheBatteryBackground() throws {
        try withModel { model, _, _ in
            let action = LocalAction.openApp(target)
            let keyboard = BatteryTarget(kind: .keyboard, id: String(repeating: "a", count: 64))
            model.draft.setLocal(action, longPress: false)
            model.draft.title = "내 키"
            model.draft.useBatteryIcon()
            model.draft.useBatteryBackground()
            model.draft.battery?.target = keyboard
            let before = model.draft
            let change = try #require(AppFaceChange(in: model, action: action, longPress: false, icon: nil,
                                                    background: target))
            #expect(change.replacesBattery)
            #expect(!change.allows(.icon) && !change.allows(.all))
            #expect(!change.apply(.all, in: model) && model.draft == before) // Never applies only some of it.
            #expect(change.apply(.background, in: model))
            #expect(model.draft.appBackground == AppBackground(target: target))
            #expect(model.draft.battery == BatteryRule(target: keyboard, icon: true))
            #expect(model.draft.title == "내 키" && model.draft.action == before.action)
            #expect(!change.apply(.background, in: model)) // Stale.
            let next = try #require(AppFaceChange(in: model, action: action, longPress: false, icon: nil))
            #expect(!next.replacesBattery && !next.allows(.background) && next.allows(.name))
        }
    }

    @Test func backgroundOfTheSameAppKeepsItsPermission() throws {
        try withModel { model, _, _ in
            let action = LocalAction.openApp(target)
            model.draft.setLocal(action, longPress: false)
            model.draft.visible = true
            model.draft.selectBackground(target)
            model.draft.appBackground?.showLocked = true
            let before = model.draft
            #expect(before.appBackground?.showLocked == true)
            let change = try #require(AppFaceChange(in: model, action: action, longPress: false, icon: nil,
                                                    background: target))
            #expect(change.apply(.background, in: model) && model.draft == before)
        }
    }

    @Test func suggestedTargetInspectsLegacyPathsAndRejectsReplacedApps() async {
        let app = target
        let invalid = AppTarget(path: app.path, bundleID: app.bundleID, identity: "")
        let legacy = LocalAction.app(app.path)
        #expect(await legacy.suggestedTarget(inspect: { $0 == app.path ? app : nil }, matches: { _ in false }) == app)
        #expect(await legacy.suggestedTarget(inspect: { _ in nil }, matches: { _ in true }) == nil)
        #expect(await legacy.suggestedTarget(inspect: { _ in invalid }, matches: { _ in true }) == nil)
        for action in [LocalAction.openApp(app), .quit(app)] {
            #expect(await action.suggestedTarget(inspect: { _ in nil }, matches: { $0 == app }) == app)
            #expect(await action.suggestedTarget(inspect: { _ in app }, matches: { _ in false }) == nil)
        }
        #expect(await LocalAction.media(.mute).suggestedTarget(inspect: { _ in app }, matches: { _ in true }) == nil)
    }

    // The icon that was loaded for one key must not be offered for, or applied to, another one.
    @Test func recommendationBelongsToOneKeyAndKeepsItsPixels() throws {
        try withModel { model, store, _ in
            let action = LocalAction.openApp(target)
            let icon = try #require(AppIcon(width: 144, height: 72, rgba: Data(repeating: 255, count: 144 * 72 * 4)))
            model.draft.setLocal(action, longPress: false)
            let first = AppSuggestionScope(key: model.modeScope, action: action)
            let stale = try #require(AppFaceChange(in: model, action: action, longPress: false, icon: icon))
            model.select(1)
            model.draft.setLocal(action, longPress: false)
            #expect(AppSuggestionScope(key: model.modeScope, action: action) != first)
            #expect(!stale.apply(.both, in: model) && model.draft.appIcon == nil)
            let change = try #require(AppFaceChange(in: model, action: action, longPress: false, icon: icon))
            #expect(change.apply(.both, in: model))
            try #require(model.canSave)
            model.saveDraft()
            try #require(!model.isDirty, "\(model.status)")
            let saved = try #require(EditorModel(store: store).slots[1]?.tile.appIcon)
            #expect(saved == icon && saved.width == 144 && saved.height == 72)
        }
    }

    @Test func appPickCannotReplaceAnEarlierRecommendationWithoutApplyingIt() throws {
        try withModel { model, _, _ in
            model.draft.setLocal(.media(.mute), longPress: false)
            let old = model.draft
            model.draft.setLocal(.openApp(target), longPress: false)
            #expect(model.draft.title == old.title && model.draft.symbol == old.symbol)
            #expect(model.draft.action == .local(.openApp(target)))
        }
    }

    @Test func failedAndStalePicksKeepManualValues() throws {
        try withModel { model, _, icon in
            let action = LocalAction.openApp(target)
            model.draft.title = "수동"
            model.draft.chooseAppIcon(icon, isNew: true)
            model.draft.setLocal(action, longPress: false)
            let old = model.draft
            #expect(old.title == "수동" && old.appIcon == icon)
            let pick = AppearancePick(in: model, path: other.path)
            let failed = try #require(AppFaceChange(in: model, action: action, longPress: false, icon: nil))
            #expect(!failed.apply(.icon, in: model))
            #expect(!failed.apply(.both, in: model))
            #expect(old == model.draft)
            model.draft.chooseIcon("app.fill", isNew: true)
            #expect(model.draft.appIcon == nil)
            #expect(!pick.isCurrent(in: model))
            #expect(!failed.apply(.name, in: model))
            model.select(1)
            #expect(!failed.apply(.name, in: model))
        }
    }

    @Test func sessionBreakInvalidatesFileAndAppearancePicksWithoutChangingTheDraft() throws {
        try withModel { model, _, _ in
            model.draft.title = "편집 중"
            let before = model.draft
            let appearance = AppearancePick(in: model, path: target.path)
            let file = LocalPick(.file("/tmp/example.txt"), longPress: false, in: model)
            let scope = model.pickScope
            model.invalidateTargetPicks()
            #expect(model.pickScope != scope)
            #expect(!appearance.isCurrent(in: model))
            model.assign(file, state: .usable)
            #expect(model.draft == before)
            #expect(AppearancePick(in: model, path: target.path).isCurrent(in: model))
        }
    }

    @Test func displayOnlyAndHoldStayIndependent() throws {
        try withModel { model, store, icon in
            model.draft.chooseAppIcon(icon, isNew: true)
            model.draft.selectBackground(other)
            #expect(model.draft.inputChoice == .readOnly)
            #expect(model.draft.nameSummary == "이름 없음")
            #expect(model.draft.iconSummary(symbolName: "") == "정적 · 앱 아이콘")
            #expect(model.draft.backgroundSummary == "앱 실행 여부 · Other")
            try #require(model.canSave)
            model.saveDraft()
            try #require(!model.isDirty, "\(model.status)")
            #expect(EditorModel(store: store).draft.appIcon == icon)
            model.select(1)
            var draft = model.draft
            let chosen = draft.chooseDiscord(.talk, mode: .hold, longPress: false)
            #expect(chosen)
            model.draft = draft
            model.draft.title = ""
            model.draft.chooseAppIcon(icon, isNew: true)
            model.draft.selectBackground(target)
            #expect(model.draft.inputChoice == .hold)
            #expect(model.draft.action == draft.action)
            #expect(model.draft.title.isEmpty && model.draft.appIcon == icon)
            #expect(model.draft.effectiveService == draft.effectiveService)
        }
    }

    // AC-062. A web app used only for display grants no input permission.
    @Test func appearanceDropChecksTheOriginalDraftAndOnlyStagesAnApp() throws {
        try withModel { model, _, icon in
            model.draft.chooseAppIcon(icon, isNew: true)
            model.draft.selectBackground(target)
            let start = model.draft
            let origin = AppearancePick(in: model, path: "")
            let app = URL(fileURLWithPath: "/Apps/웹 앱.app", isDirectory: true)
            let pending = try #require(origin.selecting(app, in: model))
            #expect(pending.path == app.path)
            #expect(origin.selecting(URL(fileURLWithPath: "/Apps/Note.txt"), in: model) == nil)
            #expect(origin.selecting(URL(string: "https://example.org/test.app")!, in: model) == nil)
            #expect(model.draft == start)
            model.draft.title = "새 이름"
            #expect(!pending.isCurrent(in: model))
            #expect(origin.selecting(app, in: model) == nil)
            #expect(model.draft.appIcon == icon && model.draft.appBackground?.target == target)
            #expect(model.selectedEntry == nil)
        }
    }

    @Test func webAppBackgroundStaysDisplayOnlyAfterReload() throws {
        try withModel { model, store, _ in
            let site = AppTarget(path: "/Apps/Site.app", bundleID: "com.apple.Safari.WebApp.\(UUID().uuidString)",
                                 identity: "web", isWebApp: true)
            model.draft.title = "Site"
            model.draft.visible = true
            model.draft.selectBackground(site)
            #expect(model.draft.appBackground?.showLocked == false)
            model.draft.appBackground?.showLocked = true
            try #require(model.canSave)
            model.saveDraft()
            try #require(!model.isDirty, "\(model.status)")
            let saved = EditorModel(store: store).draft
            #expect(saved.appBackground == AppBackground(target: site, showLocked: true))
            #expect(saved.inputChoice == .readOnly)
        }
    }

    @Test func backgroundSelectionKeepsColorsAndRequiresNewPermission() throws {
        try withModel { model, _, _ in
            #expect(model.draft.backgroundSummary == "기본")
            model.draft.title = "초안"
            model.draft.subtitle = "설정"
            #expect(model.draft.nameSummary == "초안 / 설정")
            model.draft.visible = true
            model.draft.selectBackground(target)
            #expect(model.draft.appBackground?.showLocked == false)
            model.draft.appBackground?.showLocked = true
            model.draft.appBackground?.running = 0xFA40AB
            model.draft.appBackground?.stopped = 0x001122
            #expect(model.draft.appBackground?.showLocked == true)
            model.draft.selectBackground(other)
            #expect(model.draft.appBackground == AppBackground(target: other, running: 0xFA40AB, stopped: 0x001122))
            model.draft.appBackground?.showLocked = true
            model.draft.visible = false
            #expect(model.draft.appBackground?.showLocked == false)
            for value in [0, 0xFFFFFF, 0xFA40AB, 0x001122] {
                #expect(AppBackground.rgb(AppBackground.color(value)) == value)
            }
        }
    }
}

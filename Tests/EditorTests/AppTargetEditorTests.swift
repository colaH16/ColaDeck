import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-055. Synthetic app identities and a temporary board. No panel or application is opened.
@MainActor
struct AppTargetEditorTests {
    private let original = AppTarget(path: "/Original/Example.app", bundleID: "test.example", identity: "fixture")
    private let moved = AppTarget(path: "/Moved/Example.app", bundleID: "test.example", identity: "fixture")
    private let web = AppTarget(path: "/Users/Example/Applications/Portal.app",
                                bundleID: "com.apple.Safari.WebApp.00000000-0000-4000-8000-000000000001",
                                identity: "fixture", isWebApp: true)

    private func usingStore(_ check: (EditorModel, BoardStore) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = BoardStore(url: directory.appending(path: "board.json"))
        try store.save(Board(first: []))
        try await check(EditorModel(store: store), store)
    }

    // AC-055 · AC-047 · AC-037 · AC-064
    @Test func searchSeparatesOpeningAndQuittingAndListsOfferBoth() {
        for longPress in [false, true] {
            for term in ["앱 종료", "quit", "앱 닫기"] {
                let hits = ActionSearchItem.search(term, longPress: longPress)
                #expect(hits.map(\.id) == [.service(.local(.quit))])
            }
            #expect(ActionSearchItem.search("Safari 웹 앱", longPress: longPress).map(\.id) == [.service(.local(.app))])
        }
        #expect(MultiStepKind.mac.contains(.local(.quit)))
        #expect(MultiStepKind.mac.contains(.local(.app)))
    }

    // AC-063 · AC-064. The URL is synthetic for both panel and Finder input.
    @Test func keysAndStepsResolveTheSameTargetForEitherInput() async throws {
        try await usingStore { model, store in
            for target in [original, web] {
                let panelURL = URL(filePath: target.path, directoryHint: .isDirectory)
                var draft = MultiStepDraft()
                for kind in [LocalKind.app, .quit] {
                    draft.kind = .local(kind)
                    let droppedURL = try #require(FinderDrop.target(panelURL.dataRepresentation, kind: kind))
                    for url in [panelURL, droppedURL] {
                        let choice = try #require(kind.action(for: url))
                        let expected: LocalAction = kind == .quit ? .quit(target) : .openApp(target)
                        let inspect: @Sendable (String) -> AppTarget? = {
                            pthread_main_np() == 0 && $0 == target.path ? target : nil
                        }
                        let key = LocalPick(choice, longPress: false, in: model)
                        let resolved = await key.resolved(for: kind, inspect: inspect)
                        let action = await kind.resolve(choice, replacing: draft.shownTarget, inspect: inspect)
                        let checked = try #require(action)
                        #expect(checked == expected && resolved?.action == expected)
                        draft.choose(checked)
                        #expect(draft.step(earlier: [], board: model.layout)?.command == .local(expected, wait: false))
                    }
                }
                #expect(draft.target(.app) == .openApp(target) && draft.target(.quit) == .quit(target))
            }
            try #expect(store.load() == model.layout && !model.isDirty)
        }
    }

    // AC-063 · AC-064. No downgrade to a path, different app, stale step, or earlier editing session.
    @Test func staleAndInvalidStepPicksLeaveTheOriginalSelectionIntact() async throws {
        try await usingStore { model, _ in
            for kind in [LocalKind.app, .quit] {
                let existing: LocalAction = kind == .app ? .openApp(original) : .quit(original)
                let step = MultiStep(command: .local(existing, wait: false))
                var draft = MultiStepDraft(step)
                let path = LocalAction.app(web.path)
                let pick = MultiStepPick(.target(kind, path), draft: draft, scope: model.pickScope)
                #expect(pick.isCurrent(draft, in: model))
                let wrong = await kind.resolve(path, replacing: pick.previous, inspect: { [original] _ in original })
                let missing = await kind.resolve(path, replacing: pick.previous, inspect: { _ in nil })
                #expect(wrong == nil && missing == nil)
                draft.choose(path)
                #expect(draft.step(earlier: [], board: model.layout) == step)
                let other = MultiStepDraft(MultiStep(command: step.command))
                #expect(!pick.isCurrent(other, in: model))
                draft.kind = .local(.file)
                #expect(!pick.isCurrent(draft, in: model))
                draft.kind = .local(kind)
                draft.choose(kind == .app ? .openApp(moved) : .quit(moved))
                #expect(!pick.isCurrent(draft, in: model))
                model.invalidateTargetPicks()
                #expect(!pick.isCurrent(MultiStepDraft(step), in: model))
            }
            #expect(!model.isDirty)
        }
    }

    // AC-055 · AC-029. Both gesture orders, with a blank key and an existing legacy key.
    @Test(arguments: [false, true])
    func singleKeySelectionCapturesIdentityAndPreservesOtherGesture(longQuit: Bool) async throws {
        for existing in [false, true] {
            try await usingStore { model, store in
                let target = original
                if existing {
                    model.draft.setLocal(.app(target.path), longPress: !longQuit)
                    model.draft.title = "내 키"
                    model.saveDraft()
                    #expect(model.draft.boundAction(longPress: longQuit) == nil)
                }
                for longPress in [longQuit, !longQuit] {
                    let kind: LocalKind = longPress == longQuit ? .quit : .app
                    let before = model.draft
                    var mode = model.openingSwitch
                    let picked = model.chooseAction(.service(.local(kind)), longPress: longPress, mode: .press, with: &mode)
                    #expect(picked && model.draft == before)
                    let pathOnly = LocalPick(.app(target.path), longPress: longPress, in: model)
                    model.assign(pathOnly, state: .usable)
                    #expect(model.draft == before)
                    let failed = await pathOnly.resolved(for: kind, inspect: { _ in nil })
                    #expect(failed == nil)
                    let resolved = await pathOnly.resolved(for: kind, inspect: { path in
                        pthread_main_np() == 0 && path == target.path ? target : nil
                    })
                    let checked = try #require(resolved)
                    model.assign(checked, state: .unsupported)
                    #expect(model.draft == before)
                    model.assign(checked, state: .usable)
                    model.setIncomplete(mode.isUnfinished(for: model.draft))
                    #expect(model.draft.boundAction(longPress: !longPress) == before.boundAction(longPress: !longPress))
                    #expect(model.currentChoice(longPress: longPress) == .service(.local(kind)))
                    #expect(model.gestureSummary(longPress: longPress) == "\(kind.title) · Example")
                    #expect(model.canSave)
                    model.saveDraft()
                }
                let saved = EditorModel(store: store).draft
                #expect(saved.boundAction(longPress: longQuit) == .local(.quit(target)))
                #expect(saved.boundAction(longPress: !longQuit) == .local(.openApp(target)))
                if existing { #expect(saved.title == "내 키") }
            }
        }
    }

    // AC-055 · AC-042. Verifying replacements blocks saving even if the action kind is unchanged.
    @Test func pendingPicksBelongToOnlyOneGestureAndCancelTogether() async throws {
        try await usingStore { model, _ in
            model.draft.setLocal(.openApp(original), longPress: false)
            model.draft.setLocal(.quit(original), longPress: true)
            model.saveDraft()
            model.draft.title = "수정한 이름"
            let before = model.draft
            var mode = model.openingSwitch
            for longPress in [false, true] {
                mode.localPicks[longPress] = LocalPick(.app(moved.path), longPress: longPress, in: model)
            }
            model.setIncomplete(mode.isUnfinished(for: model.draft))
            model.saveDraft()
            #expect(model.isDirty && !model.saveAll())
            mode.open(nil, longPress: false)
            #expect(mode.localPicks[false] == nil && mode.localPicks[true] != nil)
            #expect(mode.isUnfinished(for: model.draft))
            mode.reset()
            model.setIncomplete(mode.isUnfinished(for: model.draft))
            #expect(mode.localPicks.isEmpty && model.draft == before && model.canSave)
        }
    }

    // AC-055. A web-app pick stays tied to the selected bundle, never to Safari.
    @Test func webAppMustMatchThePickedPath() async throws {
        try await usingStore { model, _ in
            let web = self.web
            let pick = LocalPick(.app(web.path), longPress: false, in: model)
            let wrong = await pick.resolved(for: .app, inspect: { [original] _ in original })
            #expect(wrong == nil && !model.isDirty)
            let resolved = await pick.resolved(for: .app, inspect: { _ in web })
            let checked = try #require(resolved)
            model.assign(checked, state: .usable)
            #expect(model.draft.action == .local(.openApp(web)))
            #expect(model.draft.longAction == nil)
        }
    }

    // AC-055. A missing path is the only case eligible for a suggestion.
    @Test func missingAmbiguousAndChangedAppsAreNeverSubstituted() {
        let changed = AppTarget(path: moved.path, bundleID: moved.bundleID, identity: "other")
        let other = AppTarget(path: moved.path, bundleID: "other.bundle", identity: moved.identity)
        let originalAction = LocalAction.quit(original)
        for choices in [[], [original], [changed], [other], [moved, changed]] {
            let review = LocalTargetReview(originalAction, state: .missing, candidates: choices)
            #expect(review.notice != nil && review.replacement == nil)
        }
        for action in [LocalAction.app(original.path), originalAction, .openApp(original)] {
            let review = LocalTargetReview(action, state: .unsupported, candidates: [moved])
            #expect(review.notice != nil && review.replacement == nil && review.candidates.isEmpty)
            #expect(!action.failureNotice.contains("Example") && !action.label.contains("Example"))
        }
        let legacy = LocalTargetReview(.app(original.path), state: .missing, candidates: [moved])
        #expect(legacy.replacement == nil && legacy.candidates.isEmpty && legacy.notice?.contains("식별자") == true)
    }

    // AC-055. Confirmation rechecks both the suggestion and the key before editing.
    @Test(arguments: [false, true])
    func recoveryNeedsAnExplicitAndStillCurrentPick(quit: Bool) async throws {
        try await usingStore { model, _ in
            let target = moved
            let action: LocalAction = quit ? .quit(original) : .openApp(original)
            model.draft.setLocal(action, longPress: quit)
            model.saveDraft()
            let review = await LocalTargetReview.load(action, check: { _ in .missing }, find: { id in
                pthread_main_np() == 0 && id == target.bundleID ? [target] : []
            })
            let suggestion = try #require(review.replacement)
            #expect(suggestion == (quit ? .quit(target) : .openApp(target)))
            #expect(!model.isDirty)
            let confirmation = LocalPick(suggestion, longPress: quit, in: model)
            let stale = await confirmation.resolved(for: action.kind, review: {
                LocalTargetReview($0, state: .missing, candidates: [target, target])
            })
            #expect(stale == nil && !model.isDirty)
            let resolved = await confirmation.resolved(for: action.kind, review: { _ in review })
            let checked = try #require(resolved)
            model.assign(checked, state: .missing)
            #expect(!model.isDirty)
            model.assign(checked, state: .usable)
            #expect(model.draft.boundAction(longPress: quit) == .local(suggestion))
            #expect(model.draft.boundAction(longPress: !quit) == nil)
            #expect(model.isDirty)
            model.select(1)
            model.assign(checked, state: .usable)
            #expect(!model.isDirty)
        }
    }
}

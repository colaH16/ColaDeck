import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Covers the choices behind the shortcut sheet. No view, panel or key event is involved.
struct ShortcutDraftTests {
    private let keyK: UInt16 = 40
    private let keyF5: UInt16 = 96

    private func app(_ name: String = "Example") throws -> ShortcutApp {
        try #require(ShortcutApp(bundleID: "test.example", path: "/Missing-ColaDeck/\(name).app"))
    }

    @Test func emptyDraftAsksForAKeyAndThenAnApp() throws {
        var draft = ShortcutDraft()
        #expect(draft.problem == .missingKey && draft.binding == nil && draft.chord == nil)
        draft.set(.command, on: true)
        #expect(draft.problem == .missingKey && draft.binding == nil, "Modifiers alone are no shortcut")
        draft.choose(keyK)
        #expect(draft.binding == ShortcutBinding(chord: ShortcutChord(keyCode: keyK, modifiers: .command)))

        draft.receiver = .application
        #expect(draft.problem == .missingApp && draft.binding == nil)
        draft.app = try app()
        #expect(draft.problem == nil)
        #expect(draft.binding?.target == .application(bundleID: "test.example",
                                                      path: "/Missing-ColaDeck/Example.app"))
    }

    @Test func everyListedKeyWorksWithoutModifiers() {
        for code in ShortcutChord.keys {
            var draft = ShortcutDraft()
            draft.choose(code)
            #expect(draft.binding == ShortcutBinding(chord: ShortcutChord(keyCode: code, modifiers: [])))
        }
    }

    @Test func recordingAndManualChoicesStayInSync() {
        var draft = ShortcutDraft()
        draft.set(.option, on: true)
        draft.record(ShortcutChord(keyCode: keyK, modifiers: [.command, .shift]))
        #expect(draft.keyCode == keyK && draft.modifiers == [.command, .shift], "A recording replaces everything")

        draft.set(.shift, on: false)
        draft.set(.control, on: true)
        draft.choose(keyF5)
        #expect(draft.chord == ShortcutChord(keyCode: keyF5, modifiers: [.command, .control]))
    }

    @Test func unsupportedInputChangesNothing() {
        var draft = ShortcutDraft()
        draft.record(ShortcutChord(keyCode: keyK, modifiers: .command))
        let before = draft
        draft.record(ShortcutChord(keyCode: 55, modifiers: .command)) // The Command key itself.
        draft.record(ShortcutChord(keyCode: keyF5, modifiers: ShortcutModifiers(rawValue: 1 << 7)))
        draft.choose(.max)
        #expect(draft == before)
    }

    @Test func modifierKeysCoverEachFlagOnce() {
        let flags = ShortcutModifierKey.allCases.map(\.flag)
        #expect(flags == [.control, .option, .shift, .command])
    }

    @Test func savedShortcutReopensUnchanged() throws {
        let chord = ShortcutChord(keyCode: keyF5, modifiers: [.option, .shift])
        for target in [ShortcutTarget.current, try app().target] {
            let binding = ShortcutBinding(chord: chord, target: target)
            #expect(ShortcutDraft(binding).binding == binding)
        }
    }

    @Test func unusablePartsOfASavedShortcutAreChosenAgain() {
        let chord = ShortcutChord(keyCode: keyK, modifiers: .command)
        let unknownKey = ShortcutDraft(ShortcutBinding(chord: ShortcutChord(keyCode: .max, modifiers: .command)))
        #expect(unknownKey.problem == .missingKey && unknownKey.modifiers == .command)
        // Must not silently fall back to the current app.
        let badApp = ShortcutDraft(ShortcutBinding(chord: chord, target: .application(bundleID: "", path: "Example")))
        #expect(badApp.receiver == .application && badApp.problem == .missingApp && badApp.binding == nil)
    }

    @Test func switchingTheReceiverKeepsTheApp() throws {
        var draft = ShortcutDraft()
        draft.choose(keyK)
        draft.receiver = .application
        draft.app = try app()
        draft.receiver = .current
        #expect(draft.binding?.target == .current)
        draft.receiver = .application
        #expect(draft.binding?.target == draft.app?.target)
    }

    @Test func warnsOnlyAboutKeysThatCanChangeText() {
        let cases: [(UInt16, ShortcutModifiers, Bool)] = [
            (keyK, [], true), (keyK, .shift, true), (keyK, .option, true), (51, [], true),
            (keyK, .command, false), (keyK, [.control, .shift], false), (keyF5, [], false), (keyF5, .shift, false)
        ]
        for (code, modifiers, expected) in cases {
            var draft = ShortcutDraft()
            draft.record(ShortcutChord(keyCode: code, modifiers: modifiers))
            #expect(draft.canChangeText == expected)
        }
        #expect(!ShortcutDraft().canChangeText)
    }

    // MARK: Apps

    @Test func appNeedsAnIdentifierAndABundlePath() throws {
        #expect(try app("메모 앱").name == "메모 앱")
        #expect(ShortcutApp(bundleID: nil, path: "/Example.app") == nil)
        #expect(ShortcutApp(bundleID: "", path: "/Example.app") == nil)
        #expect(ShortcutApp(bundleID: "test.example", path: "/Example") == nil)
        #expect(ShortcutApp(bundleID: "test.example", path: "Example.app") == nil)
        #expect(ShortcutApp(.current) == nil)
    }

    @Test func appIsReadFromItsBundle() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "ShortcutApp-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        let bundle = root.appending(path: "Demo.app", directoryHint: .isDirectory)
        let code = bundle.appending(path: "Contents/MacOS", directoryHint: .isDirectory)
        try files.createDirectory(at: code, withIntermediateDirectories: true)
        let info = ["CFBundleExecutable": "Demo", "CFBundleIdentifier": "test.demo", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundle.appending(path: "Contents/Info.plist"))
        let binary = code.appending(path: "Demo")
        try Data("demo".utf8).write(to: binary)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let found = await ShortcutApp.load(bundle)
        #expect(found?.bundleID == "test.demo" && found?.name == "Demo" && found?.path == bundle.path)
        let missing = await ShortcutApp.load(root.appending(path: "Missing.app"))
        #expect(missing == nil)
        let remote = await ShortcutApp.load(try #require(URL(string: "https://example.com/Example.app")))
        #expect(remote == nil)
    }
}

/// Covers how a finished or abandoned sheet reaches the selected key.
@MainActor
struct ShortcutEditorTests {
    private let chord = ShortcutChord(keyCode: 40, modifiers: .command)
    private let media = LocalAction.media(.playPause)

    private var complete: ShortcutDraft { ShortcutDraft(ShortcutBinding(chord: chord)) }
    private var shortcut: LocalAction { .shortcut(ShortcutBinding(chord: chord)) }

    private func usingStore(_ check: (EditorModel, BoardStore) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BoardStore(url: folder.appending(path: "board.json"))
        var board = Board(first: [])
        board.usesCommonTiming = true
        try store.save(board)
        try check(EditorModel(store: store), store)
    }

    private func set(_ model: EditorModel, _ action: LocalAction, longPress: Bool = false) {
        var draft = model.draft
        draft.setLocal(action, longPress: longPress)
        model.draft = draft
    }

    @Test func kindIsOfferedWithItsOwnNameAndIcon() throws {
        #expect(LocalKind.allCases.contains(.shortcut) && LocalKind.shortcut.title == "단축키")
        #expect(shortcut.kind == .shortcut && shortcut.path == nil)
        #expect(shortcut.label == "단축키 ⌘K")
        try usingStore { model, _ in
            set(model, shortcut)
            #expect(model.draft.title == "⌘K" && model.draft.symbol == "keyboard.fill")
        }
    }

    @Test func messagesNeverNameTheReceiver() {
        let target = ShortcutTarget.application(bundleID: "test.secret", path: "/Missing-ColaDeck/Secret.app")
        let action = LocalAction.shortcut(ShortcutBinding(chord: chord, target: target))
        for text in [action.label, action.failureNotice] {
            #expect(!text.lowercased().contains("secret") && !text.contains("/"))
        }
    }

    @Test func bothGesturesSaveAndReload() throws {
        try usingStore { model, store in
            #expect(model.apply(complete, to: ShortcutEdit(longPress: false, in: model)))
            var other = complete
            other.receiver = .application
            other.app = ShortcutApp(bundleID: "test.example", path: "/Missing-ColaDeck/Example.app")
            let long = try #require(other.binding)
            #expect(model.apply(other, to: ShortcutEdit(longPress: true, in: model)))
            #expect(model.canSave)
            model.saveDraft()

            let reopened = EditorModel(store: store)
            #expect(reopened.selectedEntry?.action == .local(shortcut))
            #expect(reopened.selectedEntry?.longAction == .local(.shortcut(long)))
            #expect(ShortcutEdit(longPress: true, in: reopened).binding == long)
        }
    }

    @Test(arguments: [false, true])
    func cancelledOrIncompleteEditKeepsTheOldAction(longPress: Bool) throws {
        try usingStore { model, _ in
            set(model, media, longPress: longPress)
            model.draft.title = "내 키"
            model.saveDraft()
            var modes = InputModeSwitch()
            model.chooseService(.local(.shortcut), longPress: longPress, with: &modes)
            #expect(modes.awaitsTarget(in: model.draft, longPress: longPress))

            // Cancelling only drops the sheet's own draft.
            let edit = ShortcutEdit(longPress: longPress, in: model)
            var draft = ShortcutDraft(edit.binding)
            draft.set(.command, on: true)
            #expect(!model.isDirty)
            #expect(!model.apply(draft, to: edit))
            draft.choose(40)
            draft.receiver = .application
            #expect(!model.apply(draft, to: edit))
            #expect(!model.isDirty && model.draft.boundAction(longPress: longPress) == .local(media))

            draft.receiver = .current
            #expect(model.apply(draft, to: edit))
            #expect(model.draft.boundAction(longPress: longPress) == .local(shortcut))
            #expect(!modes.awaitsTarget(in: model.draft, longPress: longPress))
            #expect(model.draft.title == "내 키")
        }
    }

    @Test func applyingTheSameShortcutChangesNothing() throws {
        try usingStore { model, _ in
            set(model, shortcut)
            model.saveDraft()
            let edit = ShortcutEdit(longPress: false, in: model)
            #expect(model.apply(ShortcutDraft(edit.binding), to: edit))
            #expect(!model.isDirty)
        }
    }

    @Test func staleEditNeverReachesAnotherKey() throws {
        try usingStore { model, _ in
            let edit = ShortcutEdit(longPress: false, in: model)
            #expect(model.accepts(edit))
            model.select(1)
            #expect(!model.accepts(edit) && !model.apply(complete, to: edit))
            #expect(!model.isDirty)
            model.select(0)
            #expect(!model.isDirty)

            set(model, media)
            #expect(!model.apply(complete, to: edit), "The action changed in the meantime")
            #expect(model.draft.action == .local(media))
        }
    }

    @Test func reloadAndLockedPreviewEndAnEdit() throws {
        try usingStore { model, _ in
            let edit = ShortcutEdit(longPress: false, in: model)
            model.activeProfile = .locked
            #expect(!model.accepts(edit) && !model.apply(complete, to: edit))
            model.activeProfile = .normal
            #expect(!model.isDirty)

            let next = ShortcutEdit(longPress: false, in: model)
            model.reload()
            #expect(!model.accepts(next) && !model.apply(complete, to: next))
            #expect(!model.isDirty)
        }
    }

    @Test func temporaryDiscordKeyTakesNoLongShortcut() throws {
        try usingStore { model, _ in
            let edit = ShortcutEdit(longPress: true, in: model)
            let hold = try #require(DiscordAction.allCases.first { $0.temporary })
            model.draft.bind(.discord(DiscordBinding(hold)), longPress: false)
            #expect(model.draft.isHoldKey)
            #expect(!model.apply(complete, to: edit) && model.draft.longAction == nil)
        }
    }

    @Test(arguments: [false, true])
    func invalidShortcutBlocksSavingAndNamesItsSlot(longPress: Bool) throws {
        try usingStore { model, _ in
            model.draft.title = "내 키"
            let broken = ShortcutBinding(chord: chord, target: .application(bundleID: "", path: "/Secret.app"))
            model.draft.bind(.local(.shortcut(broken)), longPress: longPress)
            let reason = try #require(model.saveBlock(awaitsAction: false))
            #expect(!model.canSave && reason == .invalidTarget(.shortcut, longPress: longPress))
            #expect(reason.text.contains(longPress ? "길게 누르기" : "짧게 누르기"))
            #expect(reason.text.contains("단축키") && !reason.text.contains("Secret"))
        }
    }
}

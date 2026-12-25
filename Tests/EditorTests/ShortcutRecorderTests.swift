import AppKit
import DeckCore
import Testing
@testable import ColaDeck

/// A session with a fake lock and fake focus. Nothing here touches a window or the real console.
@MainActor private final class Rig {
    var unlocked = true
    var grantsFocus = true
    private(set) var focused = false
    private(set) var releases = 0
    private(set) var chords: [ShortcutChord] = []
    private(set) lazy var session = ShortcutSession(isUnlocked: { [unowned self] in unlocked })

    init() {
        session.takeFocus = { [unowned self] in
            focused = grantsFocus
            return grantsFocus
        }
        session.releaseFocus = { [unowned self] in
            focused = false
            releases += 1
        }
        session.onChord = { [unowned self] in chords.append($0) }
    }

    @discardableResult
    func down(_ keyCode: UInt16, _ modifiers: ShortcutModifiers = [], isRepeat: Bool = false) -> Bool {
        session.handle(ShortcutKeyEvent(keyCode: keyCode, modifiers: modifiers, isRepeat: isRepeat))
    }

    @discardableResult
    func up(_ keyCode: UInt16, _ modifiers: ShortcutModifiers = []) -> Bool {
        session.handle(ShortcutKeyEvent(keyCode: keyCode, modifiers: modifiers, isDown: false))
    }
}

/// Pretends to have the focus without a window.
private final class FakeField: ShortcutFieldView {
    var focus = false
    override var isFocused: Bool { focus }
    override func takeFocus() -> Bool {
        focus = true
        return true
    }
    override func releaseFocus() { focus = false }
}

@MainActor private func keyEvent(
    _ type: NSEvent.EventType, _ keyCode: UInt16, _ flags: NSEvent.ModifierFlags = [], isRepeat: Bool = false
) throws -> NSEvent {
    try #require(NSEvent.keyEvent(
        with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
        characters: "", charactersIgnoringModifiers: "", isARepeat: isRepeat, keyCode: keyCode))
}

@MainActor struct ShortcutRecorderTests {
    private let a: UInt16 = 0, s: UInt16 = 1, q: UInt16 = 12, escape: UInt16 = 53, f5: UInt16 = 96
    private let unsupported: UInt16 = 999

    // MARK: Events

    @Test func eventsKeepOnlyTheFourModifiers() throws {
        let function = try #require(ShortcutKeyEvent(keyEvent(.keyDown, f5, [.function, .capsLock, .numericPad])))
        #expect(function == ShortcutKeyEvent(keyCode: f5))
        let all = try #require(ShortcutKeyEvent(
            keyEvent(.keyDown, a, [.command, .option, .control, .shift, .function])))
        #expect(all.modifiers == [.command, .option, .control, .shift])
        for (flag, modifier) in [(NSEvent.ModifierFlags.command, ShortcutModifiers.command), (.option, .option),
                                 (.control, .control), (.shift, .shift)] {
            #expect(ShortcutKeyEvent.modifiers(flag) == modifier)
        }
        let up = try #require(ShortcutKeyEvent(keyEvent(.keyUp, a)))
        #expect(!up.isDown)
        let held = try #require(ShortcutKeyEvent(keyEvent(.keyDown, a, isRepeat: true)))
        #expect(held.isDown && held.isRepeat)
    }

    @Test func otherEventsAreNotKeys() throws {
        let event = try #require(NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, subtype: 0, data1: 0, data2: 0))
        #expect(ShortcutKeyEvent(event) == nil)
    }

    // MARK: Session

    @Test func nothingIsCapturedBeforeRecording() {
        let rig = Rig()
        #expect(!rig.down(a) && !rig.up(a) && !rig.down(q, .command))
        #expect(rig.chords.isEmpty && !rig.focused && !rig.session.isActive)
    }

    @Test func plainModifiedAndFunctionKeysAreRecordedOnce() {
        let functionKeys = ShortcutChord.keys.filter { ShortcutChord(keyCode: $0, modifiers: []).isFunctionKey }
        #expect(functionKeys.count == 20)
        let chords = [ShortcutChord(keyCode: a, modifiers: []), ShortcutChord(keyCode: q, modifiers: .command),
                      ShortcutChord(keyCode: a, modifiers: [.command, .option, .control, .shift])]
            + functionKeys.map { ShortcutChord(keyCode: $0, modifiers: []) }
        for chord in chords {
            let rig = Rig()
            rig.session.start()
            #expect(rig.session.isRecording && rig.focused)
            #expect(rig.down(chord.keyCode, chord.modifiers))
            #expect(rig.chords == [chord])
            #expect(!rig.session.isRecording)
            #expect(rig.up(chord.keyCode))
            #expect(!rig.session.isActive && !rig.focused && rig.releases == 1)
            #expect(!rig.down(chord.keyCode, chord.modifiers))
            #expect(rig.chords == [chord])
        }
    }

    @Test func repeatsOfTheRecordedKeyNeverReachTheMenus() {
        let rig = Rig()
        rig.session.start()
        rig.down(q, .command)
        for _ in 0..<3 { #expect(rig.down(q, .command, isRepeat: true)) }
        // ⌘ was released first, while Q is still down.
        #expect(rig.down(q, isRepeat: true))
        #expect(rig.chords.count == 1 && rig.focused)
        #expect(rig.up(q) && !rig.focused)
    }

    @Test func aNewPressAfterRecordingBelongsToTheApp() {
        let rig = Rig()
        rig.session.start()
        rig.down(a, .command)
        #expect(!rig.down(s, .command))
        #expect(!rig.session.isActive && !rig.focused)
        #expect(rig.chords == [ShortcutChord(keyCode: a, modifiers: .command)])
    }

    @Test func aKeyHeldBeforeTheClickIsIgnored() {
        let rig = Rig()
        rig.session.start()
        #expect(rig.down(49, isRepeat: true) && rig.up(49))
        #expect(rig.chords.isEmpty && rig.session.isRecording)
    }

    @Test(arguments: [ShortcutModifiers(), .command, .shift])
    func escapeCancelsAndItsRepeatsStayInTheField(modifiers: ShortcutModifiers) {
        let rig = Rig()
        rig.session.start()
        #expect(rig.down(escape, modifiers))
        #expect(!rig.session.isRecording)
        // Otherwise a held Escape would close the sheet behind the recorder.
        #expect(rig.down(escape, modifiers, isRepeat: true))
        #expect(rig.up(escape))
        #expect(rig.chords.isEmpty && !rig.session.isActive && !rig.focused)
    }

    @Test func unsupportedKeysAreRejectedAndRecordingContinues() {
        let rig = Rig()
        rig.session.start()
        #expect(rig.down(unsupported, .command))
        #expect(rig.chords.isEmpty && rig.session.isRecording && rig.session.notice == .unsupported)
        rig.down(a)
        #expect(rig.chords == [ShortcutChord(keyCode: a, modifiers: [])] && rig.session.notice == nil)
    }

    @Test func lockPreventsAndEndsRecording() {
        let rig = Rig()
        rig.unlocked = false
        rig.session.start()
        #expect(!rig.session.isActive && !rig.focused && rig.session.notice == .locked)

        rig.unlocked = true
        rig.session.start()
        rig.session.checkLock()
        #expect(rig.session.isRecording && rig.session.notice == nil)
        rig.unlocked = false
        rig.session.checkLock()
        #expect(!rig.session.isActive && !rig.focused)

        // The lock is also checked for the key itself, between two polls.
        rig.unlocked = true
        rig.session.start()
        rig.unlocked = false
        #expect(rig.down(a))
        #expect(rig.chords.isEmpty && !rig.session.isActive && !rig.focused)
    }

    @Test func recordingNeedsTheFocus() {
        let rig = Rig()
        rig.grantsFocus = false
        rig.session.start()
        #expect(!rig.session.isActive && rig.session.notice == .noFocus)
        #expect(!rig.down(a) && rig.chords.isEmpty)
    }

    @Test func losingTheFocusOrCancellingEndsRecording() {
        let rig = Rig()
        rig.session.start()
        rig.session.focusLost()
        // The new owner of the focus must keep it.
        #expect(!rig.session.isActive && rig.releases == 0)
        #expect(!rig.down(a))

        rig.session.start()
        rig.session.cancel()
        rig.session.cancel()
        #expect(!rig.session.isActive && !rig.focused && rig.releases == 1)
        #expect(!rig.down(a) && rig.chords.isEmpty)
    }

    // MARK: Field

    @Test func theFieldAcceptsFocusOnlyWhileActive() throws {
        let session = ShortcutSession(isUnlocked: { true })
        let field = FakeField(session: session)
        #expect(!field.acceptsFirstResponder && !field.canBecomeKeyView)
        session.start()
        #expect(field.focus && field.acceptsFirstResponder && !field.canBecomeKeyView)
        field.keyDown(with: try keyEvent(.keyDown, a))
        field.keyUp(with: try keyEvent(.keyUp, a))
        #expect(!field.focus && !field.acceptsFirstResponder)
    }

    @Test func theFieldClaimsKeyEquivalentsOnlyWithTheFocus() throws {
        let session = ShortcutSession(isUnlocked: { true })
        var chords: [ShortcutChord] = []
        session.onChord = { chords.append($0) }
        let field = FakeField(session: session)
        let save = try keyEvent(.keyDown, s, .command)
        #expect(!field.performKeyEquivalent(with: save))

        session.start()
        field.focus = false
        #expect(!field.performKeyEquivalent(with: save))
        #expect(chords.isEmpty)

        field.focus = true
        #expect(field.performKeyEquivalent(with: save))
        #expect(field.performKeyEquivalent(with: try keyEvent(.keyDown, s, .command, isRepeat: true)))
        #expect(chords == [ShortcutChord(keyCode: s, modifiers: .command)])
    }

    @Test func aFieldWithoutAWindowCannotRecord() {
        let session = ShortcutSession(isUnlocked: { true })
        let field = ShortcutFieldView(session: session)
        session.start()
        #expect(!session.isActive && session.notice == .noFocus && !field.isFocused)
    }

    @Test func removingOrHidingTheFieldEndsRecording() {
        let session = ShortcutSession(isUnlocked: { true })
        let field = FakeField(session: session)
        session.start()
        field.viewWillMove(toWindow: nil)
        #expect(!session.isActive && !field.focus)
        session.start()
        field.viewDidHide()
        #expect(!session.isActive && !field.focus)
    }
}

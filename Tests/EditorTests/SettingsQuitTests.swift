import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-051: quitting while a settings sheet has unsaved input. No window, alert or device is used.
@MainActor
struct SettingsQuitTests {
    @MainActor
    private final class Context {
        let model: EditorModel
        let defaults: UserDefaults
        /// Not the shared one, which belongs to the app.
        let settings = OpenSettings()
        var choice = QuitGuard.Choice.cancel
        private(set) var questions = 0
        private(set) var reveals = 0

        init(model: EditorModel, defaults: UserDefaults) {
            self.model = model
            self.defaults = defaults
        }

        func quit() -> Bool {
            let quitGuard = QuitGuard(ask: { _ in self.questions += 1; return self.choice },
                                      confirmTiming: { _ in false }, report: { _ in })
            return quitGuard.allowsQuit(model, settings: settings, reveal: { reveals += 1 })
        }

        func brightness() -> BrightnessSession {
            BrightnessSession(defaults: defaults, center: NotificationCenter()) { _ in false }
        }

        func longPress() -> LongPressSession {
            LongPressSession(model: model, defaults: defaults, center: NotificationCenter(), now: { 1_001 })
        }
    }

    private let timing = LongPressSettings(recognition: 55, cancellation: 180)
    private let custom = BrightnessSettings(enabled: true, normal: 70, locked: 5)

    private func using(legacy: Bool = false, _ check: (Context) throws -> Void) throws {
        let name = "ColaDeck.Tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        var board = Board(first: [])
        board.usesCommonTiming = !legacy
        try store.save(board)
        try check(Context(model: EditorModel(store: store), defaults: defaults))
    }

    @Test func dirtyDeckSettingsCancelTheQuit() throws {
        try using { context in
            let session = context.brightness()
            context.settings.opened(session)
            session.draft = custom
            context.model.draft.title = "입력 중"
            context.choice = .discard

            // Asking again while the dialog is open changes nothing.
            for attempt in 1...2 {
                let quits = context.quit()
                #expect(!quits && context.reveals == attempt && context.questions == 0)
                #expect(session.isAskingToClose && !session.isFinished && session.draft == custom)
            }
            session.close(.keepEditing)
            let quitsWhileEditing = context.quit()
            #expect(!quitsWhileEditing && session.isAskingToClose && session.draft == custom)

            // Only now is it the turn of the editor's own input.
            session.close(.discard)
            let quits = context.quit()
            #expect(quits && context.questions == 1 && context.reveals == 3)
            #expect(BrightnessSettings.load(from: context.defaults) == BrightnessSettings())
        }
    }

    @Test func dirtyLongPressSettingsCancelTheQuit() throws {
        try using { context in
            let session = context.longPress()
            context.settings.opened(session)
            session.draft = timing
            let quits = context.quit()
            #expect(!quits && context.reveals == 1 && session.isAskingToClose)
            #expect(session.draft == timing && context.model.layout.timing != timing)

            session.close(.apply)
            #expect(session.isFinished && context.model.layout.timing == timing)
            #expect(!context.settings.askBeforeQuit())
        }
    }

    @Test func invalidInputStaysProtected() throws {
        try using { context in
            let session = context.longPress(), invalid = LongPressSettings(recognition: 120, cancellation: 120)
            context.settings.opened(session)
            session.draft = invalid
            for _ in 0..<2 {
                let quits = context.quit()
                #expect(!quits && session.isAskingToClose)
                session.close(.apply)
                #expect(!session.isFinished && session.draft == invalid)
            }
        }
    }

    @Test func openComparisonGivesWayToTheQuestion() throws {
        try using(legacy: true) { context in
            let session = context.longPress()
            context.settings.opened(session)
            session.draft = timing
            session.apply()
            #expect(session.transition != nil)
            let quits = context.quit()
            #expect(!quits && session.transition == nil && session.isAskingToClose && session.draft == timing)
            #expect(!context.model.layout.usesCommonTiming)

            // Applying still needs consent to the comparison.
            session.close(.apply)
            #expect(session.transition != nil && !session.isFinished)
            session.confirmTransition()
            #expect(session.isFinished && context.model.layout.timing == timing)
            #expect(!context.settings.askBeforeQuit())
        }
    }

    @Test func cleanSheetsLeaveTheDecisionToTheEditor() throws {
        try using { context in
            let deck = context.brightness(), general = context.longPress()
            context.model.draft.title = "입력 중"
            context.settings.opened(deck)
            let cancelled = context.quit()
            #expect(!cancelled && context.questions == 1)

            context.settings.closed(deck)
            context.settings.opened(general)
            context.choice = .discard
            let quits = context.quit()
            #expect(quits && context.questions == 2 && context.reveals == 0)
            #expect(!deck.isAskingToClose && !deck.isFinished && !general.isAskingToClose && !general.isFinished)
        }
    }

    @Test func closedSheetsAreForgotten() throws {
        try using { context in
            let first = context.brightness(), second = context.longPress()
            first.draft = custom
            second.strength = .strong
            context.settings.opened(first)
            // The first one disappears only after the second one has appeared.
            context.settings.opened(second)
            context.settings.closed(first)
            let quits = context.quit()
            #expect(!quits && second.isAskingToClose && !first.isAskingToClose)

            context.settings.closed(second)
            let quitsAfterClosing = context.quit()
            #expect(quitsAfterClosing && context.reveals == 1)

            var released: BrightnessSession? = context.brightness()
            released?.draft = custom
            if let released { context.settings.opened(released) }
            released = nil
            #expect(!context.settings.askBeforeQuit())
        }
    }
}

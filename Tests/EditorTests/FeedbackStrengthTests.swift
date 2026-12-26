import Foundation
import Testing
import DeckCore
@testable import ColaDeck

/// Records the strength that was already saved whenever a change is posted.
@MainActor
private final class StrengthListener: NSObject {
    private let defaults: UserDefaults
    private(set) var seen: [FeedbackStrength] = []

    init(defaults: UserDefaults) {
        self.defaults = defaults
        super.init()
    }

    @objc func strengthChanged(_ note: Notification) {
        seen.append(FeedbackStrength.load(from: defaults))
    }
}

// AC-024: isolated defaults, notification center and board, never the user's own.
@MainActor
struct FeedbackStrengthTests {
    private struct Context {
        let session: LongPressSession
        let model: EditorModel
        let store: BoardStore
        let defaults: UserDefaults
        let center: NotificationCenter
        let listener: StrengthListener

        var saved: FeedbackStrength { FeedbackStrength.load(from: defaults) }
    }

    private let timing = LongPressSettings(recognition: 55, cancellation: 180)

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

        let center = NotificationCenter()
        let listener = StrengthListener(defaults: defaults)
        center.addObserver(listener, selector: #selector(StrengthListener.strengthChanged(_:)),
                           name: FeedbackStrength.changed, object: nil)
        defer { center.removeObserver(listener) }
        let model = EditorModel(store: store)
        let session = LongPressSession(model: model, defaults: defaults, center: center, now: { 1_001 })
        try check(Context(session: session, model: model, store: store, defaults: defaults,
                          center: center, listener: listener))
    }

    @Test func fallsBackAndPostsOnlyRealChanges() throws {
        try using { context in
            let defaults = context.defaults, center = context.center
            #expect(FeedbackStrength.allCases.map(\.title) == ["약하게", "기본", "강하게"])
            #expect(context.saved == .standard)
            let unchanged = FeedbackStrength.standard.save(to: defaults, center: center)
            #expect(!unchanged && defaults.object(forKey: FeedbackStrength.key) == nil)
            for strength in [FeedbackStrength.strong, .subtle, .standard] {
                let first = strength.save(to: defaults, center: center)
                let second = strength.save(to: defaults, center: center)
                #expect(first && !second && context.saved == strength)
            }
            #expect(context.listener.seen == [.strong, .subtle, .standard])
            defaults.set("unknown", forKey: FeedbackStrength.key)
            #expect(context.saved == .standard)
        }
    }

    @Test func savesOnlyWhenApplied() throws {
        try using { context in
            let session = context.session
            let before = context.model.layout
            session.strength = .strong
            #expect(session.isDirty && session.canApply && !session.canApplyTiming)
            session.requestClose()
            #expect(session.isAskingToClose && !session.isFinished)
            session.close(.keepEditing)
            #expect(session.strength == .strong && context.saved == .standard && context.listener.seen.isEmpty)

            session.apply()
            #expect(!session.isDirty && !session.canApply && !session.isFinished)
            #expect(session.notice?.kind == .success)
            #expect(context.saved == .strong && context.listener.seen == [.strong])
            #expect(context.model.layout == before)

            session.strength = .subtle
            session.requestClose()
            session.close(.discard)
            #expect(session.isFinished && session.strength == .strong)
            #expect(context.saved == .strong && context.listener.seen == [.strong])
        }
        try using { context in
            context.session.strength = .subtle
            context.session.requestClose()
            context.session.close(.apply)
            #expect(context.session.isFinished && context.saved == .subtle)
        }
    }

    @Test func invalidTimingSavesNothing() throws {
        try using { context in
            let session = context.session
            session.strength = .strong
            session.draft = LongPressSettings(recognition: 120, cancellation: 120)
            #expect(!session.canApply)
            session.apply()
            session.requestClose()
            session.close(.apply)
            #expect(!session.isFinished && session.isStrengthDirty && session.notice?.kind == .warning)
            #expect(context.saved == .standard && context.listener.seen.isEmpty)
        }
    }

    @Test func followsTheResultOfTheTiming() throws {
        try using { context in
            context.session.strength = .strong
            context.session.draft = timing
            context.session.apply()
            let board = try context.store.load()
            #expect(board.timing == timing && !context.session.isDirty)
            #expect(context.saved == .strong && context.listener.seen == [.strong])
        }
        try using { context in
            let session = context.session
            // Another program changed the file, so the board can no longer be saved.
            var other = context.model.layout
            _ = try other.addPage()
            try context.store.save(other)
            session.strength = .strong
            session.draft = timing
            session.apply(closing: true)
            #expect(session.notice?.kind == .failure && !session.isFinished)
            #expect(session.strength == .strong && session.draft == timing)
            #expect(context.saved == .standard && context.listener.seen.isEmpty)

            // The strength alone does not need the board.
            session.draft = session.board.timing
            #expect(context.model.readOnly && session.canApply)
            session.apply()
            let board = try context.store.load()
            #expect(context.saved == .strong && board == other)
        }
    }

    // AC-051
    @Test func failedSaveKeepsTheStrengthAsInput() throws {
        try using { context in
            let name = "ColaDeck.Tests." + UUID().uuidString
            let defaults = try #require(RefusingDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let session = LongPressSession(model: context.model, defaults: defaults, center: context.center,
                                           now: { 1_001 })
            session.strength = .strong
            session.requestClose()
            session.close(.apply)
            #expect(session.notice?.kind == .failure && !session.isFinished)
            #expect(session.strength == .strong && session.changesStrengthOnly)

            // The timing is saved with the board and does not depend on it.
            session.draft = timing
            session.apply(closing: true)
            let board = try context.store.load()
            #expect(board.timing == timing && !session.isTimingDirty)
            #expect(session.notice?.kind == .failure && !session.isFinished)
            #expect(session.strength == .strong && session.changesStrengthOnly)

            defaults.accepted = [FeedbackStrength.key]
            session.apply(closing: true)
            #expect(session.notice?.kind == .success && session.isFinished && !session.isDirty)
        }
    }

    @Test func strengthAloneNeverSwitchesALegacyBoard() throws {
        try using(legacy: true) { context in
            let session = context.session
            session.strength = .strong
            session.apply()
            #expect(session.transition == nil && context.saved == .strong)
            let unchanged = try context.store.load()
            #expect(!unchanged.usesCommonTiming && session.isLegacy)

            // The switch stays available, with or without another strength change.
            #expect(session.canApply && session.canApplyTiming)
            session.strength = .subtle
            session.applyTiming()
            #expect(session.transition != nil && context.saved == .strong)
            session.cancelTransition()
            #expect(session.strength == .subtle && context.saved == .strong)
            session.applyTiming()
            session.confirmTransition()
            let switched = try context.store.load()
            #expect(switched.usesCommonTiming && !session.isLegacy && !session.isDirty)
            #expect(context.saved == .subtle && context.listener.seen == [.strong, .subtle])
        }
    }

    @Test func boardChangesElsewhereKeepTheStrength() throws {
        try using { context in
            let session = context.session
            session.strength = .strong
            let applied = context.model.applyTiming(timing, expected: context.model.layout)
            #expect(applied)
            session.refresh()
            #expect(session.draft == timing && !session.isTimingDirty)
            #expect(session.strength == .strong && session.changesStrengthOnly && context.saved == .standard)
        }
    }
}

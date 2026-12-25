import Foundation
import Testing
import DeckCore
@testable import ColaDeck

struct PressPracticeTests {
    private let start: TimeInterval = 1_000

    private func attempt(_ settings: LongPressSettings, releasedAt time: TimeInterval) -> PressPractice.Attempt? {
        var practice = PressPractice()
        practice.begin(at: start, settings: settings)
        practice.release(at: time)
        return practice.attempts.first
    }

    @Test(arguments: [LongPressSettings(), LongPressSettings(recognition: 70, cancellation: 200),
                      LongPressSettings(recognition: 10, cancellation: 50),
                      LongPressSettings(recognition: 33, cancellation: 57),
                      LongPressSettings(recognition: 149, cancellation: 150)])
    func limitsAreInclusive(settings: LongPressSettings) throws {
        let timing = PressTiming.configured(settings)
        let long = start + timing.long, cancel = start + timing.cancel
        let cases: [(TimeInterval, PressPractice.Stage, PressPractice.Outcome)] = [
            (start, .short, .short), (long.nextDown, .short, .short), (long, .armed, .long),
            (cancel.nextDown, .armed, .long), (cancel, .cancelled, .cancelled), (cancel + 60, .cancelled, .cancelled),
        ]
        for (time, stage, outcome) in cases {
            var practice = PressPractice()
            let began = practice.begin(at: start, settings: settings)
            #expect(began)
            #expect(practice.stage(at: time) == stage)
            let result = try #require(attempt(settings, releasedAt: time))
            #expect(result.outcome == outcome && result.released == time - start && result.settings == settings)
        }
    }

    @Test func withoutCancellationTheLongPressRunsOnceWhileHeld() {
        let settings = LongPressSettings(cancellationEnabled: false)
        let long = start + PressTiming.configured(settings).long
        var practice = PressPractice()
        practice.begin(at: start, settings: settings)
        #expect(practice.stage(at: long.nextDown) == .short)
        #expect(practice.stage(at: long) == .ran)
        #expect(practice.stage(at: long + 500) == .ran)
        #expect(practice.isPressed && practice.attempts.isEmpty)
        practice.release(at: long + 500)
        practice.release(at: long + 501)
        #expect(practice.attempts.map(\.outcome) == [.immediateLong])
        #expect(attempt(settings, releasedAt: long.nextDown)?.outcome == .short)
    }

    @Test func interruptionNeverCountsAsARelease() {
        var practice = PressPractice()
        practice.interrupt(at: start)
        #expect(practice.attempts.isEmpty)

        practice.begin(at: start, settings: LongPressSettings())
        practice.interrupt(at: start + 0.5) // Armed, but not released.
        practice.release(at: start + 0.6)
        #expect(!practice.isPressed && practice.stage(at: start + 0.6) == .idle)
        #expect(practice.attempts.map(\.outcome) == [.interrupted])
        #expect(practice.attempts.first?.released == nil)

        // What already ran stays reported.
        practice.begin(at: start, settings: LongPressSettings(cancellationEnabled: false))
        practice.interrupt(at: start + 1)
        #expect(practice.attempts.first?.outcome == .immediateLong && practice.attempts.first?.released == nil)

        for time in [start - 1, .nan, .infinity] {
            practice.begin(at: start, settings: LongPressSettings())
            practice.release(at: time)
            #expect(!practice.isPressed && practice.attempts.first?.outcome == .interrupted)
        }
    }

    @Test func invalidSettingsStartNothing() {
        var practice = PressPractice()
        for settings in [LongPressSettings(recognition: 100, cancellation: 100),
                         LongPressSettings(recognition: 9), LongPressSettings(cancellation: 301)] {
            let began = practice.begin(at: start, settings: settings)
            #expect(!began)
        }
        practice.release(at: start + 1)
        #expect(!practice.isPressed && practice.attempts.isEmpty)
    }

    @Test func keepsOnlyRecentAttemptsNewestFirst() {
        var practice = PressPractice()
        for index in 0..<PressPractice.maxAttempts + 2 {
            practice.begin(at: start, settings: LongPressSettings())
            practice.release(at: start + Double(index) / 64)
        }
        #expect(practice.attempts.count == PressPractice.maxAttempts)
        #expect(practice.attempts.first?.released == Double(PressPractice.maxAttempts + 1) / 64)
        #expect(Set(practice.attempts.map(\.id)).count == PressPractice.maxAttempts)
    }

    @Test func elapsedTextNeverRoundsUpToALimit() {
        #expect(PressPractice.text(0.6999) == "0.69초")
        #expect(PressPractice.text((start + 0.7) - start) == "0.70초")
        #expect(PressPractice.text(0) == "0.00초")
    }
}

@MainActor
struct LongPressSessionTests {
    private let changed = LongPressSettings(recognition: 55, cancellation: 180, cancellationEnabled: false)

    /// Uses a temporary board with a recording key.
    private func using(legacy: Bool = false,
                       _ check: (LongPressSession, EditorModel, BoardStore) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        var board = Board(first: [])
        board.usesCommonTiming = !legacy
        var record = Entry(tile: Tile(title: "녹화", symbol: "star", colorIndex: 1))
        record.action = .obs(.record)
        try board.set(record, at: 1, on: board.normalStart)
        try store.save(board)
        let model = EditorModel(store: store)
        try check(LongPressSession(model: model, now: { 1_001 }), model, store)
    }

    @Test func savesOnlyWhenApplied() throws {
        try using { session, model, store in
            let before = model.layout
            #expect(!session.isDirty && !session.canApply)
            session.draft = changed
            #expect(session.isDirty && session.canApply)
            let unsaved = try store.load()
            #expect(unsaved == before)
            session.apply()
            let saved = try store.load()
            #expect(saved.timing == changed)
            #expect(!session.isDirty && !session.isFinished && session.notice?.kind == .success)
        }
    }

    @Test func rejectsInvalidRanges() throws {
        try using { session, model, store in
            let before = model.layout
            session.draft = LongPressSettings(recognition: 120, cancellation: 120)
            #expect(!session.canApply)
            session.apply()
            session.requestClose()
            session.close(.apply)
            #expect(!session.isFinished && session.isDirty && session.notice?.kind == .warning)
            let saved = try store.load()
            #expect(saved == before)
            session.beginPractice(at: 1_000)
            #expect(!session.practice.isPressed)
        }
    }

    @Test func closingAsksOnlyAboutChanges() throws {
        try using { session, _, _ in
            session.requestClose()
            #expect(session.isFinished && !session.isAskingToClose)
        }
        try using { session, model, store in
            let before = model.layout
            session.draft = changed
            session.requestClose()
            #expect(session.isAskingToClose && !session.isFinished)
            session.close(.keepEditing)
            #expect(!session.isAskingToClose && !session.isFinished && session.draft == changed)
            session.requestClose()
            session.close(.discard)
            #expect(session.isFinished && !session.isDirty)
            let saved = try store.load()
            #expect(saved == before)
        }
        try using { session, _, store in
            session.draft = changed
            session.requestClose()
            session.close(.apply)
            #expect(session.isFinished)
            let saved = try store.load()
            #expect(saved.timing == changed)
        }
    }

    @Test func firstTransitionNeedsConsent() throws {
        try using(legacy: true) { session, model, store in
            let before = model.layout
            #expect(session.isLegacy && !session.isDirty && session.canApply)
            session.draft = changed
            for closing in [false, true] {
                if closing {
                    session.requestClose()
                    session.close(.apply)
                } else {
                    session.apply()
                }
                let transition = try #require(session.transition)
                #expect(transition.board == before && transition.settings == changed && transition.closes == closing)
                #expect(transition.text == TimingComparison.settingsText(board: before, proposed: changed))
                #expect(model.timingComparison == nil)
                session.cancelTransition()
                session.confirmTransition()
                #expect(session.transition == nil && session.draft == changed && !session.isFinished)
                let unsaved = try store.load()
                #expect(unsaved == before)
            }

            session.close(.apply)
            session.confirmTransition()
            let saved = try store.load()
            #expect(session.isFinished && saved.usesCommonTiming && saved.timing == changed)
        }
    }

    @Test func legacyBoardCanSwitchWithIdenticalValues() throws {
        try using(legacy: true) { session, _, store in
            let timing = session.draft
            session.apply()
            #expect(session.transition != nil)
            session.confirmTransition()
            let saved = try store.load()
            #expect(saved.usesCommonTiming && saved.timing == timing)
            #expect(!session.isLegacy && !session.canApply && !session.isFinished)
        }
    }

    /// Files from before the new defaults leave out `timing`. Practice, comparison and saving must agree.
    @Test func missingTimingDependsOnTheBoard() throws {
        let old = LongPressSettings(recognition: 70, cancellation: 200)
        for (legacy, expected) in [(false, old), (true, LongPressSettings())] {
            let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appending(path: "board.json")
            let store = BoardStore(url: url)
            var board = Board(first: [])
            board.usesCommonTiming = !legacy
            try store.save(board)
            let file = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
            var root = try #require(file as? [String: Any])
            var fields = try #require(root["board"] as? [String: Any])
            fields["timing"] = nil
            root["board"] = fields
            let original = try JSONSerialization.data(withJSONObject: root)
            try original.write(to: url)

            let model = EditorModel(store: store)
            let session = LongPressSession(model: model, now: { 1_001 })
            #expect(session.draft == expected && !session.isTimingDirty && session.canApplyTiming == legacy)
            session.beginPractice(at: 1_000)
            session.releasePractice(at: 1_000.5)
            let outcome: PressPractice.Outcome = legacy ? .long : .short
            #expect(session.practice.attempts.first?.outcome == outcome)
            let unchanged = try Data(contentsOf: url)
            #expect(unchanged == original)

            // An old common board needs a real change; a legacy one adopts the new defaults as shown.
            session.draft = LongPressSettings()
            session.applyTiming()
            #expect((session.transition != nil) == legacy)
            #expect(session.transition?.text.contains("변경: 0.30초부터 길게, 1.00초부터 취소") != false)
            session.confirmTransition()
            let saved = try store.load()
            #expect(saved.usesCommonTiming && saved.timing == LongPressSettings())
        }
    }

    @Test func staleConsentIsNeverApplied() throws {
        try using(legacy: true) { session, model, store in
            session.draft = changed
            session.apply()
            model.addPage()
            session.confirmTransition() // Before the sheet noticed the change.
            #expect(session.notice?.kind == .failure && session.draft == changed && session.board == model.layout)
            let afterStaleConfirm = try store.load()
            #expect(!afterStaleConfirm.usesCommonTiming)

            session.apply()
            model.addPage()
            session.refresh()
            #expect(session.transition == nil && session.notice?.kind == .warning)

            model.addPage()
            session.apply()
            #expect(session.transition == nil && session.draft == changed)
            let afterStaleApply = try store.load()
            #expect(!afterStaleApply.usesCommonTiming)
        }
    }

    @Test func practiceFollowsTheDraftAndSavesNothing() throws {
        try using { session, model, store in
            let before = model.layout
            session.draft = LongPressSettings(recognition: 30, cancellation: 60)
            session.beginPractice(at: 1_000)
            session.releasePractice(at: 1_000.5)
            #expect(session.practice.attempts.first?.outcome == .long)

            session.beginPractice(at: 1_000.75)
            session.draft.recognition = 40
            #expect(!session.practice.isPressed)
            session.releasePractice(at: 1_001)
            #expect(session.practice.attempts.map(\.outcome) == [.interrupted, .long])
            #expect(model.layout == before)
            let saved = try store.load()
            #expect(saved == before)
        }
    }
}

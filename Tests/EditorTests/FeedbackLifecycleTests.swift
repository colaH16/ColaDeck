import DeckCore
import Foundation
import Testing
@testable import ColaDeck

struct PressFeedbackTests {
    private let neighborTail = PressFeedback.neighborTail
    private let keyTail = PressFeedback.keyTail

    private func pressed(_ key: Int = 7, at time: TimeInterval = 10) -> PressFeedback {
        var state = PressFeedback()
        state.press([key], at: time)
        return state
    }

    @Test func tailsStartAtThePhysicalReleaseForEveryPhase() {
        for phase in [NeighborFeedback.Phase.pressed, .cancelled, .stopRequested, .folderOpened] {
            var state = pressed()
            state.mark(phase, key: 7, now: 10.1)
            state.expire(now: 1_000)
            #expect(state.deadline == nil)
            #expect(state.presses.first?.neighbors == true)

            state.observe([], at: 1_000)
            state.expire(now: 1_000 + neighborTail - 0.001)
            #expect(state.presses.first?.neighbors == true)
            state.expire(now: 1_000 + neighborTail)
            #expect(state.presses.first?.neighbors == false)
            #expect(state.presses.first?.phase == phase)
            state.expire(now: 1_000 + keyTail - 0.001)
            #expect(state.presses.count == 1)
            state.expire(now: 1_000 + keyTail)
            #expect(state.presses.isEmpty)
        }
    }

    @Test func repeatedReportsDoNotExtendTheCountdown() {
        var state = pressed()
        state.observe([], at: 11)
        state.observe([], at: 11.1)
        state.mark(.stopRequested, key: 7, started: 10, now: 11.1)
        #expect(state.deadline == 11 + neighborTail)
        #expect(state.presses.first?.phase == .stopRequested)
    }

    @Test func warningLastsOnlyWhileArmed() {
        var state = pressed()
        state.mark(.warning, key: 7, now: 10.7)
        #expect(state.presses.first?.phase == .warning)
        state.observe([], at: 11)
        #expect(state.presses.first?.phase == .pressed)
        state.mark(.warning, key: 7, now: 11)
        #expect(state.presses.first?.phase == .pressed)
        // A release exactly at the limit is reported right after it.
        state.mark(.cancelled, key: 7, now: 11)
        #expect(state.presses.first?.phase == .cancelled)
        state.disarm()
        #expect(state.presses.first?.phase == .cancelled)
    }

    @Test func lateRequestNeverTouchesANewerOrExpiredPress() {
        var state = pressed()
        state.observe([], at: 10.1)
        state.press([7], at: 10.2)
        state.mark(.stopRequested, key: 7, started: 10, now: 10.3)
        #expect(state.presses == [PressFeedback.Press(key: 7, started: 10.2)])

        state.observe([], at: 10.4)
        state.mark(.stopRequested, key: 7, started: 10.2, now: 10.4 + keyTail)
        #expect(state.presses.isEmpty)
    }

    @Test func newPressTakesTheNeighborsForGood() {
        var state = pressed(3)
        state.mark(.warning, key: 3, now: 10.7)
        state.press([8], at: 11)
        #expect(state.presses.map(\.key) == [3, 8])
        #expect(state.presses.map(\.neighbors) == [false, true])
        #expect(state.presses.first?.phase == .pressed)

        state.observe([3], at: 11.1)
        state.expire(now: 20)
        #expect(state.presses.map(\.key) == [3])
        #expect(state.presses.first?.neighbors == false)
        #expect(state.deadline == nil)
        state.observe([], at: 21)
        #expect(state.deadline == 21 + keyTail)
    }

    @Test func newPressReplacesAReleasedOne() {
        var state = pressed(3)
        state.observe([], at: 10.1)
        state.press([8], at: 10.2)
        #expect(state.presses == [PressFeedback.Press(key: 8, started: 10.2)])
        // A report from before the press cannot release it.
        state.observe([], at: 10.15)
        #expect(state.deadline == nil)
    }

    @Test func pageChangeKeepsOnlyThePressThatCausedIt() {
        var state = pressed(3)
        state.press([8], at: 11)
        state.carry(8, started: 11, as: .folderOpened, now: 11)
        #expect(state.presses == [PressFeedback.Press(key: 8, started: 11, phase: .folderOpened)])
        state.carry(8, started: 10, as: .folderOpened, now: 11)
        #expect(state.presses.isEmpty)
    }

    @Test func keysPressedTogetherHaveNoNeighbors() {
        var state = pressed(1)
        state.press([3, 8], at: 11)
        #expect(state.presses.map(\.key) == [1, 3, 8])
        #expect(state.presses.allSatisfy { !$0.neighbors })

        // Releasing one does not make the other the newest.
        state.observe([8], at: 12)
        state.expire(now: 12 + keyTail)
        #expect(state.presses.map(\.key) == [8])
        #expect(state.presses.first?.neighbors == false)

        state.press([5], at: 13)
        #expect(state.presses.map(\.key) == [8, 5])
        #expect(state.presses.map(\.neighbors) == [false, true])
    }

    @Test(arguments: [FeedbackService.home, .discord, .obs])
    func lostConnectionResetsOnlyItsOwnPhases(_ service: FeedbackService) {
        for phase in [NeighborFeedback.Phase.warning, .stopRequested] {
            var state = pressed()
            state.mark(phase, key: 7, started: 10, service: service, now: 10.7)
            for other in [FeedbackService.home, .discord, .obs] where other != service { state.drop(other) }
            #expect(state.presses.first?.phase == phase)
            state.drop(service)
            #expect(state.presses.first?.phase == .pressed)
            #expect(state.presses.first?.neighbors == true)
            #expect(state.deadline == nil)
        }
    }

    @Test func lostConnectionKeepsLocalPhases() {
        for phase in [NeighborFeedback.Phase.warning, .cancelled, .folderOpened] {
            var state = pressed()
            state.mark(phase, key: 7, now: 10.7)
            state.drop(.home)
            #expect(state.presses.first?.phase == phase)
        }
        var state = pressed()
        state.mark(.cancelled, key: 7, service: .obs, now: 12)
        state.drop(.obs)
        #expect(state.presses.first?.phase == .cancelled)
    }

    @Test func lateMarksOfALostConnectionAreIgnored() {
        var state = pressed()
        state.drop(.home)
        state.mark(.warning, key: 7, started: 10, service: .home, now: 10.7)
        state.mark(.stopRequested, key: 7, started: 10, service: .home, now: 10.8)
        #expect(state.presses.first?.phase == .pressed)
        // The other gesture of the same key may use another service.
        state.mark(.stopRequested, key: 7, started: 10, service: .discord, now: 10.9)
        #expect(state.presses.first?.phase == .stopRequested)
        state.drop(.home)
        #expect(state.presses.first?.phase == .stopRequested)
    }

    @Test func newPressStartsWithoutTheEarlierLoss() {
        var state = pressed()
        state.drop(.discord)
        state.observe([], at: 10.1)
        state.press([7], at: 10.2)
        state.mark(.stopRequested, key: 7, started: 10, service: .discord, now: 10.3)
        #expect(state.presses == [PressFeedback.Press(key: 7, started: 10.2)])
        state.mark(.stopRequested, key: 7, started: 10.2, service: .discord, now: 10.3)
        #expect(state.presses.first?.phase == .stopRequested)
    }

    @Test func lostConnectionKeepsTheCountdown() {
        var state = pressed()
        state.mark(.stopRequested, key: 7, started: 10, service: .home, now: 10)
        state.observe([], at: 11)
        state.expire(now: 11.1)
        state.drop(.home)
        #expect(state.presses.first?.phase == .pressed)
        #expect(state.deadline == 11 + neighborTail)
        state.expire(now: 11 + neighborTail)
        #expect(state.deadline == 11 + keyTail)
    }

    @Test func onlyConnectedActionsDependOnAService() {
        #expect(FeedbackService(.obs(.record)) == .obs)
        #expect(FeedbackService(.obs(.buffer)) == .obs)
        #expect(FeedbackService(.discord(DiscordBinding(.mute))) == .discord)
        for action in [KeyAction.obs(.launch), .folder(UUID()), .previousPage, .nextPage] {
            #expect(FeedbackService(action) == nil)
        }
        #expect(FeedbackService(nil) == nil)
    }
}

@MainActor
private final class FakeTime {
    var now: TimeInterval = 100
    private(set) var pauses = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Ignores cancellation, like a timer that fires just as it is cancelled.
    func pause(_: TimeInterval) async {
        pauses += 1
        await withCheckedContinuation { waiting.append($0) }
    }

    func settle() async { for _ in 0..<50 { await Task.yield() } }

    func advance(to time: TimeInterval) async {
        await settle()
        now = time
        let due = waiting
        waiting = []
        for wait in due { wait.resume() }
        await settle()
    }
}

@MainActor
struct FeedbackLifecycleTests {
    private let time: FakeTime
    private let feedback: FeedbackLifecycle

    init() {
        let time = FakeTime()
        self.time = time
        feedback = FeedbackLifecycle(clock: { time.now }, pause: { await time.pause($0) })
    }

    @Test func noTimerRunsWhileTheKeyIsDown() async {
        feedback.press([7], at: 100)
        feedback.mark(.cancelled, key: 7)
        await time.settle()
        #expect(time.pauses == 0)
        await time.advance(to: 500)
        #expect(feedback.state.presses.first?.phase == .cancelled)
    }

    @Test func timerRemovesNeighborsThenTheKey() async {
        var changes = 0
        feedback.onChange = { changes += 1 }
        feedback.press([7], at: 100)
        feedback.observe([], at: 100)
        #expect(changes == 1) // The countdown itself is not visible.

        await time.advance(to: 100.1) // Fires early.
        #expect(feedback.state.presses.first?.neighbors == true)
        await time.advance(to: 100 + PressFeedback.neighborTail)
        #expect(feedback.state.presses.first?.neighbors == false)
        await time.advance(to: 100 + PressFeedback.keyTail)
        #expect(feedback.state.presses.isEmpty)
        #expect(changes == 3)
    }

    @Test func staleTimerCannotEndANewPressOfTheSameKey() async {
        feedback.press([7], at: 100)
        feedback.observe([], at: 100)
        await time.settle()
        #expect(time.pauses == 1)
        time.now = 100.1
        feedback.press([7], at: 100.1)
        await time.advance(to: 200)
        #expect(feedback.state.presses == [PressFeedback.Press(key: 7, started: 100.1)])
    }

    @Test func releaseHandledLateDoesNotExtendTheDisplay() {
        feedback.press([7], at: 100)
        time.now = 100.3
        feedback.observe([], at: 100.1)
        #expect(feedback.state.presses.first?.neighbors == false)
        time.now = 101
        feedback.mark(.stopRequested, key: 7, started: 100)
        #expect(feedback.state.presses.isEmpty)
    }

    @Test func releaseFromTheFutureCountsAsNow() {
        feedback.press([7], at: 100)
        feedback.observe([], at: 900)
        #expect(feedback.state.presses.first?.released == 100)
    }

    @Test func obsHintsOnlyWarnOrCancel() {
        feedback.press([7], at: 100)
        feedback.followOBS(NeighborFeedback(key: 7, phase: .stopRequested))
        #expect(feedback.state.presses.first?.phase == .pressed)
        feedback.followOBS(NeighborFeedback(key: 7, phase: .warning))
        #expect(feedback.state.presses.first?.phase == .warning)
        feedback.followOBS(nil)
        #expect(feedback.state.presses.first?.phase == .pressed)

        for phase in [NeighborFeedback.Phase.cancelled, .stopRequested, .folderOpened] {
            feedback.mark(phase, key: 7, started: 100)
            feedback.followOBS(nil)
            #expect(feedback.state.presses.first?.phase == phase)
        }
    }

    @Test func onlyALostOrReplacedConnectionResetsFeedback() {
        feedback.follow(.home, connection: 1)
        feedback.press([7], at: 100)
        feedback.mark(.warning, key: 7, started: 100, service: .home)
        var changes = 0
        feedback.onChange = { changes += 1 }
        feedback.follow(.home, connection: 1)
        feedback.follow(.obs, connection: nil)
        feedback.follow(.obs, connection: 0)
        feedback.follow(.obs, connection: nil)
        #expect(feedback.state.presses.first?.phase == .warning)
        #expect(changes == 0)

        feedback.follow(.home, connection: 2)
        #expect(feedback.state.presses.first?.phase == .pressed)
        #expect(changes == 1)
        feedback.mark(.warning, key: 7, started: 100, service: .home)
        #expect(feedback.state.presses.first?.phase == .pressed)
        #expect(changes == 1)
    }

    /// AC-024: the warning follows the gesture. Only a replaced connection (2) suppresses it.
    @Test(arguments: [UInt64(1), UInt64(2)])
    func homeLongPressWarnsOnTheConnectionOfItsKeyDown(_ connection: UInt64) throws {
        let kept = connection == 1
        var entry = Entry(tile: Tile(title: "방", symbol: "star", colorIndex: 1), visible: true)
        entry.longAction = .ha(HABinding(serverID: UUID(), entityID: "light.room"))
        var keys = HAKeys()

        feedback.follow(.home, connection: 1)
        feedback.press([0], at: 100)
        let down = keys.input(down: [0], held: [0], physical: [0], entries: [entry], commonTiming: true,
                              settings: LongPressSettings(recognition: 70, cancellation: 200), generation: 1, outputs: OBSKeys.Targets(), now: 100)
        #expect(down == .none)
        let press = try #require(keys.press)
        let service = FeedbackService(press.action(longPress: true))
        #expect(service == .home)

        // A resync reports the same connection again.
        feedback.follow(.home, connection: connection)
        time.now = 100.8
        let recognized = keys.elapsed(now: 100.8)
        #expect(recognized == .armed(0))
        feedback.mark(.warning, key: 0, started: press.started, service: service)
        #expect(feedback.state.presses.first?.phase == (kept ? .warning : .pressed))

        time.now = 101
        feedback.observe([], at: 101)
        let released = keys.input(down: [], held: [], physical: [], entries: [entry], commonTiming: true,
                                  generation: connection, outputs: OBSKeys.Targets(), now: 101)
        #expect(released == .run(press, longPress: true))
        #expect((press.generation == connection) == kept)
        // Even a late request mark cannot decorate a press from the lost connection.
        feedback.mark(.stopRequested, key: 0, started: press.started, service: service)
        #expect(feedback.state.presses.first?.phase == (kept ? .stopRequested : .pressed))
    }

    @Test func reconnectingDoesNotRestoreAnOldPress() {
        feedback.follow(.discord, connection: 0)
        feedback.press([7], at: 100)
        feedback.mark(.stopRequested, key: 7, started: 100, service: .discord)
        feedback.follow(.discord, connection: nil)
        feedback.follow(.discord, connection: 0)
        feedback.mark(.stopRequested, key: 7, started: 100, service: .discord)
        #expect(feedback.state.presses.first?.phase == .pressed)

        time.now = 101
        feedback.press([7], at: 101)
        feedback.follow(.discord, connection: 0)
        feedback.mark(.stopRequested, key: 7, started: 101, service: .discord)
        #expect(feedback.state.presses.first?.phase == .stopRequested)
    }

    @Test func clearingDropsLaterResults() {
        var changes = 0
        feedback.press([7], at: 100)
        feedback.onChange = { changes += 1 }
        feedback.clear()
        feedback.clear()
        feedback.mark(.stopRequested, key: 7, started: 100)
        feedback.observe([], at: 100)
        #expect(feedback.state == PressFeedback())
        #expect(changes == 1)
    }
}

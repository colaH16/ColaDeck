import DeckCore
import Foundation
import Testing
@testable import ColaDeck

@Suite("Discord key state machine")
struct DiscordKeysTests {
    private typealias End = DiscordKeys.End

    private func voice(muted: Bool = false, deaf: Bool = false, mode: String = "VOICE_ACTIVITY") -> DiscordVoice {
        DiscordVoice(["mute": muted, "deaf": deaf, "mode": ["type": mode]])!
    }

    private func pressed(_ action: DiscordAction, _ voice: DiscordVoice, optIn: Bool = false,
                         visible: Bool = true, session: ConsoleSession = .unlocked) -> DiscordKeys {
        var keys = DiscordKeys()
        keys.begin(DiscordBinding(action, muteWhileLocked: optIn), key: 1, visible: visible,
                   session: session, voice: voice, time: 10)
        return keys
    }

    private func write(_ keys: inout DiscordKeys, _ voice: DiscordVoice,
                       session: ConsoleSession = .unlocked, now: Double = 10.1) -> DiscordChange? {
        keys.startWrite(voice: voice, session: session, now: now)
    }

    /// A temporary press whose write has been sent, but not yet ended.
    private func holding(_ action: DiscordAction) throws -> DiscordKeys {
        let before = voice(muted: action == .talk)
        var keys = pressed(action, before)
        let change = try #require(write(&keys, before))
        #expect(change == DiscordChange.mute(action == .silence))
        keys.expect(before.changingMute(to: change.value))
        return keys
    }

    // AC-002: locked mute needs opt-in and visibility, and can never unmute.
    @Test func lockedMutePermissions() {
        #expect(pressed(.mute, voice(), optIn: true, session: .locked).press?.change == DiscordChange.mute(true))
        #expect(!pressed(.mute, voice(), session: .locked).busy)
        #expect(!pressed(.mute, voice(), optIn: true, visible: false, session: .locked).busy)
        #expect(!pressed(.mute, voice(muted: true), optIn: true, session: .locked).busy)
    }

    // AC-002: no other action works while locked; nothing works when the session is unknown.
    @Test(arguments: DiscordAction.allCases)
    func restrictedSessions(action: DiscordAction) {
        let before = voice(muted: action == .talk)
        if action != .mute { #expect(!pressed(action, before, optIn: true, session: .locked).busy) }
        #expect(!pressed(action, before, optIn: true, session: .unknown).busy)
    }

    // AC-009: toggles invert the current value, need no channel, and never restore.
    @Test(arguments: [false, true])
    func toggles(on: Bool) {
        for (action, before, expected) in [
            (DiscordAction.mute, voice(muted: on), DiscordChange.mute(!on)),
            (DiscordAction.deafen, voice(deaf: on), DiscordChange.deaf(!on)),
        ] {
            var keys = pressed(action, before)
            keys.release()
            #expect(!keys.released)
            let change = write(&keys, before)
            #expect(change == expected)
            #expect(keys.end(voice: before, session: .unlocked) == End.none)
        }
    }

    // AC-010/011: both supported input modes and either initial mute state work.
    @Test(arguments: [DiscordAction.talk, .silence])
    func temporaryPreconditions(action: DiscordAction) {
        let muted = action == .talk
        #expect(pressed(action, voice(muted: muted)).press?.change == DiscordChange.mute(!muted))
        #expect(pressed(action, voice(muted: !muted)).busy)
        #expect(!pressed(action, voice(muted: muted, deaf: true)).busy)
        #expect(pressed(action, voice(muted: muted, mode: "PUSH_TO_TALK")).busy)
        #expect(!pressed(action, voice(muted: muted, mode: "UNKNOWN")).busy)
    }

    // AC-012: a normal release restores the original value, even after a channel move.
    @Test(arguments: [DiscordAction.talk, .silence])
    func normalRelease(action: DiscordAction) throws {
        var keys = try holding(action)
        let during = voice(muted: action == .silence)
        keys.observe(during)
        #expect(keys.end(voice: during, session: .unlocked) == End.none)
        keys.release()
        #expect(keys.end(voice: during, session: .unlocked)
            == End.restore(.mute(action == .talk)))
    }

    // AC-012: key-up or cancel before the write prevents it entirely.
    @Test(arguments: [false, true])
    func endedBeforeWrite(cancel: Bool) {
        let before = voice(muted: true)
        var keys = pressed(.talk, before)
        if cancel { keys.cancel() } else { keys.release() }
        let change = write(&keys, before)
        #expect(change == nil)
        #expect(!keys.sent)
        #expect(keys.end(voice: before, session: .unlocked) == End.none)
    }

    // AC-012: cancelling in flight only re-mutes talk on the same authenticated connection.
    @Test func cancelInFlight() throws {
        var talk = try holding(.talk)
        talk.cancel()
        #expect(talk.end(voice: voice(), session: .unlocked) == End.restore(.mute(true)))
        var silence = try holding(.silence)
        silence.cancel()
        #expect(silence.end(voice: voice(muted: true), session: .unlocked) == End.none)
    }

    // AC-012: locking during a hold re-mutes talk but never unmutes silence.
    @Test func lockDuringHold() throws {
        var talk = try holding(.talk)
        var silence = try holding(.silence)
        talk.release()
        silence.release()
        #expect(talk.end(voice: voice(), session: .locked) == End.restore(.mute(true)))
        #expect(silence.end(voice: voice(muted: true), session: .locked) == End.none)
        #expect(talk.end(voice: voice(), session: .unknown) == End.uncertain)
    }

    // AC-012: a disconnect leaves an open microphone uncertain.
    @Test func disconnect() throws {
        var noVoice = try holding(.talk)
        noVoice.observe(nil)
        #expect(noVoice.external)
        #expect(noVoice.end(voice: voice(), session: .unlocked) == End.uncertain)
    }

    // AC-012: an external change loses ownership permanently, even if the value returns.
    @Test func externalChanges() throws {
        var keys = try holding(.talk)
        keys.observe(voice(muted: true))
        keys.observe(voice())
        keys.release()
        #expect(keys.external)
        #expect(keys.end(voice: voice(), session: .unlocked) == End.uncertain)
        #expect(keys.end(voice: voice(muted: true), session: .unlocked) == End.none)

        var unsent = pressed(.talk, voice(muted: true))
        unsent.observe(voice())
        let change = write(&unsent, voice(muted: true))
        #expect(change == nil)
    }

    // AC-012: a foreign key cancels, and a later key-up does not undo that.
    @Test func releaseDoesNotUndoACancellation() throws {
        var keys = try holding(.silence)
        keys.cancel()
        keys.release()
        #expect(keys.cancelled && keys.released)
        #expect(keys.end(voice: voice(muted: true), session: .unlocked) == End.none)
    }

    @Test func overlapNeverUnmutes() throws {
        var silence = try holding(.silence)
        silence.keepMuted()
        silence.release()
        #expect(silence.end(voice: voice(muted: true), session: .unlocked) == End.none)
        var talk = try holding(.talk)
        talk.replace()
        #expect(talk.finishing && !talk.interrupted)
        #expect(talk.end(voice: voice(), session: .unlocked) == End.restore(.mute(true)))
    }

    // Only the mute of an overlap may still be written after its release or late.
    @Test func overlapMayStillMuteButNeverOpen() {
        var silence = pressed(.silence, voice())
        silence.replace()
        let muted = write(&silence, voice(), now: 12)
        #expect(muted == DiscordChange.mute(true))

        var talk = pressed(.talk, voice())
        talk.replace()
        let opened = write(&talk, voice())
        #expect(opened == nil && talk.lacksMute)

        var cancelled = pressed(.silence, voice())
        cancelled.replace()
        cancelled.cancel()
        let late = write(&cancelled, voice())
        #expect(late == nil && !cancelled.lacksMute)
    }

    @Test func onlyAContinuedMuteMayStartLate() {
        var held = pressed(.silence, voice())
        held.continueMute()
        let late = write(&held, voice(), now: 12)
        #expect(late == DiscordChange.mute(true))

        // Left muted for this press, so its release still has to unmute.
        var released = pressed(.silence, voice(muted: true))
        released.continueMute()
        released.release()
        let kept = write(&released, voice(muted: true))
        #expect(kept == DiscordChange.mute(true))
        #expect(released.end(voice: voice(muted: true), session: .unlocked) == End.restore(.mute(false)))

        var open = pressed(.silence, voice())
        open.continueMute()
        open.release()
        let needless = write(&open, voice())
        #expect(needless == nil)

        var talk = pressed(.talk, voice(muted: true))
        talk.continueMute()
        let stale = write(&talk, voice(muted: true), now: 12)
        #expect(stale == nil)
    }

    // AC-012: stale time, voice or session blocks the write.
    @Test func staleInputs() {
        let before = voice(muted: true)
        var keys = pressed(.talk, before)
        let rejected = [
            write(&keys, before, now: 10.5), write(&keys, before, now: 9.9),
            write(&keys, voice()), write(&keys, before, session: .locked),
        ]
        #expect(rejected.allSatisfy { $0 == nil })
        #expect(!keys.sent)
        let fresh = write(&keys, before, now: 10.49)
        #expect(fresh == DiscordChange.mute(false))
    }

    // AC-012: a duplicate down is never queued, and one press writes at most once.
    @Test func duplicateDown() throws {
        var keys = try holding(.talk)
        keys.begin(DiscordBinding(.deafen), key: 2, visible: true, session: .unlocked, voice: voice(), time: 11)
        #expect(keys.press?.key == 1)
        #expect(keys.press?.action == DiscordAction.talk)
        let again = write(&keys, voice(muted: true))
        #expect(again == nil)
    }
}

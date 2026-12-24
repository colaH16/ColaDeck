import Foundation
import Testing
@testable import ColaDeck

private typealias Commands = [(OBSRequest, String)]

private let allRequests = Set(OBSRequest.allCases.map { $0.rawValue })
private let savedNotice = "리플레이 저장 이벤트를 관찰했습니다."
private let splitNotice = "녹화 파일 전환 이벤트를 관찰했습니다."
private let startedNotice = "녹화가 시작된 상태를 확인했습니다."

private func names(_ commands: Commands) -> [OBSRequest] { commands.map { $0.0 } }

private func identifier(_ commands: Commands, _ request: OBSRequest) throws -> String {
    let match = commands.first { $0.0 == request }
    let command = try #require(match)
    return command.1
}

private func ack(_ id: String, _ request: OBSRequest, code: Int = 100) -> OBSMessage {
    .response(id: id, request: request, code: code, data: .none)
}

private func recordStatus(_ id: String, _ active: Bool, paused: Bool = false) -> OBSMessage {
    .response(id: id, request: .recordStatus, code: 100, data: .recording(active: active, paused: paused))
}

private func bufferStatus(_ id: String, _ active: Bool) -> OBSMessage {
    .response(id: id, request: .bufferStatus, code: 100, data: .buffer(active))
}

private func connected(
    recording: Bool = false, buffer: Bool = false, available: Set<String> = allRequests
) throws -> OBSState {
    var state = OBSState()
    let version = try identifier(state.start(now: 0), .version)
    let queries = try state.receive(
        .response(id: version, request: .version, code: 100, data: .available(available)), now: 0)
    for (request, id) in queries {
        let reply = request == .recordStatus ? recordStatus(id, recording) : bufferStatus(id, buffer)
        _ = try state.receive(reply, now: 0)
    }
    return state
}

/// Performs an action through fresh verification and returns the mutation ID.
private func send(
    _ request: OBSRequest, active: Bool, in state: inout OBSState, now: TimeInterval
) throws -> String {
    let isRecord = [.startRecord, .stopRecord, .split].contains(request)
    let queries = state.perform(request, now: now)
    let query = try identifier(queries, isRecord ? .recordStatus : .bufferStatus)
    let reply = isRecord ? recordStatus(query, active) : bufferStatus(query, active)
    return try identifier(try state.receive(reply, now: now), request)
}

@Suite struct OBSStateTests {
    @Test func handshakeReadsBothOutputs() throws {
        var state = OBSState()
        let start = state.start(now: 0)
        #expect(names(start) == [.version])
        #expect(!state.ready)
        let version = try identifier(start, .version)
        let queries = try state.receive(
            .response(id: version, request: .version, code: 100, data: .available(allRequests)), now: 1)
        #expect(names(queries) == [.recordStatus, .bufferStatus])
        #expect(!state.ready)
        #expect(state.recording == nil)
        #expect(state.buffer == nil)
        _ = try state.receive(recordStatus(try identifier(queries, .recordStatus), true, paused: true), now: 1)
        _ = try state.receive(bufferStatus(try identifier(queries, .bufferStatus), true), now: 1)
        #expect(state.ready)
        #expect(state.recording == .paused)
        #expect(state.buffer == true)
    }

    @Test func lateVerificationCannotControlEvenBeforeTimerFires() throws {
        var state = try connected(recording: true)
        let id = try identifier(state.perform(.stopRecord, now: 1), .recordStatus)
        let commands = try state.receive(recordStatus(id, true), now: 6.01)
        #expect(commands.isEmpty)
        #expect(!state.recordBusy && state.recording == nil)
    }

    @Test func crossedInitialEventRequiresFreshStatus() throws {
        var state = OBSState()
        let id = try identifier(state.start(now: 0), .version)
        _ = try state.receive(.recording(active: true, paused: false), now: 0)
        let first = try state.receive(.response(id: id, request: .version, code: 100, data: .available(allRequests)), now: 1)
        _ = try state.receive(bufferStatus(try identifier(first, .bufferStatus), true), now: 1)
        let newer = try state.receive(.recording(active: true, paused: false), now: 2)
        _ = try state.receive(recordStatus(try identifier(first, .recordStatus), false), now: 2)
        #expect(!state.ready)
        #expect(state.perform(.stopRecord, now: 2).isEmpty)
        _ = try state.receive(recordStatus(try identifier(newer, .recordStatus), true), now: 3)
        #expect(state.ready && state.recording == .recording)
    }

    @Test func handshakeFailuresThrow() throws {
        var slow = OBSState()
        _ = slow.start(now: 0)
        #expect(throws: OBSFailure.timeout) { _ = try slow.tick(now: 5) }

        var refused = OBSState()
        let id = try identifier(refused.start(now: 0), .version)
        #expect(throws: OBSFailure.rejected(207)) { _ = try refused.receive(ack(id, .version, code: 207), now: 1) }
        #expect(!refused.ready)
    }

    @Test func actionVerifiesFirstAndIgnoresDuplicates() throws {
        var state = try connected()
        let first = state.perform(.startRecord, now: 1)
        let duplicate = state.perform(.startRecord, now: 1)
        #expect(names(first) == [.recordStatus])
        #expect(duplicate.isEmpty)
        #expect(state.recordBusy)
        #expect(!state.bufferBusy)
        let query = try identifier(first, .recordStatus)
        let sent = try state.receive(recordStatus(query, false), now: 1)
        let repeated = try state.receive(recordStatus(query, false), now: 1)
        #expect(names(sent) == [.startRecord])
        #expect(repeated.isEmpty)
    }

    @Test func mismatchedFreshStatusDoesNotAct() throws {
        var state = try connected()
        let query = try identifier(state.perform(.startRecord, now: 1), .recordStatus)
        let sent = try state.receive(recordStatus(query, true), now: 1)
        #expect(sent.isEmpty)
        #expect(state.recording == .recording)
        #expect(!state.recordBusy)
    }

    @Test func eventCrossingVerificationCancelsAndDiscardsOldStatus() throws {
        var state = try connected()
        let revision = state.recordRevision
        let query = try identifier(state.perform(.startRecord, now: 1), .recordStatus)
        _ = try state.receive(.recording(active: true, paused: false), now: 1)
        let sent = try state.receive(recordStatus(query, false), now: 1)
        #expect(sent.isEmpty)
        #expect(state.recording == .recording)
        #expect(state.recordRevision > revision)
        #expect(!state.recordBusy)
    }

    @Test func transitionInvalidatesThenRereads() throws {
        var state = try connected(buffer: true)
        let query = try identifier(state.perform(.saveReplay, now: 1), .bufferStatus)
        _ = try state.receive(.bufferTransition, now: 1)
        let sent = try state.receive(bufferStatus(query, true), now: 1)
        #expect(sent.isEmpty)
        #expect(state.buffer == nil)
        #expect(!state.bufferBusy)
        let blocked = state.perform(.startBuffer, now: 2)
        let early = try state.tick(now: 5)
        let reread = try state.tick(now: 11)
        #expect(blocked.isEmpty)
        #expect(early.isEmpty)
        #expect(names(reread) == [.bufferStatus])
    }

    @Test(arguments: [true, false]) func saveNeedsEventAndResponse(eventFirst: Bool) throws {
        var state = try connected(buffer: true)
        let id = try send(.saveReplay, active: true, in: &state, now: 1)
        let messages: [OBSMessage] = eventFirst
            ? [.replaySaved, ack(id, .saveReplay)] : [ack(id, .saveReplay), .replaySaved]
        _ = try state.receive(messages[0], now: 2)
        #expect(state.bufferBusy)
        #expect(state.bufferNotice != savedNotice)
        _ = try state.receive(messages[1], now: 2)
        #expect(!state.bufferBusy)
        #expect(state.bufferNotice == savedNotice)
    }

    @Test func eventBeforeSendDoesNotProveSplit() throws {
        var state = try connected(recording: true)
        let query = try identifier(state.perform(.split, now: 1), .recordStatus)
        _ = try state.receive(.fileChanged, now: 1)
        let id = try identifier(try state.receive(recordStatus(query, true), now: 1), .split)
        _ = try state.receive(ack(id, .split), now: 1)
        #expect(state.recordBusy)
        _ = try state.receive(.fileChanged, now: 2)
        #expect(state.recordNotice == splitNotice)
    }

    @Test func lateEventCannotConfirmNextSave() throws {
        var state = try connected(buffer: true)
        let old = try send(.saveReplay, active: true, in: &state, now: 1)
        let reread = try state.tick(now: 11)
        #expect(names(reread) == [.bufferStatus])
        #expect(!state.bufferBusy)
        _ = try state.receive(bufferStatus(try identifier(reread, .bufferStatus), true), now: 11)

        let new = try send(.saveReplay, active: true, in: &state, now: 12)
        _ = try state.receive(ack(old, .saveReplay), now: 12)
        _ = try state.receive(.replaySaved, now: 12)
        #expect(state.bufferBusy)
        _ = try state.receive(ack(new, .saveReplay), now: 13)
        #expect(!state.bufferBusy)
        #expect(state.bufferNotice != savedNotice)
    }

    @Test func startIsConfirmedByEventAndResponse() throws {
        var state = try connected()
        let id = try send(.startRecord, active: false, in: &state, now: 1)
        _ = try state.receive(.recordTransition, now: 1)
        _ = try state.receive(.recording(active: true, paused: false), now: 2)
        #expect(state.recordBusy)
        _ = try state.receive(ack(id, .startRecord), now: 2)
        #expect(!state.recordBusy)
        #expect(state.recordNotice == startedNotice)
    }

    @Test func missingStartEventIsConfirmedByQueryWithoutResend() throws {
        var state = try connected()
        let id = try send(.startRecord, active: false, in: &state, now: 1)
        _ = try state.receive(ack(id, .startRecord), now: 1)
        let reread = try state.tick(now: 11)
        #expect(names(reread) == [.recordStatus])
        #expect(state.recordBusy)
        let query = try identifier(reread, .recordStatus)
        let followUp = try state.receive(recordStatus(query, true), now: 11)
        #expect(followUp.isEmpty)
        #expect(!state.recordBusy)
        #expect(state.recording == .recording)
        #expect(state.recordNotice == startedNotice)
    }

    @Test func cancelDropsIntentButKeepsStatusUpdate() throws {
        var state = try connected()
        let query = try identifier(state.perform(.startBuffer, now: 1), .bufferStatus)
        state.cancelPendingActions()
        #expect(!state.bufferBusy)
        let sent = try state.receive(bufferStatus(query, true), now: 1)
        #expect(sent.isEmpty)
        #expect(state.buffer == true)
    }

    @Test func cancelKeepsTrackingSentAction() throws {
        var state = try connected(buffer: true)
        _ = try send(.saveReplay, active: true, in: &state, now: 1)
        state.cancelPendingActions()
        #expect(state.bufferBusy)
    }

    @Test func rejectionEndsActionAndRereads() throws {
        var state = try connected(recording: true)
        let id = try send(.split, active: true, in: &state, now: 1)
        _ = try state.receive(.fileChanged, now: 1)
        let reread = try state.receive(ack(id, .split, code: 702), now: 1)
        #expect(names(reread) == [.recordStatus])
        #expect(!state.recordBusy)
        #expect(state.recordNotice != splitNotice)
        #expect(!state.recordNotice.isEmpty)
    }

    @Test func verificationTimeoutNeverSends() throws {
        var state = try connected()
        let query = try identifier(state.perform(.startRecord, now: 1), .recordStatus)
        let expired = try state.tick(now: 6)
        let late = try state.receive(recordStatus(query, false), now: 6)
        #expect(expired.isEmpty)
        #expect(late.isEmpty)
        #expect(state.recording == nil)
        #expect(!state.recordBusy)
        let retry = try state.tick(now: 11)
        #expect(names(retry) == [.recordStatus])
    }

    @Test func capabilitiesAndExplicitStateGateActions() throws {
        var limited = try connected(
            recording: true, available: allRequests.subtracting([OBSRequest.split.rawValue]))
        let unsupported = limited.perform(.split, now: 1)
        let alreadyRunning = limited.perform(.startRecord, now: 1)
        let bufferOff = limited.perform(.saveReplay, now: 1)
        #expect(unsupported.isEmpty)
        #expect(alreadyRunning.isEmpty)
        #expect(bufferOff.isEmpty)
        #expect(!limited.recordBusy)
        #expect(!limited.bufferBusy)
    }

    @Test func outputGroupsRunIndependently() throws {
        var state = try connected(buffer: true)
        _ = try send(.startRecord, active: false, in: &state, now: 1)
        let save = try send(.saveReplay, active: true, in: &state, now: 1)
        _ = try state.receive(ack(save, .saveReplay), now: 1)
        _ = try state.receive(.replaySaved, now: 1)
        #expect(state.recordBusy)
        #expect(!state.bufferBusy)
    }
}

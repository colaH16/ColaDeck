import Foundation

enum OBSRecording: Equatable, Sendable { case idle, recording, paused }

private enum Timing {
    static let connect: TimeInterval = 5
    static let query: TimeInterval = 5
    static let action: TimeInterval = 10
    static let retry: TimeInterval = 5
    // Time allowed for a transitional output to report a stable state by event.
    static let settle: TimeInterval = 10
    // How long a late event may still belong to an unresolved save/split.
    static let quarantine: TimeInterval = 30
}

private extension OBSRecording {
    init(active: Bool, paused: Bool) {
        self = !active ? .idle : (paused ? .paused : .recording)
    }
}

enum OBSOutput: Equatable {
    case recording(OBSRecording)
    case buffer(Bool)
}

private enum OBSLaneKind {
    case record, buffer

    var statusRequest: OBSRequest { self == .record ? .recordStatus : .bufferStatus }

    func output(from data: OBSData) -> OBSOutput? {
        switch (self, data) {
        case (.record, .recording(let active, let paused)):
            return .recording(OBSRecording(active: active, paused: paused))
        case (.buffer, .buffer(let active)):
            return .buffer(active)
        default:
            return nil
        }
    }

    func statusFailure(code: Int) -> String {
        if self == .buffer, code == 504 {
            return "OBS 설정에서 리플레이 버퍼를 사용하도록 설정해 주세요."
        }
        return "OBS 상태를 읽지 못했습니다. (코드 \(code))"
    }
}

private extension OBSRequest {
    var laneKind: OBSLaneKind? {
        switch self {
        case .version, .bufferStatus, .recordStatus: return nil
        case .startBuffer, .stopBuffer, .saveReplay: return .buffer
        case .startRecord, .stopRecord, .split: return .record
        }
    }

    /// Save and split are proven by a one-shot event rather than by an output state.
    var needsArtifactEvent: Bool { self == .saveReplay || self == .split }

    func isPermitted(in output: OBSOutput) -> Bool {
        switch self {
        case .startBuffer: return output == .buffer(false)
        case .stopBuffer, .saveReplay: return output == .buffer(true)
        case .startRecord: return output == .recording(.idle)
        case .stopRecord: return output == .recording(.recording) || output == .recording(.paused)
        case .split: return output == .recording(.recording)
        case .version, .bufferStatus, .recordStatus: return false
        }
    }

    func isReached(by output: OBSOutput?) -> Bool {
        switch self {
        case .startBuffer: return output == .buffer(true)
        case .stopBuffer: return output == .buffer(false)
        case .startRecord: return output == .recording(.recording) || output == .recording(.paused)
        case .stopRecord: return output == .recording(.idle)
        default: return false
        }
    }

    /// Why a list command cannot run in this state. Nil if it can, or if its result already holds.
    /// A paused recording does not count as started, because nothing is being recorded.
    func listRefusal(in output: OBSOutput) -> String? {
        switch (self, output) {
        case (.startRecord, .recording(.paused)): return "녹화가 일시정지되어 있습니다. OBS에서 재개해 주세요."
        case (.split, .recording(.paused)): return "일시정지 중에는 녹화를 분할할 수 없습니다."
        case (.split, .recording(.idle)): return "녹화 중이 아니어서 분할할 수 없습니다."
        case (.saveReplay, .buffer(false)): return "리플레이 버퍼가 꺼져 있어 저장할 수 없습니다."
        default: return nil
        }
    }

    var confirmedNotice: String {
        switch self {
        case .startBuffer: return "리플레이 버퍼가 켜진 상태를 확인했습니다."
        case .stopBuffer: return "리플레이 버퍼가 꺼진 상태를 확인했습니다."
        case .saveReplay: return "리플레이 저장 이벤트를 관찰했습니다."
        case .startRecord: return "녹화가 시작된 상태를 확인했습니다."
        case .stopRecord: return "녹화가 중지된 상태를 확인했습니다."
        case .split: return "녹화 파일 전환 이벤트를 관찰했습니다."
        case .version, .bufferStatus, .recordStatus: return ""
        }
    }

    func rejectionNotice(code: Int) -> String {
        switch code {
        case 207: return "OBS가 아직 준비되지 않았습니다. 잠시 후 다시 시도해 주세요."
        case 500: return "OBS에서 이미 실행 중입니다."
        case 501: return "OBS에서 실행 중이 아닙니다."
        case 502: return "일시정지 중에는 실행할 수 없습니다."
        default:
            if self == .split {
                return "녹화 파일을 나누지 못했습니다. OBS의 파일 자동 분할 설정을 확인해 주세요. (코드 \(code))"
            }
            return "OBS가 요청을 거부했습니다. (코드 \(code))"
        }
    }
}

private enum Notice {
    static let unconfirmed = "요청 결과를 확인하지 못했습니다. 다시 실행하기 전에 OBS를 확인해 주세요."
    static let ambiguous = "이벤트가 있었지만 다른 작업의 결과일 수 있습니다. OBS에서 확인해 주세요."
    static let late = "늦게 도착한 이벤트가 있습니다. OBS에서 결과를 확인해 주세요."
    static let changed = "OBS 상태가 바뀌어 실행하지 않았습니다. 확인 후 다시 시도해 주세요."
    static let unverified = "OBS 상태를 확인하지 못해 실행하지 않았습니다."
    static let withdrawn = "실행 전에 요청을 취소했습니다."
    static let unsupported = "이 OBS 버전에서는 지원하지 않는 기능입니다."
}

private struct PendingOutputAction {
    enum Stage {
        /// Without an expected output, the fresh status alone decides.
        case verifying(expected: OBSOutput?)
        case sent(id: String, deadline: TimeInterval)
        case confirming
    }

    let request: OBSRequest
    var stage: Stage
    var acknowledged = false
    var observed = false
    var ambiguous = false
    /// Identifies a command of a multi action. Nil for a key's own command.
    var ticket: UUID?

    var isUnsent: Bool {
        if case .verifying = stage { return true }
        return false
    }

    var sent: (id: String, deadline: TimeInterval)? {
        if case .sent(let id, let deadline) = stage { return (id, deadline) }
        return nil
    }
}

/// One independent output (recording or replay buffer) with at most one user action.
private struct OBSLane {
    typealias Commands = [(OBSRequest, String)]

    let kind: OBSLaneKind
    var output: OBSOutput?
    var revision: UInt64 = 0
    var notice = ""
    var badge = ""
    var action: PendingOutputAction?
    private var query: (id: String, deadline: TimeInterval)?
    private var refreshAt: TimeInterval?
    private var quarantineUntil: TimeInterval?
    private var supportsStatus = false
    private(set) var initialPending = false
    private var statusFailed = false
    /// The output reported a transition and no stable state or new read has followed yet.
    private var settling = false
    /// Results of list commands, kept until their caller abandons the ticket.
    private(set) var results: [UUID: MultiResult] = [:]

    init(kind: OBSLaneKind) { self.kind = kind }

    var acceptsList: Bool { action == nil && query == nil && !initialPending && !settling }

    mutating func restart(now: TimeInterval) {
        var fresh = OBSLane(kind: kind)
        fresh.revision = revision &+ 1
        fresh.quarantineUntil = quarantineUntil
        fresh.results = results
        if let action, !action.isUnsent {
            fresh.notice = Notice.unconfirmed
            fresh.badge = "미확인"
            if action.request.needsArtifactEvent { fresh.quarantineUntil = now + Timing.quarantine }
        }
        self = fresh
    }

    mutating func activate(available: Set<String>, now: TimeInterval) -> Commands {
        supportsStatus = available.contains(kind.statusRequest.rawValue)
        initialPending = supportsStatus
        if !supportsStatus { badge = "미지원"; notice = "이 OBS 버전에서는 지원하지 않는 기능입니다." }
        return reread(now: now)
    }

    mutating func begin(_ request: OBSRequest, available: Set<String>, now: TimeInterval) -> Commands {
        guard action == nil, query == nil, !initialPending else { return [] }
        guard supportsStatus, available.contains(request.rawValue) else {
            badge = "미지원"
            notice = "이 OBS 버전에서는 지원하지 않는 기능입니다."
            return []
        }
        guard let output else {
            notice = "OBS 상태를 아직 확인하지 못했습니다."
            return []
        }
        guard request.isPermitted(in: output) else {
            notice = "현재 OBS 상태에서는 실행할 수 없습니다."
            return []
        }
        badge = ""
        action = PendingOutputAction(request: request, stage: .verifying(expected: output))
        notice = "OBS 상태를 확인하고 있습니다."
        // A new ID supersedes any read already in flight.
        return requestStatus(now: now)
    }

    /// Cancels only a key's own command. A list outlives frame changes and ends through its ticket.
    mutating func cancelUnsent() {
        // The in-flight status read stays valid as a read-only update.
        if let action, action.isUnsent, action.ticket == nil { finish(Notice.withdrawn) }
    }

    // MARK: List commands

    /// Unlike a key press, an explicit command does not depend on the state seen earlier.
    mutating func beginList(
        _ request: OBSRequest, ticket: UUID, available: Set<String>, now: TimeInterval
    ) -> Commands {
        guard acceptsList else { return [] }
        guard supportsStatus, available.contains(request.rawValue) else {
            badge = "미지원"
            notice = Notice.unsupported
            results[ticket] = .failed(notice)
            return []
        }
        badge = ""
        action = PendingOutputAction(request: request, stage: .verifying(expected: nil), ticket: ticket)
        notice = "OBS 상태를 확인하고 있습니다."
        return requestStatus(now: now)
    }

    /// The command was refused right before it would have been written to the socket.
    mutating func refuseList(_ ticket: UUID) {
        if action?.ticket == ticket { finish(Notice.withdrawn, as: MultiResult.blocked) }
    }

    /// Nobody waits for this ticket any more. A command already sent is still tracked to its end.
    mutating func abandonList(_ ticket: UUID) {
        if let action, action.ticket == ticket {
            if action.isUnsent { finish(Notice.withdrawn) } else { self.action?.ticket = nil }
        }
        results[ticket] = nil
    }

    // MARK: Events

    mutating func observe(_ newOutput: OBSOutput, now: TimeInterval) -> Commands {
        let refresh = query != nil || initialPending
        invalidate()
        output = newOutput
        refreshAt = nil
        reconcile()
        return refresh ? requestStatus(now: now) : []
    }

    mutating func observeTransition(now: TimeInterval) {
        invalidate()
        output = nil
        refreshAt = now + Timing.settle
        settling = true
        reconcile()
    }

    mutating func observeArtifact(of request: OBSRequest, now: TimeInterval) {
        if let action {
            // Events seen before the mutation was sent never count.
            guard action.request == request, action.sent != nil else { return }
            self.action?.observed = true
            completeIfProven()
        } else if isQuarantined(now) {
            badge = "미확인"
            notice = Notice.late
        }
    }

    // MARK: Responses

    mutating func respond(
        id: String, request: OBSRequest, code: Int, data: OBSData, now: TimeInterval
    ) throws -> Commands {
        if request == kind.statusRequest, let read = query, id == read.id {
            guard now < read.deadline else {
                failStatus("OBS 상태 확인 시간이 초과되었습니다.", now: now)
                return []
            }
            initialPending = false
            query = nil
            guard code == 100 else {
                failStatus(kind.statusFailure(code: code), now: now, refused: true)
                return []
            }
            guard let fresh = kind.output(from: data) else { throw OBSFailure.malformed }
            return apply(fresh, now: now)
        }
        guard let action, action.request == request, action.sent?.id == id else { return [] }
        guard code == 100 else {
            finish(request.rejectionNotice(code: code), badge: "거부됨", as: MultiResult.failed)
            return reread(now: now)
        }
        self.action?.acknowledged = true
        notice = "OBS가 요청을 받았습니다. 결과를 기다리고 있습니다."
        completeIfProven()
        return []
    }

    mutating func tick(now: TimeInterval) -> Commands {
        if let query, now >= query.deadline {
            failStatus("OBS 상태 확인 시간이 초과되었습니다.", now: now)
            return []
        }
        if let action {
            // Do not read in the middle of a transition that is still settling.
            guard let deadline = action.sent?.deadline,
                  now >= max(deadline, refreshAt ?? deadline) else { return [] }
            if action.request.needsArtifactEvent {
                quarantineUntil = now + Timing.quarantine
                finish(Notice.unconfirmed)
            } else {
                self.action?.stage = .confirming
                notice = "응답이 늦어 OBS 상태를 다시 확인하고 있습니다."
            }
            return requestStatus(now: now)
        }
        if query == nil, let refreshAt, now >= refreshAt { return requestStatus(now: now) }
        return []
    }

    // MARK: Internals

    private mutating func apply(_ fresh: OBSOutput, now: TimeInterval) -> Commands {
        clearStatusFailure()
        if output != fresh {
            output = fresh
            revision &+= 1
        }
        guard var current = action else { return [] }
        switch current.stage {
        case .verifying(let expected):
            if let expected {
                guard fresh == expected else {
                    finish(Notice.changed)
                    return []
                }
            } else if let refusal = current.request.listRefusal(in: fresh) {
                finish(refusal, badge: "거부됨", as: MultiResult.failed)
                return []
            } else if current.request.isReached(by: fresh) {
                finish(current.request.confirmedNotice, badge: "", as: { _ in .done })
                return []
            }
            let id = UUID().uuidString
            current.stage = .sent(id: id, deadline: now + Timing.action)
            current.ambiguous = current.request.needsArtifactEvent && isQuarantined(now)
            action = current
            notice = "OBS에 요청을 보냈습니다."
            return [(current.request, id)]
        case .confirming:
            finishFromOutput(current.request)
            return []
        case .sent:
            return []
        }
    }

    /// Applies an output event to the pending action.
    private mutating func reconcile() {
        guard let current = action else { return }
        switch current.stage {
        case .verifying:
            finish(Notice.changed, as: MultiResult.blocked)
        case .confirming:
            finishFromOutput(current.request)
        case .sent:
            if current.request.needsArtifactEvent {
                action?.ambiguous = true
            } else {
                action?.observed = current.request.isReached(by: output)
                completeIfProven()
            }
        }
    }

    private mutating func completeIfProven() {
        guard let action, action.acknowledged, action.observed else { return }
        if action.ambiguous { finish(Notice.ambiguous) }
        else {
            let badge = action.request == .saveReplay ? "저장 감지" : action.request == .split ? "분할 감지" : ""
            finish(action.request.confirmedNotice, badge: badge, as: { _ in .done })
        }
    }

    private mutating func finishFromOutput(_ request: OBSRequest) {
        guard request.isReached(by: output) else { return finish(Notice.unconfirmed) }
        // Without a response, someone else may have changed the output.
        let acknowledged = action?.acknowledged == true
        finish(request.confirmedNotice, badge: "", as: { _ in
            acknowledged ? .done : .unknown(Notice.unconfirmed)
        })
    }

    /// `result` turns the message into the result of a list command. Keys show only the message.
    private mutating func finish(_ message: String, badge: String = "미확인",
                                 as result: (String) -> MultiResult = { .unknown($0) }) {
        if let ticket = action?.ticket { results[ticket] = result(message) }
        self.badge = badge
        action = nil
        notice = message
    }

    private mutating func invalidate() {
        revision &+= 1
        query = nil
        settling = false
        clearStatusFailure()
    }

    /// `refused` means that OBS answered the read with an error.
    private mutating func failStatus(_ message: String, now: TimeInterval, refused: Bool = false) {
        query = nil
        initialPending = false
        refreshAt = now + Timing.retry
        if output != nil {
            output = nil
            revision &+= 1
        }
        if let action {
            let failed = refused && action.isUnsent
            finish(action.isUnsent ? Notice.unverified : Notice.unconfirmed,
                   as: { failed ? .failed(message) : .unknown($0) })
        } else {
            notice = message
            statusFailed = true
        }
    }

    private mutating func clearStatusFailure() {
        if statusFailed { notice = "" }
        statusFailed = false
    }

    /// Reads now unless a settling transition already scheduled a later read.
    private mutating func reread(now: TimeInterval) -> Commands {
        refreshAt == nil ? requestStatus(now: now) : []
    }

    private mutating func requestStatus(now: TimeInterval) -> Commands {
        refreshAt = nil
        settling = false
        guard supportsStatus else { return [] }
        let id = UUID().uuidString
        query = (id, now + Timing.query)
        return [(kind.statusRequest, id)]
    }

    private func isQuarantined(_ now: TimeInterval) -> Bool {
        quarantineUntil.map { now < $0 } ?? false
    }
}

/// Pure state machine. Returned commands must be sent immediately and never replayed.
struct OBSState {
    private enum Phase {
        case stopped
        case connecting(id: String, deadline: TimeInterval)
        case ready(Set<String>)
    }

    private var phase = Phase.stopped
    private var recordLane = OBSLane(kind: .record)
    private var bufferLane = OBSLane(kind: .buffer)

    var recording: OBSRecording? {
        if case .recording(let value)? = recordLane.output { return value }
        return nil
    }
    var buffer: Bool? {
        if case .buffer(let value)? = bufferLane.output { return value }
        return nil
    }
    var recordRevision: UInt64 { recordLane.revision }
    var bufferRevision: UInt64 { bufferLane.revision }
    var recordBadge: String { recordLane.badge }
    var bufferBadge: String { bufferLane.badge }
    var recordNotice: String { recordLane.notice }
    var bufferNotice: String { bufferLane.notice }
    var recordBusy: Bool { recordLane.action != nil }
    var bufferBusy: Bool { bufferLane.action != nil }
    var ready: Bool {
        if case .ready = phase { return !recordLane.initialPending && !bufferLane.initialPending }
        return false
    }

    init() {}

    mutating func stop(now: TimeInterval) {
        phase = .stopped
        recordLane.restart(now: now)
        bufferLane.restart(now: now)
    }

    mutating func start(now: TimeInterval) -> [(OBSRequest, String)] {
        switch phase {
        case .stopped: break
        case .connecting, .ready: stop(now: now)
        }
        let id = UUID().uuidString
        phase = .connecting(id: id, deadline: now + Timing.connect)
        return [(.version, id)]
    }

    mutating func receive(_ message: OBSMessage, now: TimeInterval) throws -> [(OBSRequest, String)] {
        if case .stopped = phase { return [] }
        if case .connecting(_, let deadline) = phase {
            guard now < deadline else { throw OBSFailure.timeout }
            guard case .response(_, .version, _, _) = message else { return [] }
        }
        switch message {
        case .response(let id, let request, let code, let data):
            if request == .version { return try receiveVersion(id: id, code: code, data: data, now: now) }
            let record = try recordLane.respond(id: id, request: request, code: code, data: data, now: now)
            let buffer = try bufferLane.respond(id: id, request: request, code: code, data: data, now: now)
            return record + buffer
        case .buffer(let active):
            return bufferLane.observe(.buffer(active), now: now)
        case .recording(let active, let paused):
            return recordLane.observe(.recording(OBSRecording(active: active, paused: paused)), now: now)
        case .bufferTransition:
            bufferLane.observeTransition(now: now)
        case .recordTransition:
            recordLane.observeTransition(now: now)
        case .replaySaved:
            bufferLane.observeArtifact(of: .saveReplay, now: now)
        case .fileChanged:
            recordLane.observeArtifact(of: .split, now: now)
        }
        return []
    }

    mutating func perform(_ request: OBSRequest, now: TimeInterval) -> [(OBSRequest, String)] {
        guard ready, case .ready(let available) = phase, let kind = request.laneKind else { return [] }
        switch kind {
        case .record: return recordLane.begin(request, available: available, now: now)
        case .buffer: return bufferLane.begin(request, available: available, now: now)
        }
    }

    // MARK: List commands

    /// False while the output is busy, being read or changing. The caller waits and asks again.
    func acceptsList(_ request: OBSRequest) -> Bool {
        guard ready, let kind = request.laneKind else { return false }
        return kind == .record ? recordLane.acceptsList : bufferLane.acceptsList
    }

    /// The result appears in `listResult` under the same ticket, possibly at once.
    mutating func performList(
        _ request: OBSRequest, ticket: UUID, now: TimeInterval
    ) -> [(OBSRequest, String)] {
        guard ready, case .ready(let available) = phase, let kind = request.laneKind else { return [] }
        switch kind {
        case .record: return recordLane.beginList(request, ticket: ticket, available: available, now: now)
        case .buffer: return bufferLane.beginList(request, ticket: ticket, available: available, now: now)
        }
    }

    /// The list that asked for the pending request, or nil if a key did.
    func listTicket(for request: OBSRequest) -> UUID? {
        guard let action = request.laneKind == .record ? recordLane.action : bufferLane.action,
              action.request == request else { return nil }
        return action.ticket
    }

    func listResult(_ ticket: UUID) -> MultiResult? {
        recordLane.results[ticket] ?? bufferLane.results[ticket]
    }

    mutating func refuseList(_ ticket: UUID) {
        recordLane.refuseList(ticket)
        bufferLane.refuseList(ticket)
    }

    mutating func abandonList(_ ticket: UUID) {
        recordLane.abandonList(ticket)
        bufferLane.abandonList(ticket)
    }

    mutating func tick(now: TimeInterval) throws -> [(OBSRequest, String)] {
        switch phase {
        case .stopped:
            return []
        case .connecting(_, let deadline):
            guard now >= deadline else { return [] }
            phase = .stopped
            throw OBSFailure.timeout
        case .ready:
            let record = recordLane.tick(now: now)
            let buffer = bufferLane.tick(now: now)
            return record + buffer
        }
    }

    mutating func cancelPendingActions(record: Bool = true, buffer: Bool = true) {
        if record { recordLane.cancelUnsent() }
        if buffer { bufferLane.cancelUnsent() }
    }

    private mutating func receiveVersion(
        id: String, code: Int, data: OBSData, now: TimeInterval
    ) throws -> [(OBSRequest, String)] {
        guard case .connecting(let expected, _) = phase, id == expected else { return [] }
        phase = .stopped
        guard code == 100 else { throw OBSFailure.rejected(code) }
        guard case .available(let available) = data else { throw OBSFailure.malformed }
        phase = .ready(available)
        let record = recordLane.activate(available: available, now: now)
        let buffer = bufferLane.activate(available: available, now: now)
        return record + buffer
    }
}

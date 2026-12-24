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

private enum OBSOutput: Equatable {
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
}

private struct PendingOutputAction {
    enum Stage {
        case verifying(expected: OBSOutput)
        case sent(id: String, deadline: TimeInterval)
        case confirming
    }

    let request: OBSRequest
    var stage: Stage
    var acknowledged = false
    var observed = false
    var ambiguous = false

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

    init(kind: OBSLaneKind) { self.kind = kind }

    mutating func restart(now: TimeInterval) {
        var fresh = OBSLane(kind: kind)
        fresh.revision = revision &+ 1
        fresh.quarantineUntil = quarantineUntil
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

    mutating func cancelUnsent() {
        // The in-flight status read stays valid as a read-only update.
        if action?.isUnsent == true { finish("실행 전에 요청을 취소했습니다.") }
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
                failStatus(kind.statusFailure(code: code), now: now)
                return []
            }
            guard let fresh = kind.output(from: data) else { throw OBSFailure.malformed }
            return apply(fresh, now: now)
        }
        guard let action, action.request == request, action.sent?.id == id else { return [] }
        guard code == 100 else {
            finish(request.rejectionNotice(code: code), badge: "거부됨")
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
            guard fresh == expected else {
                finish(Notice.changed)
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
            finish(Notice.changed)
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
            finish(action.request.confirmedNotice, badge: badge)
        }
    }

    private mutating func finishFromOutput(_ request: OBSRequest) {
        if request.isReached(by: output) { finish(request.confirmedNotice, badge: "") }
        else { finish(Notice.unconfirmed) }
    }

    private mutating func finish(_ message: String, badge: String = "미확인") {
        self.badge = badge
        action = nil
        notice = message
    }

    private mutating func invalidate() {
        revision &+= 1
        query = nil
        clearStatusFailure()
    }

    private mutating func failStatus(_ message: String, now: TimeInterval) {
        query = nil
        initialPending = false
        refreshAt = now + Timing.retry
        if output != nil {
            output = nil
            revision &+= 1
        }
        if let action {
            finish(action.isUnsent ? Notice.unverified : Notice.unconfirmed)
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

    mutating func cancelPendingActions() {
        recordLane.cancelUnsent()
        bufferLane.cancelUnsent()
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

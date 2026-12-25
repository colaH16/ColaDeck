import DeckCore
import Foundation

/// What a status text is about. Later cases outrank earlier ones. Only an ordinary status may be
/// left out of a key.
enum StatusPriority: Int, Comparable, Sendable {
    case ordinary
    /// Pressing the key does nothing right now.
    case blocked
    /// Not known yet, or the short confirmation of a request.
    case progress
    case offline
    /// OBS refused a request, does not support it, or left its result open.
    case failed
    /// The microphone may be open without anyone knowing.
    case microphone
    /// What releasing a held key does.
    case hold

    static func < (first: Self, second: Self) -> Bool { first.rawValue < second.rawValue }
}

/// The state of one Discord or OBS feature, before it is fitted to a key. Drawing only: nothing here
/// allows or triggers an action.
struct ServiceFace: Equatable, Sendable {
    /// Nil keeps what the key has.
    struct Look: Equatable, Sendable {
        var symbol: String?
        var colorIndex: Int?

        static let unchanged = Look()
        static let warning = Look(symbol: "exclamationmark.triangle.fill", colorIndex: 3)

        func applied(to tile: Tile) -> Tile {
            var result = tile
            if let symbol { result.symbol = symbol }
            if let colorIndex { result.colorIndex = colorIndex }
            return result
        }
    }

    var status: String
    var priority: StatusPriority
    var look: Look
    /// What a key without a choice takes over, so that boards from before the choice look the same.
    var automaticLook: Look
    /// The ordinary state in words that also make sense without the key's title.
    var heading: String?
    /// Belongs to a held key, and takes the place of its title.
    var instruction: String?
    /// The ordinary state below a short message.
    private(set) var context: String?

    init(_ status: String, priority: StatusPriority = .ordinary, look: Look, automatic: Look? = nil,
         heading: String? = nil) {
        self.status = status
        self.priority = priority
        self.look = look
        automaticLook = automatic ?? look
        self.heading = heading
    }

    /// Another text for the same state. `withHeading` keeps the state itself readable.
    func replacing(_ status: String, priority: StatusPriority, withHeading: Bool = false) -> ServiceFace {
        var face = self
        face.status = status
        face.priority = priority
        face.automaticLook = .unchanged
        face.context = withHeading ? heading : nil
        return face
    }

    // MARK: Discord

    /// `talking` means that this app holds push-to-talk down. `temporary` is for keys that act while held.
    static func discord(_ voice: DiscordVoice?, warning: Bool, talking: Bool, deafen: Bool,
                        temporary: Bool = false) -> ServiceFace {
        guard let voice, !warning else {
            return warning ? ServiceFace("마이크 미확인", priority: .microphone, look: .warning)
                : ServiceFace("연결 안 됨", priority: .offline, look: .warning)
        }
        var face: ServiceFace
        if deafen {
            face = voice.deaf ? ServiceFace("차단", look: Look(symbol: "speaker.slash.fill", colorIndex: 4))
                : ServiceFace("듣기", look: Look(symbol: "headphones", colorIndex: 1))
        } else if voice.mute {
            face = ServiceFace("음소거", look: Look(symbol: "mic.slash.fill", colorIndex: 4))
        } else if voice.mode == DiscordVoice.ptt && !talking {
            face = ServiceFace("PTT 대기", look: Look(symbol: "mic", colorIndex: 0))
        } else {
            face = ServiceFace(voice.mode == DiscordVoice.ptt ? "PTT 누름" : "마이크 켜짐",
                               look: Look(symbol: "mic.fill", colorIndex: 1))
        }
        if temporary && (voice.deaf || !voice.supported) {
            face.status = "사용 불가"
            face.priority = .blocked
        }
        return face
    }

    // MARK: OBS

    private static let unknownOutput = ServiceFace(
        "확인 중", priority: .progress, look: Look(symbol: "questionmark.circle", colorIndex: 3), automatic: .unchanged)

    static func recording(_ state: OBSRecording?) -> ServiceFace {
        switch state {
        case .idle?:
            return ServiceFace("대기", look: Look(symbol: "record.circle", colorIndex: 0), automatic: .unchanged,
                               heading: "녹화 대기")
        case .paused?:
            return ServiceFace("일시정지", look: Look(symbol: "pause.circle.fill", colorIndex: 2),
                               automatic: Look(colorIndex: 2), heading: "일시정지")
        case .recording?:
            return ServiceFace("녹화 중", look: Look(symbol: "record.circle.fill", colorIndex: 4),
                               automatic: Look(colorIndex: 4), heading: "녹화 중")
        case nil:
            return unknownOutput
        }
    }

    static func replay(_ enabled: Bool?) -> ServiceFace {
        guard let enabled else { return unknownOutput }
        return enabled
            ? ServiceFace("켜짐", look: Look(symbol: "arrow.counterclockwise.circle.fill", colorIndex: 1),
                          automatic: Look(colorIndex: 1), heading: "버퍼 켜짐")
            : ServiceFace("꺼짐", look: Look(symbol: "arrow.counterclockwise.circle", colorIndex: 0),
                          automatic: Look(colorIndex: 0), heading: "버퍼 꺼짐")
    }

    // MARK: Usage

    /// Account usage is no status: the key draws it from `DeviceFace.quota`. This only takes part in
    /// deciding whether a warning needs the key instead.
    static let usage = ServiceFace("", look: .unchanged)

    // MARK: Keys

    /// A key that follows its action without a choice. Once its text is hidden the icon has to tell the
    /// state, unless the icon belongs to a live value.
    func automatic(on tile: Tile, captioned: Bool = true, hasValue: Bool = false) -> (tile: Tile, state: String?) {
        fitted(to: (captioned || hasValue ? automaticLook : look).applied(to: tile), captioned: captioned)
    }

    private func fitted(to tile: Tile, captioned: Bool) -> (tile: Tile, state: String?) {
        var result = tile
        if let title = instruction ?? (captioned ? context : nil) { result.title = title }
        let isShown = !status.isEmpty && (captioned || priority > .ordinary)
        return (result, isShown ? status : nil)
    }

    /// A key with a choice. The icon always tells the state that was chosen, or stays the user's own
    /// without one. A warning about something the key controls may only take over the text.
    static func draw(on tile: Tile, captioned: Bool, shown: ServiceSource?,
                     controls: [ServiceSource]) -> (tile: Tile, state: String?) {
        // For the same feature, the control also knows about holds and unusable keys.
        let live = shown.map { shown in controls.first { $0.display == shown.display } ?? shown }
        var alert: ServiceSource?
        for control in controls where live == nil || control.display != live?.display {
            if control.face.priority > (alert?.face.priority ?? .ordinary) { alert = control }
        }
        guard let live else {
            var result = tile
            if let instruction = alert?.face.instruction { result.title = instruction }
            return (result, alert?.face.status)
        }
        var result = live.face.look.applied(to: tile)
        guard let alert, alert.outranks(live) else { return live.face.fitted(to: result, captioned: captioned) }
        // Without the name, the text would seem to be about the state in the icon.
        result.title = alert.face.instruction ?? alert.subject
        return (result, alert.face.status)
    }
}

/// A feature together with its state: the one a key shows, or one that it controls.
struct ServiceSource {
    /// Nil for a Home Assistant device.
    let display: ServiceDisplay?
    let face: ServiceFace

    var subject: String {
        switch display {
        case .microphone?: return "마이크"
        case .deafen?: return "듣기"
        case .recording?: return "녹화"
        case .replay?: return "리플레이"
        case .claudeMax?, .claudePro?, .codex?: return "사용량"
        case .fixed?, nil: return "가전"
        }
    }

    private var isDiscord: Bool { display == .microphone || display == .deafen }

    fileprivate func outranks(_ other: ServiceSource) -> Bool {
        guard face.priority == other.face.priority else { return face.priority > other.face.priority }
        // Features of one service lose their connection together, so the text says it already.
        let isShared = face.priority == .offline || face.priority == .microphone
        return !(isShared && display != nil && isDiscord == other.isDiscord)
    }
}

extension Entry {
    /// Whether an ordinary status may take a line of the key. Warnings always may.
    var captionsStatus: Bool {
        let subtitle = tile.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return showStatus != false && subtitle.isEmpty
    }

    /// Whether the user chose what to show, including a static icon. A live value replaces the choice.
    var choosesService: Bool { display == nil && serviceDisplay != nil }

    /// The chosen state, if it may be shown now. While locked it needs its own permission besides the
    /// key's. The permission to control something never counts.
    func shownService(locked: Bool) -> ServiceDisplay? {
        guard choosesService, serviceDisplay != .fixed, !locked || (visible && serviceLocked == true) else { return nil }
        return serviceDisplay
    }
}

/// Reads what keys show about Discord, OBS and account usage. Never connects or sends anything.
@MainActor
struct ServiceReader {
    let discord: DiscordClient
    let obs: OBSClient
    /// Called only for an account that the key may show right now.
    var quota: @MainActor (QuotaTarget, Date) -> QuotaPresentation? = { _, _ in nil }

    /// A key without a choice follows its action, with the permission of that action while locked.
    /// Nil if the action belongs to neither service.
    func automatic(_ entry: Entry, locked: Bool) -> (tile: Tile, state: String?)? {
        let face: ServiceFace
        switch entry.action ?? entry.longAction {
        case .discord(let binding)?:
            guard !locked || binding.muteWhileLocked else { return (tile: entry.tile, state: "잠금") }
            face = discord.serviceFace(of: binding.action)
        case .obs(let output)?:
            guard !locked, let state = obs.serviceFace(of: output) else { return (tile: entry.tile, state: nil) }
            face = state
        default:
            return nil
        }
        return face.automatic(on: entry.tile, captioned: entry.captionsStatus, hasValue: entry.display != nil)
    }

    /// A key with a choice. `shown` is nil for a static icon, and for a state that is hidden while locked.
    /// `others` holds what the key controls outside of these services.
    func chosen(_ entry: Entry, shown: ServiceDisplay?, locked: Bool, on tile: Tile,
                others: [ServiceSource] = []) -> (tile: Tile, state: String?) {
        let controls = [entry.action, entry.longAction].compactMap { control($0, of: entry, locked: locked) }
        let result = ServiceFace.draw(on: tile, captioned: entry.captionsStatus,
                                      shown: shown.flatMap { source($0) }, controls: controls + others)
        // Without a live state, a key that cannot be used while locked says so.
        guard locked, shown == nil, result.state == nil,
              case .discord(let binding)? = entry.action ?? entry.longAction,
              !binding.permits(locked: true, visible: entry.visible) else { return result }
        return (tile: result.tile, state: "잠금")
    }

    /// Only what the key may control right now. Anything else must not leak, not even as a warning.
    private func control(_ action: KeyAction?, of entry: Entry, locked: Bool) -> ServiceSource? {
        guard let display = ServiceDisplay.suggested(for: action) else { return nil }
        switch action {
        case .discord(let binding)?:
            guard binding.permits(locked: locked, visible: entry.visible) else { return nil }
            return ServiceSource(display: display, face: discord.serviceFace(of: binding.action))
        case .obs(let output)?:
            guard !locked, let face = obs.serviceFace(of: output) else { return nil }
            return ServiceSource(display: display, face: face)
        default:
            return nil
        }
    }

    /// The state alone. Hints about a held key belong to keys that control the output.
    private func source(_ display: ServiceDisplay) -> ServiceSource? {
        let face: ServiceFace?
        switch display {
        case .fixed: face = nil
        case .microphone: face = discord.serviceFace(deafen: false)
        case .deafen: face = discord.serviceFace(deafen: true)
        case .recording: face = obs.serviceFace(of: .record, withHints: false)
        case .replay: face = obs.serviceFace(of: .buffer, withHints: false)
        case .claudeMax, .claudePro, .codex: face = .usage
        }
        return face.map { ServiceSource(display: display, face: $0) }
    }
}

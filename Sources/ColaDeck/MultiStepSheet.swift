import AppKit
import DeckCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Names

extension MultiPower {
    var multiTitle: String {
        switch self {
        case .on: "켜기"
        case .off: "끄기"
        case .toggle: "켜기·끄기 전환"
        case .run: "실행"
        }
    }

    /// What the entity supports, judged by its ID alone. Empty for read-only entities.
    static func choices(for entityID: String) -> [MultiPower] {
        let entity = HAEntity(id: entityID, name: "", state: "")
        if entity.canTogglePower { return [.on, .off, .toggle] }
        return entity.canRunAsPreset ? [.run] : []
    }
}

extension MultiVoice {
    var multiTitle: String {
        switch self {
        case .mute: "마이크 음소거"
        case .unmute: "마이크 켜기"
        case .deafen: "듣기 차단"
        case .undeafen: "듣기 켜기"
        }
    }
}

extension MultiOutput {
    var multiTitle: String {
        switch self {
        case .startRecord: "녹화 시작"
        case .splitRecord: "녹화 파일 분할"
        case .stopRecord: "녹화 종료"
        case .startBuffer: "리플레이 버퍼 시작"
        case .saveBuffer: "리플레이 저장"
        case .stopBuffer: "리플레이 버퍼 종료"
        }
    }
}

extension MultiCommand {
    /// Names the item as far as the command itself can. Never contains a path, a full address or an ID.
    var multiTitle: String {
        switch self {
        case .local(let action, let wait): Self.title(action, wait: wait)
        case .shortcut(let chord, _): "단축키 \(chord.label) → 앞 단계의 앱"
        case .delay(let tenths): "\(Self.seconds(tenths)) 기다리기"
        case .ha(_, let id, let power): "Home Assistant · \(Self.deviceKind(id)) \(power.multiTitle)"
        case .discord(let voice): "Discord · \(voice.multiTitle)"
        case .obs(let output): "OBS · \(output.multiTitle)"
        case .folder: "ColaDeck 폴더 열기"
        case .page: "페이지로 이동"
        }
    }

    /// Like `multiTitle`, with the names that only the board and the connected server know.
    @MainActor
    func multiDetail(in board: Board, home: HomeAssistant) -> String {
        switch self {
        case .ha(let server, let id, let power):
            Self.deviceName(id, on: server, home: home).map { "\($0) \(power.multiTitle)" } ?? multiTitle
        case .folder(let id):
            "\(multiTitle) · \(board.folderIDs.contains(id) ? FolderLinks.names(in: board)[id] ?? "폴더" : "찾을 수 없음")"
        case .page(let id):
            "\(multiTitle) · \(board.pages.contains(id) ? BoardPlace.label(for: id, in: board) : "찾을 수 없음")"
        default:
            multiTitle
        }
    }

    /// Shown while the step is set up. Never blocks a step and never asks again when it runs.
    /// Every step that makes its list sensitive has one.
    var multiWarning: String? {
        if let specificWarning { return specificWarning }
        let list = MultiAction(name: "", steps: [MultiStep(command: self)])
        return list.sensitive ? "실행할 때 다시 확인하지 않습니다." : nil
    }

    private var specificWarning: String? {
        switch self {
        case .local(.quit, _): LocalKind.quitHelp
        case .local(.shortcut(let binding), _): Self.textWarning(binding.chord)
        case .shortcut(let chord, _): Self.textWarning(chord)
        case .ha(_, _, .run): "장면·스크립트는 다른 기기도 조작할 수 있습니다."
        case .ha(_, let id, _) where id.hasPrefix("switch."):
            "스위치는 콘센트 외에 실제로 다른 기기를 조작할 수 있습니다. 연결된 기기를 확인하세요."
        case .discord(.unmute): "실행하면 확인 없이 마이크가 열려 목소리가 바로 들릴 수 있습니다."
        case .discord(.undeafen): "듣기를 켜면 마이크도 함께 열릴 수 있습니다."
        case .obs(.startRecord): "실행하면 확인 없이 녹화를 시작합니다."
        case .obs(.stopRecord): "실행하면 확인 없이 녹화를 종료합니다."
        case .obs(.stopBuffer): "저장하지 않은 리플레이 구간은 사라집니다."
        default: nil
        }
    }

    static func seconds(_ tenths: Int) -> String {
        tenths % 10 == 0 ? "\(tenths / 10)초" : "\(tenths / 10).\(tenths % 10)초"
    }

    /// Nil unless that server is connected and gives the entity a name other than its ID.
    @MainActor
    static func deviceName(_ id: String, on server: UUID, home: HomeAssistant) -> String? {
        guard home.serverID == server, let name = home.entity(id)?.name, name != id else { return nil }
        return name
    }

    static func deviceKind(_ id: String) -> String {
        switch id.prefix(while: { $0 != "." }) {
        case "climate": "에어컨·난방"
        case "fan": "팬"
        case "light": "조명"
        case "switch": "스위치·콘센트"
        case "scene": "장면"
        case "script": "스크립트"
        default: "기기"
        }
    }

    /// Shared by the single-key summary.
    static func title(_ action: LocalAction, wait: Bool) -> String {
        switch action {
        case .app, .openApp, .quit:
            "\(wait && action.kind == .app ? "앱 열고 기다리기" : action.kind.title) · \(MultiStepOrigin.appName(action.path ?? ""))"
        case .file(let path), .folder(let path): "\(action.kind.title) · \((path as NSString).lastPathComponent)"
        case .url(let text): "\(action.kind.title) · \(URL(string: text)?.host() ?? "주소 확인 필요")"
        case .media: "미디어 · \(action.label)"
        case .shortcut(let binding):
            if case .application(_, let path) = binding.target {
                "\(action.label) → \(MultiStepOrigin.appName(path))"
            } else {
                "\(action.label) → 현재 앱"
            }
        }
    }

    private static func textWarning(_ chord: ShortcutChord) -> String? {
        ShortcutDraft(ShortcutBinding(chord: chord)).canChangeText
            ? "⌘나 ⌃ 없이 보내면 편집 중인 문서에 글자가 입력되거나 내용이 바뀔 수 있습니다." : nil
    }
}

// MARK: - Choices

enum MultiStepKind: Hashable, Sendable {
    case local(LocalKind)
    case home, discord, obs, delay, folder, page

    static let mac = LocalKind.allCases.map(MultiStepKind.local)
    static let services: [MultiStepKind] = [.home, .discord, .obs]
    static let flow: [MultiStepKind] = [.delay, .folder, .page]

    var title: String {
        switch self {
        case .local(let kind): kind.title
        case .home: "Home Assistant 기기"
        case .discord: "Discord"
        case .obs: "OBS"
        case .delay: "기다리기"
        case .folder: "ColaDeck 폴더 열기"
        case .page: "페이지로 이동"
        }
    }
}

/// An earlier step that opens an app, and can therefore be the target of a shortcut.
struct MultiStepOrigin: Identifiable, Equatable, Sendable {
    let id: UUID
    /// The position in the list, starting at 1.
    let number: Int
    let name: String

    var title: String { "\(number)단계에서 연 \(name)" }

    static func all(in steps: [MultiStep]) -> [MultiStepOrigin] {
        steps.enumerated().compactMap { index, step in
            guard let path = step.command.openedAppPath else { return nil }
            return MultiStepOrigin(id: step.id, number: index + 1, name: appName(path))
        }
    }

    static func appName(_ path: String) -> String {
        ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }
}

enum MultiStepReceiver: Hashable, Sendable {
    case unassigned, current, application
    /// The app opened by the earlier step with this ID.
    case step(UUID)
}

// MARK: - Draft

/// What the sheet edits. Choices of every kind are kept, so switching the kind back loses nothing.
struct MultiStepDraft: Equatable, Sendable {
    struct Device: Equatable, Sendable {
        let server: UUID
        let entity: String
    }

    enum Problem: Error, Equatable, Sendable {
        case target(LocalKind), address, media, key, receiver, origin, device, voice, output, folder, page

        var text: String {
            switch self {
            case .target(.app): "열 앱을 고르세요."
            case .target(.quit): "종료할 앱을 고르세요."
            case .target(.file): "열 파일을 고르세요."
            case .target: "열 Finder 폴더를 고르세요."
            case .address: "https://example.com처럼 전체 주소를 입력하세요."
            case .media: "미디어 동작을 고르세요."
            case .key: "단축키를 직접 입력하거나 목록에서 키를 고르세요."
            case .receiver: "단축키를 받을 앱을 고르세요."
            case .origin: "앱을 여는 앞 단계가 바뀌었습니다. 받는 앱을 다시 고르세요."
            case .device: "기기, 장면 또는 스크립트를 고르세요."
            case .voice: "Discord 동작을 고르세요."
            case .output: "OBS 동작을 고르세요."
            case .folder: "열 폴더를 고르세요."
            case .page: "이동할 페이지를 고르세요."
            }
        }
    }

    static let delays = 1...100

    let id: UUID
    var kind = MultiStepKind.local(.app)
    var continueOnFailure = false
    var wait = false
    var address = ""
    var media: MediaAction?
    /// Its own receiver is ignored in favor of `receiver`.
    var shortcut = ShortcutDraft()
    var receiver = MultiStepReceiver.current
    var tenths = 5
    var power = MultiPower.on
    var voice: MultiVoice?
    var output: MultiOutput?
    var folder: UUID?
    var page: UUID?
    private(set) var device: Device?
    private var targets: [LocalKind: LocalAction] = [:]

    init(_ step: MultiStep? = nil) {
        id = step?.id ?? UUID()
        guard let step else { return }
        continueOnFailure = step.continueOnFailure
        switch step.command {
        case .local(let action, let wait):
            kind = .local(action.kind)
            switch action {
            case .app, .openApp, .quit, .file, .folder:
                // Restore path-only legacy steps as saved. New choices require a verified app.
                targets[action.kind] = action
                self.wait = wait && action.kind == .app
            case .url(let text): address = text
            case .media(let media): self.media = media
            case .shortcut(let binding):
                shortcut = ShortcutDraft(binding)
                receiver = binding.target == .current ? .current : .application
            }
        case .shortcut(let chord, let origin):
            kind = .local(.shortcut)
            shortcut = ShortcutDraft(ShortcutBinding(chord: chord))
            receiver = .step(origin)
        case .delay(let tenths):
            kind = .delay
            self.tenths = min(max(tenths, Self.delays.lowerBound), Self.delays.upperBound)
        case .ha(let server, let entity, let power):
            kind = .home
            choose(Device(server: server, entity: entity))
            if powers.contains(power) { self.power = power }
        case .discord(let voice):
            kind = .discord
            self.voice = voice
        case .obs(let output):
            kind = .obs
            self.output = output
        case .folder(let id):
            kind = .folder
            folder = id
        case .page(let id):
            kind = .page
            page = id
        }
    }

    // MARK: Queries

    var powers: [MultiPower] { device.map { MultiPower.choices(for: $0.entity) } ?? [] }

    func target(_ kind: LocalKind) -> LocalAction? { targets[kind] }

    /// The item on disk that the shown kind depends on.
    var shownTarget: LocalAction? {
        guard case .local(let kind) = kind else { return nil }
        if kind == .shortcut { return receiver == .application ? shortcut.app.map { LocalAction.app($0.path) } : nil }
        return targets[kind]
    }

    /// The finished command, or what is still missing. Whether a target is available right now does not
    /// matter, so that a saved step survives a missing app or an offline server.
    func command(earlier: [MultiStep], board: Board) -> Result<MultiCommand, Problem> {
        switch kind {
        case .local(let kind):
            return local(kind, earlier: earlier)
        case .delay:
            return .success(.delay(tenths))
        case .home:
            guard let device, powers.contains(power) else { return .failure(.device) }
            return .success(.ha(device.server, device.entity, power))
        case .discord:
            guard let voice else { return .failure(.voice) }
            return .success(.discord(voice))
        case .obs:
            guard let output else { return .failure(.output) }
            return .success(.obs(output))
        case .folder:
            guard let folder, board.folderIDs.contains(folder) else { return .failure(.folder) }
            return .success(.folder(folder))
        case .page:
            guard let page, board.pages.contains(page) else { return .failure(.page) }
            return .success(.page(page))
        }
    }

    /// Nil until the draft is complete. Keeps the ID of the edited step.
    func step(earlier: [MultiStep], board: Board) -> MultiStep? {
        guard case .success(let finished) = command(earlier: earlier, board: board) else { return nil }
        return MultiStep(id: id, command: finished, continueOnFailure: continueOnFailure)
    }

    private func local(_ kind: LocalKind, earlier: [MultiStep]) -> Result<MultiCommand, Problem> {
        switch kind {
        case .app, .quit, .file, .folder:
            guard let target = targets[kind], target.isValid else { return .failure(.target(kind)) }
            return .success(.local(target, wait: kind == .app && wait))
        case .url:
            let action = LocalAction.url(address.trimmingCharacters(in: .whitespacesAndNewlines))
            return action.isValid ? .success(.local(action, wait: false)) : .failure(.address)
        case .media:
            guard let media else { return .failure(.media) }
            return .success(.local(.media(media), wait: false))
        case .shortcut:
            guard receiver != .unassigned else { return .failure(.receiver) }
            guard let chord = shortcut.chord else { return .failure(.key) }
            if case .step(let id) = receiver {
                guard MultiStepOrigin.all(in: earlier).contains(where: { $0.id == id }) else {
                    return .failure(.origin)
                }
                return .success(.shortcut(chord, openedBy: id))
            }
            var complete = shortcut
            complete.receiver = receiver == .application ? .application : .current
            guard let binding = complete.binding else { return .failure(.receiver) }
            return .success(.local(.shortcut(binding), wait: false))
        }
    }

    // MARK: Edits

    /// Takes an app, a file or a Finder folder. Other actions have fields of their own.
    mutating func choose(_ action: LocalAction) {
        switch action {
        case .openApp, .quit, .file, .folder:
            if action.isValid { targets[action.kind] = action }
        default: break
        }
    }

    /// Keeps the chosen power if the new device supports it too.
    mutating func choose(_ device: Device) {
        self.device = device
        if !powers.contains(power), let first = powers.first { power = first }
    }

    /// Everything a step can control, in the order given.
    static func devices(in entities: [HAEntity], matching query: String) -> [HAEntity] {
        entities.filter { !MultiPower.choices(for: $0.id).isEmpty && $0.matches(query) }
    }
}

// MARK: - Sheet

/// A pending lookup belongs to one step, target and editing session. Fields such as the
/// wait toggle can still change without invalidating the target under inspection.
struct MultiStepPick: Equatable, Sendable {
    enum Purpose: Equatable, Sendable { case target(LocalKind, LocalAction), receiver(URL) }
    let id = UUID()
    let purpose: Purpose
    let scope: TargetPickScope
    private let step: UUID
    let previous: LocalAction?

    init(_ purpose: Purpose, draft: MultiStepDraft, scope: TargetPickScope) {
        self.purpose = purpose
        self.scope = scope
        step = draft.id
        previous = draft.shownTarget
    }

    @MainActor func isCurrent(_ draft: MultiStepDraft, in model: EditorModel) -> Bool {
        guard !model.readOnly, model.pickScope == scope, draft.id == step, draft.shownTarget == previous else {
            return false
        }
        switch purpose {
        case .target(let kind, _): return draft.kind == .local(kind)
        case .receiver: return draft.kind == .local(.shortcut) && draft.receiver == .application
        }
    }
}

/// Edits one step of a multi action. Nothing here runs a command.
@MainActor
struct MultiStepSheet: View {
    private static let functionKeys = ShortcutChord.keys.filter {
        ShortcutChord(keyCode: $0, modifiers: []).isFunctionKey
    }
    private static let otherKeys = ShortcutChord.keys.filter {
        !ShortcutChord(keyCode: $0, modifiers: []).isFunctionKey
    }

    private let imported: ImportDraftStep?
    private let importedOrigins: [MultiStepOrigin]?
    private let isNew: Bool
    private let earlier: [MultiStep]
    private let board: Board
    @ObservedObject private var home: HomeAssistant
    @ObservedObject private var model: EditorModel
    private let onApply: (MultiStep) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: MultiStepDraft
    @State private var picked: MultiStepPick?
    @State private var failure: String?
    @State private var review: LocalTargetReview?
    @State private var showsDevices = false

    init(step: MultiStep?, earlier: [MultiStep], board: Board, home: HomeAssistant, model: EditorModel,
         imported: ImportDraftStep? = nil, importedOrigins: [MultiStepOrigin]? = nil,
         onApply: @escaping (MultiStep) -> Void) {
        self.imported = imported
        self.importedOrigins = importedOrigins
        isNew = step == nil
        self.earlier = earlier
        self.board = board
        self.home = home
        self.model = model
        self.onApply = onApply
        var initial = MultiStepDraft(step)
        if let imported, step == nil {
            switch imported.kind {
            case .shortcut:
                initial.kind = .local(.shortcut)
                initial.receiver = .unassigned
                if let chord = imported.suggestedChord { initial.shortcut.record(chord) }
            case .media: initial.kind = .local(.media)
            case .delay: initial.kind = .delay
            case .open, .unsupported: break
            }
        }
        _draft = State(initialValue: initial)
    }

    var body: some View {
        let command = draft.command(earlier: earlier, board: board)
        VStack(alignment: .leading, spacing: 0) {
            header.padding([.horizontal, .top], 20).padding(.bottom, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    fields
                    if let app = draft.shownTarget?.selectedApp {
                        note("\(app.path)\n\(app.bundleID)")
                    }
                    if let review, draft.shownTarget == review.action {
                        LocalTargetReviewNote(review: review, label: "\(draft.kind.title) 대상 다시 연결",
                                              hint: "표시된 앱을 확인하고 단계에 적용합니다. 목록을 저장해야 바뀝니다.") { replacement in
                            guard draft.shownTarget == review.action else { return }
                            begin(.target(replacement.kind, replacement), scope: model.pickScope)
                        }
                        .disabled(picked != nil || model.readOnly)
                    }
                    if case .success(let command) = command, let text = command.multiWarning { note(text, .orange) }
                    Divider().padding(.vertical, 4)
                    if imported == nil { failurePolicy }
                    else { note("가져온 단계는 실패하면 중지합니다.") }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer(command).padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(width: 460, height: 480)
        .onChange(of: draft) { failure = nil }
        .onChange(of: failure) { if let failure { Spoken.say(failure) } }
        .task(id: draft.shownTarget) {
            review = nil
            guard let target = draft.shownTarget else { return }
            let found = await LocalTargetReview.load(target)
            if !Task.isCancelled { review = found }
        }
        .onChange(of: model.pickScope) { picked = nil }
        .onChange(of: model.readOnly) { picked = nil }
        .task(id: picked) { if let picked { await finish(picked) } }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(isNew ? "단계 추가" : "단계 편집").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            if let imported {
                if imported.kind == .open {
                    Picker("동작", selection: $draft.kind) {
                        kinds([.local(.app), .local(.file), .local(.folder), .local(.url)])
                    }.disabled(picked != nil)
                } else {
                    Text(draft.kind.title)
                }
            } else {
                Picker("동작", selection: $draft.kind) {
                    Section("이 Mac") { kinds(MultiStepKind.mac) }
                    Section("서비스") { kinds(MultiStepKind.services) }
                    Section("흐름과 이동") { kinds(MultiStepKind.flow) }
                }.disabled(picked != nil)
            }
        }
    }

    private func kinds(_ kinds: [MultiStepKind]) -> some View {
        ForEach(kinds, id: \.self) { Text($0.title).tag($0) }
    }

    @ViewBuilder private var fields: some View {
        switch draft.kind {
        case .local(.app):
            targetButton(.app, "열 앱 선택…")
            Toggle("앱이 열릴 때까지 기다리기", isOn: $draft.wait)
            note("켜면 앱이 맨 앞에 나온 뒤 다음 단계로 넘어갑니다. 꺼도 이 앱에 단축키를 보내기 전에는 기다립니다.")
        case .local(.quit): targetButton(.quit, "종료할 앱 선택…")
        case .local(.file): targetButton(.file, "파일 선택…")
        case .local(.folder): targetButton(.folder, "Finder 폴더 선택…")
        case .local(.url):
            TextField("https://example.com", text: $draft.address)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .accessibilityLabel("웹 주소")
        case .local(.media):
            menu("미디어", $draft.media, MediaAction.allCases, unset: "동작 선택") { $0.title }
            if let media = draft.media { note(media.help) }
        case .local(.shortcut): shortcutFields
        case .home: homeFields
        case .discord:
            menu("Discord", $draft.voice, MultiVoice.allCases, unset: "동작 선택") { $0.multiTitle }
            note("이미 원하는 상태면 바꾸지 않고 넘어갑니다.")
            note(Self.serviceHelp)
        case .obs:
            menu("OBS", $draft.output, MultiOutput.allCases, unset: "동작 선택") { $0.multiTitle }
            if draft.output == .splitRecord { note("OBS의 파일 자동 분할 설정이 필요합니다.") }
            note(Self.serviceHelp)
        case .delay: delayFields
        case .folder:
            let names = FolderLinks.names(in: board)
            menu("폴더", $draft.folder, board.folderIDs,
                 unset: draft.folder == nil ? "폴더 선택" : "찾을 수 없는 폴더") { names[$0] ?? "폴더" }
            if board.folderIDs.isEmpty { note("폴더가 없습니다. 편집기에서 먼저 만드세요.") }
            note(Self.navigationHelp)
        case .page:
            menu("페이지", $draft.page, board.pages,
                 unset: draft.page == nil ? "페이지 선택" : "찾을 수 없는 페이지") {
                BoardPlace.label(for: $0, in: board)
            }
            note(Self.navigationHelp)
        }
    }

    private static let serviceHelp =
        "앱이 꺼져 있으면 실행만 요청하고 중지합니다. 이어서 실행하려면 앞 단계에 ‘앱 열기’로 그 앱을 추가하세요."
    private static let navigationHelp = "폴더 열기와 페이지 이동은 하나만, 마지막 단계로만 쓸 수 있습니다."

    // MARK: Fields

    private func targetButton(_ kind: LocalKind, _ prompt: String) -> some View {
        let name = draft.target(kind)?.path.map { ($0 as NSString).lastPathComponent }
        let scope = model.pickScope
        let previous = draft
        return pickButton(name, prompt) {
            guard !model.readOnly, picked == nil, let url = kind.pickURL(context: "다중 동작"),
                  draft == previous else { return }
            choose(url, for: kind, scope: scope)
        }
            .help("Finder에서 항목 하나를 여기에 놓아도 됩니다.")
            .finderDrop(kind: kind, enabled: picked == nil && !model.readOnly, scope: scope) { url in
                guard draft == previous else { return }
                choose(url, for: kind, scope: scope)
            }
    }

    private func pickButton(_ name: String?, _ prompt: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(name ?? prompt).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "ellipsis").foregroundStyle(.secondary)
            }
        }
        .disabled(picked != nil || model.readOnly)
        .accessibilityLabel(prompt)
        .accessibilityValue(name ?? "선택 안 함")
    }

    private var delayFields: some View {
        HStack(spacing: 12) {
            Slider(value: Binding(get: { Double(draft.tenths) }, set: { draft.tenths = Int($0.rounded()) }),
                   in: Double(MultiStepDraft.delays.lowerBound)...Double(MultiStepDraft.delays.upperBound))
                .accessibilityLabel("기다리는 시간")
                .accessibilityValue(MultiCommand.seconds(draft.tenths))
            Stepper(value: $draft.tenths, in: MultiStepDraft.delays) {
                Text(MultiCommand.seconds(draft.tenths)).monospacedDigit().frame(width: 52, alignment: .trailing)
            }
        }
    }

    @ViewBuilder private var shortcutFields: some View {
        HStack(alignment: .top) {
            Text(draft.shortcut.chord?.label ?? "선택 안 함")
                .font(.title3.weight(.semibold))
                .foregroundStyle(draft.shortcut.chord == nil ? Color.secondary : Color.primary)
                .accessibilityLabel("선택한 단축키")
                .accessibilityValue(draft.shortcut.chord?.label ?? "선택 안 함")
            Spacer(minLength: 12)
            ShortcutRecorder(chord: { draft.shortcut.record($0) }).id(draft.id)
        }
        HStack(spacing: 6) {
            ForEach(ShortcutModifierKey.allCases, id: \.self) { key in
                Toggle(key.title, isOn: Binding(
                    get: { draft.shortcut.modifiers.contains(key.flag) }, set: { draft.shortcut.set(key, on: $0) }
                ))
            }
        }
        .toggleStyle(.button)
        Picker("키", selection: Binding(
            get: { draft.shortcut.keyCode }, set: { if let code = $0 { draft.shortcut.choose(code) } }
        )) {
            if draft.shortcut.keyCode == nil { Text("키 선택").tag(nil as UInt16?) }
            Section("기능 키") { keys(Self.functionKeys) }
            Section("문자와 기타 키") { keys(Self.otherKeys) }
        }
        receiverFields
        note(LocalAction.eventPermissionHelp)
        AccessibilitySettingsButton().controlSize(.small)
    }

    private func keys(_ codes: [UInt16]) -> some View {
        ForEach(codes, id: \.self) { Text(ShortcutChord.name(for: $0) ?? "").tag(Optional($0)) }
    }

    @ViewBuilder private var receiverFields: some View {
        let origins = importedOrigins ?? MultiStepOrigin.all(in: earlier)
        Picker("받는 앱", selection: $draft.receiver) {
            if draft.receiver == .unassigned { Text("받는 앱 선택").tag(MultiStepReceiver.unassigned) }
            Text("현재 앱").tag(MultiStepReceiver.current)
            Text("지정한 앱").tag(MultiStepReceiver.application)
            if case .step(let id) = draft.receiver, !origins.contains(where: { $0.id == id }) {
                Text("앞 단계 다시 선택 필요").tag(draft.receiver)
            }
            if !origins.isEmpty {
                Section("앞 단계에서 연 앱") {
                    ForEach(origins) { Text($0.title).tag(MultiStepReceiver.step($0.id)) }
                }
            }
        }
        switch draft.receiver {
        case .unassigned:
            note("이 단축키를 받을 앱을 직접 선택하세요.", .orange)
        case .current:
            note("키를 누른 순간 맨 앞에 있던 앱으로 보냅니다. 앞 단계에서 다른 앱이 앞으로 나오면 보내지 않고 중지합니다.")
        case .application:
            pickButton(draft.shortcut.app?.name, "앱 선택…", action: pickReceiver)
            note("키를 누를 때 이미 실행 중인 앱에만 보냅니다. 앞 단계에서 여는 앱은 ‘앞 단계에서 연 앱’에서 고르세요.")
        case .step:
            note("그 앱이 맨 앞에 나올 때까지 기다린 뒤 보냅니다.")
        }
    }

    @ViewBuilder private var homeFields: some View {
        Button { showsDevices = true } label: {
            HStack {
                Text(deviceTitle ?? "기기·장면·스크립트 선택…").lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel("기기 선택")
        .accessibilityValue(deviceTitle ?? "선택 안 함")
        .popover(isPresented: $showsDevices, arrowEdge: .bottom) {
            MultiStepDevicePicker(home: home, selectedID: currentDevice?.entity, onPick: { choose($0) })
        }
        if draft.powers.count > 1 {
            Picker("전원", selection: $draft.power) {
                ForEach(draft.powers, id: \.self) { Text($0.multiTitle).tag($0) }
            }
            .pickerStyle(.segmented)
        }
        if let text = deviceNotice { note(text, .orange) }
    }

    /// The device only if it belongs to the connected server. IDs of other servers mean nothing here.
    private var currentDevice: MultiStepDraft.Device? {
        draft.device.flatMap { $0.server == home.serverID ? $0 : nil }
    }

    private var deviceTitle: String? {
        draft.device.map {
            MultiCommand.deviceName($0.entity, on: $0.server, home: home)
                ?? "저장된 \(MultiCommand.deviceKind($0.entity))"
        }
    }

    private var deviceNotice: String? {
        guard let device = draft.device else {
            return home.ready ? nil : "오프라인: 연결 후 기기를 선택할 수 있습니다."
        }
        if let server = home.serverID, server != device.server {
            return "다른 서버의 기기입니다. 그대로 두거나 다시 선택하세요."
        }
        if !home.ready { return "오프라인입니다. 저장된 기기는 그대로 유지됩니다." }
        return home.entity(device.entity) == nil ? "현재 서버에서 찾을 수 없는 기기입니다." : nil
    }

    private func choose(_ id: String) {
        showsDevices = false
        guard let server = home.serverID, home.entity(id) != nil, !MultiPower.choices(for: id).isEmpty else {
            failure = "이 항목은 선택할 수 없습니다. 연결 상태를 확인하세요."
            return
        }
        draft.choose(MultiStepDraft.Device(server: server, entity: id))
    }

    // MARK: Bottom

    private var failurePolicy: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("실패하면", selection: $draft.continueOnFailure) {
                Text("중지").tag(false)
                Text("다음 단계 계속").tag(true)
            }
            .pickerStyle(.segmented)
            note("잠금, 연결 끊김, 결과를 알 수 없는 경우에는 항상 중지합니다.")
        }
    }

    /// While a shortcut is edited, Return is a key to choose and must not apply the step.
    private func footer(_ command: Result<MultiCommand, MultiStepDraft.Problem>) -> some View {
        HStack(alignment: .center, spacing: 10) {
            if picked != nil {
                note("고른 항목을 확인하는 중입니다.")
            } else if let failure {
                note(failure, .orange)
            } else if case .failure(let problem) = command {
                note(problem.text)
            }
            Spacer(minLength: 0)
            Button("취소", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(isNew ? "추가" : "적용", action: apply)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(draft.kind == .local(.shortcut) ? nil : .defaultAction)
                .disabled((try? command.get()) == nil || picked != nil || model.readOnly)
                .help(applyHelp(command))
        }
    }

    private func applyHelp(_ command: Result<MultiCommand, MultiStepDraft.Problem>) -> String {
        if picked != nil { return "고른 항목을 확인하는 중입니다." }
        if case .failure(let problem) = command { return problem.text }
        return isNew ? "단계를 목록에 추가합니다." : "바꾼 단계를 목록에 적용합니다."
    }

    private func apply() {
        guard !model.readOnly, picked == nil, let step = draft.step(earlier: earlier, board: board) else { return }
        onApply(step)
        dismiss()
    }

    // MARK: Panel

    private func pickReceiver() {
        guard !model.readOnly, picked == nil else { return }
        let scope = model.pickScope
        let previous = draft
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.prompt = "선택"
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(filePath: "/Applications", directoryHint: .isDirectory)
        guard panel.runModal() == .OK, let url = panel.url, draft == previous else { return }
        begin(.receiver(url), scope: scope)
    }

    private func choose(_ url: URL, for kind: LocalKind, scope: TargetPickScope) {
        guard !model.readOnly, picked == nil, model.pickScope == scope else { return }
        guard let action = kind.action(for: url) else { failure = kind.wrongItem; return }
        begin(.target(kind, action), scope: scope)
    }

    private func begin(_ purpose: MultiStepPick.Purpose, scope: TargetPickScope) {
        let pick = MultiStepPick(purpose, draft: draft, scope: scope)
        guard picked == nil, pick.isCurrent(draft, in: model) else { return }
        failure = nil
        picked = pick
    }

    private func finish(_ pick: MultiStepPick) async {
        func isCurrent() -> Bool {
            !Task.isCancelled && picked == pick && pick.isCurrent(draft, in: model)
        }
        defer { if picked == pick { picked = nil } }
        guard isCurrent() else { return }
        switch pick.purpose {
        case .receiver(let url):
            let app = await ShortcutApp.load(url)
            guard isCurrent() else { return }
            if let app { draft.shortcut.app = app } else { failure = "이 앱은 쓸 수 없습니다. 다른 앱을 선택하세요." }
        case .target(let kind, let choice):
            let action = await kind.resolve(choice, replacing: pick.previous)
            guard isCurrent() else { return }
            guard let action else {
                failure = LocalKind.unconfirmed
                review = nil
                return
            }
            let state = await action.targetState()
            guard isCurrent() else { return }
            if state == .usable { draft.choose(action) } else { failure = kind.notice(for: state) }
        }
    }

    // MARK: Helpers

    /// Offers an unset row only while nothing listed is selected.
    private func menu<Value: Hashable>(_ title: String, _ selection: Binding<Value?>, _ values: [Value],
                                       unset: String, name: @escaping (Value) -> String) -> some View {
        Picker(title, selection: selection) {
            if selection.wrappedValue.map({ !values.contains($0) }) ?? true {
                Text(unset).tag(selection.wrappedValue)
            }
            ForEach(values, id: \.self) { Text(name($0)).tag(Optional($0)) }
        }
    }

    private func note(_ text: String, _ color: Color = .secondary) -> some View {
        Text(verbatim: text).font(.caption).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Devices

/// The rows of the device search and the one that Return picks.
struct MultiStepDeviceResults {
    private(set) var ids: [String] = []
    /// The text the rows belong to. Nil until the first search.
    private(set) var query: String?
    var highlight: String?

    /// New text highlights its first result. When only the devices changed, no other row may take the place
    /// of the highlighted one, since Return would pick it unnoticed.
    mutating func show(_ ids: [String], for query: String) {
        let isNew = query != self.query
        self.ids = ids
        self.query = query
        if isNew {
            highlight = query.allSatisfy(\.isWhitespace) ? nil : ids.first
        } else if let highlight, !ids.contains(highlight) {
            self.highlight = nil
        }
    }

    /// Returns the row that is highlighted now, or nil if there is none.
    mutating func move(_ delta: Int) -> String? {
        guard !ids.isEmpty else { return nil }
        let index = highlight.flatMap { ids.firstIndex(of: $0) }
        highlight = ids[index.map { min(max($0 + delta, 0), ids.count - 1) } ?? 0]
        return highlight
    }

    /// Nil if the rows still belong to other text.
    func choice(for query: String) -> String? {
        guard query == self.query, let highlight, ids.contains(highlight) else { return nil }
        return highlight
    }
}

/// Searches the entities a step can control. Caches matching IDs; rows read live values.
@MainActor
private struct MultiStepDevicePicker: View {
    private struct Key: Hashable {
        let query: String, generation: UInt64, ready: Bool, revision: UInt64
    }

    @ObservedObject var home: HomeAssistant
    let selectedID: String?
    let onPick: (String) -> Void
    @State private var query = ""
    @State private var results = MultiStepDeviceResults()
    @FocusState private var searching: Bool

    private var key: Key {
        Key(query: query, generation: home.generation, ready: home.ready, revision: home.catalogRevision)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("이름, ID로 검색", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searching)
                .accessibilityLabel("기기 검색")
                .onSubmit(submit)
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
            list.frame(maxWidth: .infinity, maxHeight: .infinity)
            Text("↑↓ 이동 · Return 선택").font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(width: 400, height: 340)
        .onAppear { searching = true }
        .task(id: key) {
            if results.query != nil {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
            }
            search()
        }
    }

    private func search() {
        let isTyped = results.query != nil && results.query != query
        results.show(home.ready ? MultiStepDraft.devices(in: home.entities, matching: query).map(\.id) : [], for: query)
        guard isTyped, home.ready else { return }
        if let id = results.highlight { announce(id) } else if results.ids.isEmpty { Spoken.say("항목 없음") }
    }

    /// If typing outran the search, the first Return only shows the new results.
    private func submit() {
        guard results.query == query else { return search() }
        if let id = results.choice(for: query) { onPick(id) }
    }

    /// The focus stays in the search field, so VoiceOver would not read the highlighted row by itself.
    private func move(_ delta: Int) -> KeyPress.Result {
        guard let id = results.move(delta) else { return .ignored }
        announce(id)
        return .handled
    }

    private func announce(_ id: String) {
        let name = home.entity(id)?.name ?? "찾을 수 없는 항목"
        Spoken.say("\(name), \(MultiCommand.deviceKind(id))\(id == selectedID ? ", 현재 선택" : "")")
    }

    @ViewBuilder private var list: some View {
        if !home.ready {
            ContentUnavailableView("오프라인", systemImage: "wifi.slash", description: Text("연결 후 선택할 수 있습니다."))
        } else if results.query != nil, results.ids.isEmpty {
            ContentUnavailableView("항목 없음", systemImage: "magnifyingglass",
                                   description: Text("다른 이름이나 ID로 검색하세요."))
        } else {
            ScrollViewReader { proxy in
                List(results.ids, id: \.self, selection: $results.highlight) { row($0) }
                    .onKeyPress(keys: [.return], phases: .down) { _ in submit(); return .handled }
                    .onChange(of: results.highlight) { _, id in if let id { proxy.scrollTo(id) } }
            }
        }
    }

    private func row(_ id: String) -> some View {
        let item = home.entity(id)
        return Button { onPick(id) } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item?.name ?? "찾을 수 없는 항목").lineLimit(1)
                    Text(verbatim: id).font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Text(MultiCommand.deviceKind(id)).font(.caption).foregroundStyle(.secondary)
                Image(systemName: "checkmark").opacity(id == selectedID ? 1 : 0).accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(item == nil)
        .accessibilityAddTraits(id == selectedID ? .isSelected : [])
    }
}

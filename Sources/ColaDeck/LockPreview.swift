import AppKit
import DeckCore
import SwiftUI

// MARK: - Session

/// A lock screen of its own, moved by the same rules as the device. It never reaches the editor, the device
/// or a service: following a key is all that a press can do here.
struct LockPreviewSession {
    enum Source: Hashable {
        case saved
        /// The saved board with all unsaved input.
        case draft
    }

    /// What the lock screen makes of one gesture.
    struct Input: Identifiable, Equatable {
        let longPress: Bool
        let reason: String
        /// Whether it leads to another panel right now.
        let opens: Bool
        var id: Bool { longPress }
        let title: String
        let action: String
    }

    private struct Unreadable: LocalizedError {
        var errorDescription: String? { "배치를 열지 못해 미리 볼 수 없습니다." }
    }

    private(set) var source = Source.saved
    /// Nil if there is nothing to preview; `failure` then tells why.
    private(set) var board: Board?
    private(set) var failure: String?
    private(set) var screen = DeviceScreen()
    /// Always a key that is visible on the current panel.
    private(set) var selection: Int?

    var isBlackout: Bool { board != nil && screen.page == nil }
    var selectedEntry: Entry? { selection.flatMap { entry(at: $0) } }

    /// Where the preview is. Names nothing, because the device does not show any names either.
    var place: String {
        guard let page = screen.page else { return isBlackout ? "모든 키 꺼짐" : "미리보기 없음" }
        if !screen.path.isEmpty { return "폴더 안 · \(screen.path.count)단계" }
        return page == board?.activeLockedStart ? "잠금 시작 화면" : "이동한 페이지"
    }

    // MARK: Boards

    /// Only reads the model.
    @MainActor mutating func load(_ source: Source, from model: EditorModel) {
        guard model.diagnostic == nil else { return show(.failure(Unreadable()), from: source) }
        show(Result { try source == .saved ? model.layout : model.lockPreviewDraft() }, from: source)
    }

    /// Another source starts over. A changed board of the same source keeps the route while it is still
    /// allowed, as the device does.
    mutating func show(_ result: Result<Board, any Error>, from source: Source) {
        let continues = source == self.source && board != nil
        self.source = source
        switch result {
        case .failure(let error):
            board = nil
            failure = error.localizedDescription
            screen = DeviceScreen()
            selection = nil
        case .success(let next):
            let old = screen
            board = next
            failure = nil
            if continues { screen.refresh(next) } else { screen.transition(to: .locked, board: next) }
            if !continues || Self.moved(from: old, to: screen) || selectedEntry == nil { selection = nil }
        }
    }

    // MARK: Keys

    mutating func restart() {
        guard let board else { return }
        screen.transition(to: .locked, board: board)
        selection = nil
    }

    mutating func select(_ index: Int) {
        if entry(at: index) != nil { selection = index }
    }

    /// Selects the next visible key in this direction, or the first one if none is selected.
    mutating func moveSelection(_ direction: MoveCommandDirection) {
        guard var index = selection else {
            selection = screen.entries.firstIndex { $0 != nil }
            return
        }
        while let next = DeckSpec.neighbor(of: index, toward: direction, grid: board?.grid ?? .mk2) {
            if entry(at: next) != nil {
                selection = next
                return
            }
            index = next
        }
    }

    /// Follows the key if this gesture leads anywhere, and otherwise only selects it. A key with a long
    /// press acts on its release on the device, which `open` stands for as well.
    @discardableResult
    mutating func press(_ index: Int, longPress: Bool = false) -> Bool {
        guard let board, entry(at: index) != nil else { return false }
        let old = screen
        guard screen.open(index, longPress: longPress, board: board), Self.moved(from: old, to: screen) else {
            selection = index
            return false
        }
        // Back selects the key that had opened the folder.
        selection = nil
        if let step = old.path.last, step.page == screen.page, screen.path.count == old.path.count - 1 {
            select(step.index)
        }
        return true
    }

    func opens(_ index: Int, longPress: Bool) -> Bool {
        guard let board else { return false }
        var next = screen
        return next.open(index, longPress: longPress, board: board) && Self.moved(from: screen, to: next)
    }

    /// Only describe the gesture. A hidden service, file path or account must not reach VoiceOver.
    private func actionLabel(_ entry: Entry, longPress: Bool) -> String {
        switch entry.kind {
        case .back: return "뒤로"
        case .folder: return "폴더 열기"
        case .previous: return "이전 페이지"
        case .next: return "다음 페이지"
        case .regular: break
        }
        switch longPress ? entry.longAction : entry.action {
        case .ha(let binding)?: return binding.canTogglePower ? "기기 \(binding.fixedPowerTitle ?? "전원 전환")" : "상태 표시"
        case .discord(let binding)?: return "Discord " + binding.action.title
        case .obs(let action)?: return action.title
        case .folder?: return "폴더 열기"
        case .preset?: return "에어컨 프리셋"
        case .previousPage?: return "이전 페이지"
        case .nextPage?: return "다음 페이지"
        case .local?: return "Mac 동작"
        case .quota?: return "AI 사용량 새로고침"
        case .multi?: return "다중 동작"
        case nil:
            if longPress, let output = entry.integratedOBS { return output.title + " 종료" }
            return "동작 없음"
        }
    }

    /// Empty for anything that is not visible.
    func inputs(at index: Int) -> [Input] {
        guard let board, let page = screen.page, let entry = entry(at: index) else { return [] }
        let hasLong = entry.kind == .regular && (entry.longAction != nil || entry.integratedOBS != nil)
        return (hasLong ? [false, true] : [false]).map { longPress in
            let input = LockInput(page: page, index: index, longPress: longPress)
            return Input(longPress: longPress, reason: LockPolicy.check(input, in: board).reason,
                         opens: opens(index, longPress: longPress),
                         title: longPress ? "길게 누르기" : (entry.discord?.action.temporary == true ? "누르는 동안" : "짧게 누르기"),
                         action: actionLabel(entry, longPress: longPress))
        }
    }

    var showsBattery: Bool {
        guard let board else { return false }
        return screen.entries.indices.contains { screen.battery(at: $0, board: board) != nil }
    }

    /// The faces the device would draw at this moment. Keys that are not visible have none.
    @MainActor func faces(home: HomeAssistant, services: ServiceReader, now: Date,
                          percent: (BatteryRule) -> Int? = { _ in nil }) -> [DeviceFace?] {
        screen.entries.enumerated().map { index, entry in
            guard let board, let entry else { return nil }
            var face = DeviceFace(entry, at: index, screen: screen, board: board, home: home, now: now,
                                  services: services)
            if let rule = screen.battery(at: index, board: board) {
                face.applyBattery(BatteryFace(rule, percent: percent(rule)))
            }
            return face
        }
    }

    /// What VoiceOver hears after the selection or the panel changed. Made of the drawn faces only, so
    /// nothing hidden can be spoken. Nil if there is nothing to tell.
    func announcement(moved: Bool, faces: [DeviceFace?]) -> String? {
        var parts = moved ? [place] : []
        if let selection, entry(at: selection) != nil, faces.indices.contains(selection), let face = faces[selection] {
            parts += ["\(selection + 1)번 키", face.spokenText]
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private func entry(at index: Int) -> Entry? {
        screen.entries.indices.contains(index) ? screen.entries[index] : nil
    }

    private static func moved(from old: DeviceScreen, to new: DeviceScreen) -> Bool {
        old.page != new.page || old.path != new.path
    }
}

extension DeviceFace {
    /// Exactly the texts drawn on the key, for VoiceOver.
    var spokenText: String {
        let state = KeyRenderer.visibleText(drawnState), value = KeyRenderer.visibleText(drawnValue)
        var texts = [tile.title, tile.subtitle, state, value]
        if state == nil, value == nil, let quota {
            texts += [quota.account, quota.primary, quota.countdown, quota.secondary, quota.note]
        }
        let visible = texts.compactMap { KeyRenderer.visibleText($0) }
        return visible.isEmpty ? "이름 없는 키" : visible.joined(separator: ", ")
    }
}

/// Everything in the editor that the preview depends on.
struct LockDraftOption {
    let available: Bool
    let title: String

    @MainActor init(_ model: EditorModel) {
        let count = model.draftEntries.count
        available = count > 0 || model.hasIncompleteInput
        if model.hasIncompleteInput { title = "초안 · 선택 중인 동작 있음" }
        else { title = count == 0 ? "저장 전 변경 없음" : "저장 전 변경 \(count)개 포함" }
    }
}

private struct LockPreviewInputs: Equatable {
    struct Slot: Equatable {
        let page: UUID
        let index: Int
        let draft: TileDraft
    }

    let layout: Board
    let isBlocked: Bool
    let drafts: [Slot]

    @MainActor init(_ model: EditorModel) {
        layout = model.layout
        isBlocked = model.diagnostic != nil || model.isProtected || model.hasIncompleteInput
        drafts = model.draftEntries.map { Slot(page: $0.page, index: $0.index, draft: $0.draft) }
    }
}

// MARK: - Sheet

@MainActor
struct LockPreview: View {
    @ObservedObject private var model: EditorModel
    private let device: DeckController
    @State private var session: LockPreviewSession
    @Environment(\.dismiss) private var dismiss

    init(model: EditorModel, device: DeckController) {
        _model = ObservedObject(wrappedValue: model)
        self.device = device
        var session = LockPreviewSession()
        session.load(.saved, from: model)
        _session = State(initialValue: session)
    }

    var body: some View {
        VStack(spacing: 0) {
            header.padding(20)
            Divider()
            HStack(alignment: .top, spacing: 20) {
                VStack(spacing: 10) {
                    placeBar
                    deck
                }
                .frame(width: LockPreviewDeck.size.width)
                LockPreviewInspector(session: $session)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(20)
            Divider()
            footer.padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(width: 880, height: 570)
        .preferredColorScheme(.dark)
        .onChange(of: LockPreviewInputs(model)) { session.load(session.source, from: model) }
    }

    private var header: some View {
        let option = LockDraftOption(model)
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("잠금 화면 미리보기").font(.title3.weight(.semibold))
                Text("지금 잠그면 기기에 보일 화면입니다.").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("미리 볼 배치", selection: Binding(
                get: { session.source },
                set: { session.load($0, from: model) }
            )) {
                Text("저장된 배치").tag(LockPreviewSession.Source.saved)
                Text(option.title).tag(LockPreviewSession.Source.draft)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(!option.available && session.source == .saved)
            .accessibilityLabel("미리 볼 배치")
        }
    }

    private var placeBar: some View {
        HStack {
            Label(session.place, systemImage: "lock.fill")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            Button("처음으로") { session.restart() }
                .controlSize(.small)
                .disabled(session.screen.page == nil)
                .help("기기를 다시 잠갔을 때처럼 잠금 시작 화면으로 돌아갑니다.")
        }
    }

    @ViewBuilder private var deck: some View {
        if let failure = session.failure {
            ContentUnavailableView("미리 볼 수 없습니다", systemImage: "exclamationmark.triangle",
                                   description: Text(verbatim: failure))
                .frame(width: LockPreviewDeck.size.width, height: LockPreviewDeck.size.height)
        } else {
            LockPreviewDeck(home: device.home, discord: device.discord, obs: device.obs, quota: device.quota,
                            session: $session)
        }
    }

    private var footer: some View {
        HStack {
            Label("이동만 됩니다. 동작 실행, 기기 전송, 저장은 하지 않습니다.", systemImage: "hand.raised")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }
}

// MARK: - Deck

/// Keeps only the images of the current faces, like the device.
@MainActor
private final class LockPreviewImages {
    private var images: [DeviceFace: CGImage] = [:]

    func draw(_ faces: [DeviceFace?]) -> [CGImage?] {
        var next: [DeviceFace: CGImage] = [:]
        let result = faces.map { face -> CGImage? in
            guard let face else { return nil }
            let image = next[face] ?? images[face]
                ?? KeyRenderer.bitmap(face.tile, pressed: false, state: face.drawnState, value: face.drawnValue,
                                      quota: face.quota, backgroundRGB: face.backgroundRGB)?.cgImage
            next[face] = image
            return image
        }
        images = next
        return result
    }
}

/// Observes the clients, but only ever reads them.
@MainActor
private struct LockPreviewDeck: View {
    private static let side: CGFloat = 88
    private static let gap: CGFloat = 12
    private static let inset: CGFloat = 20
    static let size = CGSize(
        width: CGFloat(DeckSpec.columns) * (side + gap) - gap + 2 * inset,
        height: CGFloat(DeckSpec.rows) * (side + gap) - gap + 2 * inset
    )

    @ObservedObject var home: HomeAssistant
    @ObservedObject var discord: DiscordClient
    @ObservedObject var obs: OBSClient
    @ObservedObject var quota: QuotaCoordinator
    @Binding var session: LockPreviewSession
    @State private var images = LockPreviewImages()
    @ObservedObject private var batteries = BatteryMonitor.shared
    @FocusState private var isFocused: Bool

    var body: some View {
        // Values and hints also expire without an event.
        TimelineView(.periodic(from: .now, by: DisplayRefresh.spacing)) { _ in
            let faces = currentFaces
            panel(faces, images: images.draw(faces))
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background {
            if session.showsBattery {
                Color.clear.onAppear { batteries.beginPicking() }.onDisappear { batteries.endPicking() }
            }
        }
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color(red: 0.08, green: 0.084, blue: 0.092))
                .strokeBorder(.white.opacity(isFocused ? 0.6 : 0.1), lineWidth: isFocused ? 2 : 1)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onMoveCommand { session.moveSelection($0) }
        .onKeyPress(keys: [.return, .space], phases: .down) { _ in
            guard let index = session.selection else { return .ignored }
            session.press(index)
            return .handled
        }
        // Covers arrow keys, presses, the inspector and the way back to the start.
        .onChange(of: Spot(session)) { old, new in
            let moved = old.page != new.page || old.path != new.path
            if let text = session.announcement(moved: moved, faces: currentFaces) { Spoken.say(text) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("잠금 화면, \(session.place)")
    }

    private struct Spot: Equatable {
        let page: UUID?
        let path: [DeviceScreen.Step]
        let selection: Int?

        init(_ session: LockPreviewSession) {
            page = session.screen.page
            path = session.screen.path
            selection = session.selection
        }
    }

    /// All keys are read at the same time.
    private var currentFaces: [DeviceFace?] {
        let services = ServiceReader(discord: discord, obs: obs, quota: { [quota] target, now in
            quota.presentation(target, at: now)
        })
        return session.faces(home: home, services: services, now: Date(), percent: batteries.percent)
    }

    private var grid: DeckGrid { session.board?.grid ?? .mk2 }

    private func panel(_ faces: [DeviceFace?], images: [CGImage?]) -> some View {
        VStack(spacing: Self.gap) {
            ForEach(0..<DeckSpec.rows, id: \.self) { row in
                HStack(spacing: Self.gap) {
                    ForEach(grid.keys(inRow: row), id: \.self) { index in
                        slot(index, face: faces[index], image: images[index])
                    }
                }
            }
        }
    }

    /// An empty slot and a hidden key are the same black key, without any hint at the difference.
    @ViewBuilder private func slot(_ index: Int, face: DeviceFace?, image: CGImage?) -> some View {
        if let face {
            key(index, face: face, image: image)
        } else {
            keyShape.fill(.black)
                .frame(width: grid.editorWidth(of: index, side: Self.side, gap: Self.gap), height: Self.side)
                .accessibilityElement()
                .accessibilityLabel("\(index + 1)번 키")
                .accessibilityValue("꺼짐")
        }
    }

    private func key(_ index: Int, face: DeviceFace, image: CGImage?) -> some View {
        let isSelected = session.selection == index
        let opensShort = session.opens(index, longPress: false)
        let opensLong = session.opens(index, longPress: true)
        return Button {
            isFocused = true
            session.press(index)
        } label: {
            ZStack {
                Color.black
                if let image {
                    // Drawn upside down for the panel of the MK.2.
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: Self.side, height: Self.side)
                        .rotationEffect(.degrees(180))
                }
            }
            .frame(width: grid.editorWidth(of: index, side: Self.side, gap: Self.gap), height: Self.side)
            .clipShape(keyShape)
            .contentShape(keyShape)
        }
        .buttonStyle(.plain)
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(isSelected ? 0.9 : 0), lineWidth: 2)
                .padding(-4)
                .allowsHitTesting(false)
        }
        .contextMenu {
            if opensShort { Button("짧게 눌러 이동") { session.press(index) } }
            if opensLong { Button("길게 눌러 이동") { session.press(index, longPress: true) } }
            Button("키 정보 보기") { session.select(index) }
        }
        .accessibilityLabel("\(index + 1)번 키")
        .accessibilityValue(face.spokenText)
        .accessibilityHint(opensShort ? "누르면 이동합니다." : "누르면 정보를 봅니다.")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityActions {
            if opensLong { Button("길게 눌러 이동") { session.press(index, longPress: true) } }
            Button("키 정보 보기") { session.select(index) }
        }
    }

    private var keyShape: RoundedRectangle { RoundedRectangle(cornerRadius: 14, style: .continuous) }
}

// MARK: - Inspector

/// Describes only the selected key, which is always visible on the current panel.
@MainActor
private struct LockPreviewInspector: View {
    @Binding var session: LockPreviewSession

    var body: some View {
        if let index = session.selection, let entry = session.selectedEntry {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(index + 1)번 키").font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: entry.tile.listName).font(.headline)
                    }
                    .accessibilityElement(children: .combine)
                    ForEach(session.inputs(at: index)) { row($0, at: index) }
                    SettingsNote("설정상 허용 여부입니다. 실제 연결 상태는 권한 관리에서 확인하세요.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if session.isBlackout {
            note("모든 키가 꺼집니다", "잠금 시작 페이지가 없습니다. ‘페이지 관리’에서 정할 수 있습니다.")
        } else if session.failure == nil {
            note("키를 눌러 보세요", """
            이동 키는 기기에서처럼 이동합니다. 다른 키는 잠금 중에 되는 입력을 보여 줍니다.

            길게 눌러 이동하거나 이동 키의 정보를 보려면 오른쪽 클릭하거나 방향키로 고르세요. Return은 짧게 누르기입니다.
            """)
        }
    }

    private func row(_ input: LockPreviewSession.Input, at index: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(input.title).font(.callout.weight(.medium))
                Spacer()
                if input.opens {
                    Button("이동") { session.press(index, longPress: input.longPress) }
                        .controlSize(.small)
                        .accessibilityLabel("\(input.title)로 이동")
                }
            }
            Text(input.action).font(.callout)
            SettingsNote(input.reason)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func note(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

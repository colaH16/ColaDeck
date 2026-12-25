import AppKit
import DeckCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Names

enum LocalKind: CaseIterable, Hashable, Sendable {
    case app, file, folder, url, media, shortcut

    var title: String {
        switch self {
        case .app: "앱 열기"
        case .file: "파일 열기"
        case .folder: "Finder 폴더 열기"
        case .url: "웹 주소 열기"
        case .media: "미디어 제어"
        case .shortcut: "단축키"
        }
    }

    /// Nil if the picked item does not fit this kind, so that the previous action stays.
    func action(for url: URL) -> LocalAction? {
        guard url.isFileURL else { return nil }
        let isApp = url.pathExtension.lowercased() == "app"
        let action: LocalAction
        switch self {
        case .app where isApp: action = .app(url.path)
        case .file where !isApp: action = .file(url.path)
        case .folder where !isApp: action = .folder(url.path)
        default: return nil
        }
        return action.isValid ? action : nil
    }

    /// Why a key cannot open its target, or nil if it can.
    func notice(for state: LocalPath.State) -> String? {
        switch state {
        case .usable: nil
        case .missing: "대상을 찾을 수 없습니다. 다시 선택하세요."
        case .unsupported:
            switch self {
            case .file: "지원하지 않는 파일입니다. 패키지 문서(.rtfd 등), 링크, 실행 권한이 있거나 읽을 수 없는 파일은 열 수 없습니다. 다른 파일을 선택하세요."
            case .folder: "지원하지 않는 폴더입니다. 패키지, 링크, 읽을 수 없는 폴더는 열 수 없습니다. 다른 폴더를 선택하세요."
            default: "지원하지 않는 앱입니다. 다른 앱을 선택하세요."
            }
        }
    }
}

extension MediaAction {
    var title: String {
        switch self {
        case .playPause: "재생·일시 정지"
        case .previous: "이전 곡"
        case .next: "다음 곡"
        case .volumeUp: "음량 높이기"
        case .volumeDown: "음량 낮추기"
        case .mute: "음소거"
        }
    }

    var symbol: String {
        switch self {
        case .playPause: "playpause.fill"
        case .previous: "backward.fill"
        case .next: "forward.fill"
        case .volumeUp: "speaker.wave.3.fill"
        case .volumeDown: "speaker.wave.1.fill"
        case .mute: "speaker.slash.fill"
        }
    }

    /// What the key depends on. Only the transport keys need a permission.
    var help: String {
        switch self {
        case .playPause, .previous, .next:
            LocalAction.eventPermissionHelp
        case .volumeUp, .volumeDown:
            "현재 출력 기기의 음량을 바꿉니다. 일부 HDMI 모니터처럼 Mac에서 음량을 조절할 수 없는 기기에서는 동작하지 않습니다."
        case .mute:
            "현재 출력 기기를 음소거합니다. Mac에서 음소거할 수 없는 기기에서는 동작하지 않습니다."
        }
    }

    fileprivate var failureNotice: String {
        switch self {
        case .playPause, .previous, .next:
            "미디어 키를 보내지 못했습니다. 시스템 설정 > 개인정보 보호 및 보안 > 손쉬운 사용에서 ColaDeck이 켜져 있는지 확인하세요."
        case .volumeUp, .volumeDown:
            "음량을 바꾸지 못했습니다. 현재 출력 기기가 Mac의 음량 조절을 지원하는지 확인하세요."
        case .mute:
            "음소거를 바꾸지 못했습니다. 현재 출력 기기가 Mac의 음소거를 지원하는지 확인하세요."
        }
    }
}

extension LocalAction {
    /// Media keys and shortcuts are both sent as key events.
    static let eventPermissionHelp =
        "손쉬운 사용 권한이 필요합니다. 시스템 설정 > 개인정보 보호 및 보안 > 손쉬운 사용에서 ColaDeck을 켜세요. 목록에 없으면 + 버튼으로 추가하세요."

    var kind: LocalKind {
        switch self {
        case .app: .app
        case .file: .file
        case .folder: .folder
        case .url: .url
        case .media: .media
        case .shortcut: .shortcut
        }
    }

    /// What the action does, without its path, address or receiving app.
    var label: String {
        switch self {
        case .media(let media): media.title
        case .shortcut(let binding): "\(kind.title) \(binding.chord.label)"
        case .app, .file, .folder, .url: kind.title
        }
    }

    /// What the action opens. A shortcut opens nothing, so its receiving app does not count.
    var path: String? {
        switch self {
        case .app(let path), .file(let path), .folder(let path): path
        case .url, .media, .shortcut: nil
        }
    }

    /// Shown after a failed press. Never names the target.
    var failureNotice: String {
        switch self {
        case .app: "앱을 열지 못했습니다. 편집기에서 앱을 다시 선택하세요."
        case .file: "파일을 열지 못했습니다. 편집기에서 파일을 다시 선택하세요."
        case .folder: "Finder 폴더를 열지 못했습니다. 편집기에서 폴더를 다시 선택하세요."
        case .url: "웹 주소를 열지 못했습니다. 편집기에서 주소를 확인하세요."
        case .media(let media): media.failureNotice
        case .shortcut: "단축키를 보내지 못했습니다. 손쉬운 사용 권한과 받는 앱을 확인하세요."
        }
    }

    /// Checks the target off the main thread, where a slow volume cannot freeze the editor.
    func targetState(
        using check: @escaping @Sendable (LocalAction) -> LocalPath.State = { LocalPath.state(of: $0) }
    ) async -> LocalPath.State {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: check(self)) }
        }
    }

    fileprivate var suggestedTitle: String {
        let title = switch self {
        case .app(let path): ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        case .file(let path), .folder(let path): (path as NSString).lastPathComponent
        case .url: "웹 페이지"
        case .media(let media): media.title
        case .shortcut(let binding): binding.chord.label
        }
        return String(title.prefix(DeckSpec.maxTitleLength))
    }

    fileprivate var symbol: String {
        switch self {
        case .app: "app.fill"
        case .file: "doc.fill"
        case .folder: "folder.fill"
        case .url: "globe"
        case .media(let media): media.symbol
        case .shortcut: "keyboard.fill"
        }
    }
}

// MARK: - Draft

extension TileDraft {
    /// False while an address is unfinished, which blocks saving but keeps the input.
    var hasValidLocalActions: Bool {
        [action, longAction].allSatisfy {
            if case .local(let action)? = $0 { action.isValid } else { true }
        }
    }

    /// Assigns a local action, even an unfinished address. The saved key stays until a valid save.
    mutating func setLocal(_ new: LocalAction, longPress: Bool) {
        if !longPress, case .local(let old)? = action {
            // Replace a suggested name or icon, but not one the user chose.
            if title == old.suggestedTitle { title = "" }
            if symbol == old.symbol { symbol = TileDraft.blank.symbol }
        }
        bind(.local(new), longPress: longPress)
        suggest(title: new.suggestedTitle, symbol: new.symbol)
    }
}

// MARK: - Pick

/// A target picked for one key, waiting for its check.
struct LocalPick: Equatable {
    let id = UUID()
    let action: LocalAction
    let longPress: Bool
    fileprivate let page: UUID
    fileprivate let selection: Int
    fileprivate let previous: KeyAction?

    @MainActor
    init(_ action: LocalAction, longPress: Bool, in model: EditorModel) {
        self.action = action
        self.longPress = longPress
        page = model.page
        selection = model.selection
        previous = model.draft.shownAction(longPress: longPress)
    }
}

extension EditorModel {
    /// Assigns a usable target, unless the key or its action changed during the check.
    func assign(_ pick: LocalPick, state: LocalPath.State) {
        guard state == .usable, !readOnly, page == pick.page, selection == pick.selection, draft.kind != .back,
              pick.previous == draft.shownAction(longPress: pick.longPress),
              pick.previous != .local(pick.action) else { return }
        var updated = draft
        updated.setLocal(pick.action, longPress: pick.longPress)
        draft = updated
    }
}

// MARK: - Editor

/// Chooses the target of one local action for the tap or the long press of the selected key.
struct LocalActionEditor: View {
    @ObservedObject var model: EditorModel
    let kind: LocalKind
    let longPress: Bool
    @State private var failure: String?
    @State private var picked: LocalPick?
    /// The state of the current target. Nil while it is being checked.
    @State private var state: LocalPath.State?

    /// Nil while the key still has an action of another kind.
    private var current: LocalAction? {
        guard case .local(let action)? = model.draft.boundAction(longPress: longPress),
              action.kind == kind else { return nil }
        return action
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch kind {
            case .app, .file, .folder: targetButton
            case .url: addressField
            case .media: mediaPicker
            case .shortcut: ShortcutActionEditor(model: model, longPress: longPress)
            }
            if let failure { note(failure, .red) }
            if let state, let text = kind.notice(for: state) { note(text, .orange) }
            note("잠금 중에는 실행되지 않습니다.")
        }
        .task(id: current) {
            state = nil
            guard let current, current.path != nil else { return }
            let found = await current.targetState()
            if !Task.isCancelled { state = found }
        }
        .task(id: picked) {
            guard let picked else { return }
            let found = await picked.action.targetState()
            guard !Task.isCancelled else { return }
            failure = kind.notice(for: found)
            model.assign(picked, state: found)
            // Done, so showing this view again must not assign it again.
            self.picked = nil
        }
    }

    private func note(_ text: String, _ color: Color = .secondary) -> some View {
        Text(text).font(.caption).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }

    private func assign(_ action: LocalAction) {
        guard !model.readOnly, model.draft.kind != .back, action != current else { return }
        var draft = model.draft
        draft.setLocal(action, longPress: longPress)
        model.draft = draft
    }

    // MARK: Files

    private var targetButton: some View {
        let name = current?.path.map { ($0 as NSString).lastPathComponent }
        return Button(action: pick) {
            HStack {
                Text(name ?? prompt).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "ellipsis").foregroundStyle(.secondary)
            }
        }
        .help(current?.path ?? prompt)
        .accessibilityLabel(prompt)
        .accessibilityValue(name ?? "선택 안 함")
    }

    private var prompt: String {
        switch kind {
        case .app: "앱 선택…"
        case .file: "파일 선택…"
        default: "Finder 폴더 선택…"
        }
    }

    private func pick() {
        guard !model.readOnly else { return }
        let page = model.page, selection = model.selection
        let panel = NSOpenPanel()
        panel.canChooseFiles = kind != .folder
        panel.canChooseDirectories = kind == .folder
        panel.allowsMultipleSelection = false
        panel.prompt = "선택"
        if kind == .app {
            panel.allowedContentTypes = [.application]
            panel.directoryURL = URL(filePath: "/Applications", directoryHint: .isDirectory)
        }
        guard panel.runModal() == .OK, let url = panel.url,
              model.page == page, model.selection == selection else { return }
        guard let action = kind.action(for: url) else {
            picked = nil
            failure = kind == .file ? "이 항목은 쓸 수 없습니다. 앱은 ‘앱 열기’에서 선택하세요."
                : "이 항목은 쓸 수 없습니다. 다른 항목을 선택하세요."
            return
        }
        failure = nil
        picked = LocalPick(action, longPress: longPress, in: model)
    }

    // MARK: Address

    private var address: String {
        if case .url(let text)? = current { text } else { "" }
    }

    /// The draft holds exactly what was typed, so an unfinished address can never be saved as another one.
    @ViewBuilder private var addressField: some View {
        TextField("https://example.com", text: Binding(get: { address }, set: { edit($0) }))
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            .accessibilityLabel("웹 주소")
        if let current, !current.isValid {
            note("https://example.com처럼 전체 주소를 입력하세요. 고칠 때까지 저장할 수 없으며, 저장된 키는 바뀌지 않습니다.", .orange)
        }
    }

    private func edit(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // A field can report its unchanged text on focus. That must not replace another action.
        guard trimmed != address else { return }
        assign(.url(trimmed))
    }

    // MARK: Media

    private var media: MediaAction? {
        if case .media(let media)? = current { media } else { nil }
    }

    @ViewBuilder private var mediaPicker: some View {
        Picker("미디어", selection: Binding(get: { media }, set: { if let new = $0 { assign(.media(new)) } })) {
            if media == nil { Text("동작 선택").tag(nil as MediaAction?) }
            ForEach(MediaAction.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
        }
        if let media { note(media.help) }
    }
}

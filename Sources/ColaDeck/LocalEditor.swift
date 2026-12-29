import AppKit
import DeckCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Names

enum LocalKind: CaseIterable, Hashable, Sendable {
    case app, quit, file, folder, url, media, shortcut

    var title: String {
        switch self {
        case .app: "앱 열기"
        case .quit: "앱 종료"
        case .file: "파일 열기"
        case .folder: "Finder 폴더 열기"
        case .url: "웹 주소 열기"
        case .media: "미디어 제어"
        case .shortcut: "단축키"
        }
    }

    /// A panel or drop supplies only a path. An app pick must still capture its identity.
    func action(for url: URL) -> LocalAction? {
        guard url.isFileURL, (url.host ?? "").isEmpty else { return nil }
        let isApp = url.pathExtension.lowercased() == "app"
        let action: LocalAction
        switch self {
        case .app, .quit:
            guard isApp else { return nil }
            action = .app(url.path)
        case .file where !isApp: action = .file(url.path)
        case .folder where !isApp: action = .folder(url.path)
        default: return nil
        }
        return action.isValid ? action : nil
    }

    static let quitHelp = "실행 중인 앱에 정상 종료를 한 번 요청합니다. 앱에서 저장 여부를 묻거나 종료를 거부할 수 있습니다."
    static let unconfirmed = "앱이 바뀌었거나 확인할 수 없어 적용하지 않았습니다. 직접 다시 선택하세요."

    var wrongItem: String {
        self == .file ? "이 항목은 쓸 수 없습니다. 앱은 ‘앱 열기’에서 선택하세요."
            : "이 항목은 쓸 수 없습니다. 다른 항목을 선택하세요."
    }

    @MainActor
    func pickURL(context: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = self != .folder
        panel.canChooseDirectories = self == .folder
        panel.allowsMultipleSelection = false
        panel.prompt = "선택"
        if self == .app || self == .quit {
            panel.message = "\(context) · \(title)\nSafari에서 Dock에 추가한 웹 앱은 홈 폴더의 응용 프로그램에서 선택하세요."
            panel.allowedContentTypes = [.application]
            panel.directoryURL = URL(filePath: "/Applications", directoryHint: .isDirectory)
        }
        return panel.runModal() == .OK ? panel.url : nil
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
        case .app, .openApp: .app
        case .quit: .quit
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
        case .app, .openApp, .quit, .file, .folder, .url: kind.title
        }
    }

    /// The local target. A shortcut's receiving app is checked separately.
    var path: String? {
        switch self {
        case .app(let path), .file(let path), .folder(let path): path
        case .openApp(let target), .quit(let target): target.path
        case .url, .media, .shortcut: nil
        }
    }

    /// Shown after a failed press. Never names the target.
    var failureNotice: String {
        switch self {
        case .app, .openApp: "앱을 열지 못했습니다. 편집기에서 앱을 다시 선택하세요."
        case .quit: "앱 종료를 확인하지 못했습니다. 실행 중인 앱과 저장 대화상자를 확인하세요."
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
        await localLookup { check(self) }
    }

    /// Suggested for a blank key. Names a file or app, but never a web address.
    var face: FaceSuggestion { FaceSuggestion(title: suggestedTitle, symbol: symbol) }

    private var suggestedTitle: String {
        switch self {
        case .app(let path): MultiStepOrigin.appName(path)
        case .openApp(let app): MultiStepOrigin.appName(app.path)
        case .quit(let app): "\(MultiStepOrigin.appName(app.path)) 종료"
        case .file(let path), .folder(let path): (path as NSString).lastPathComponent
        case .url: "웹 페이지"
        case .media(let media): media.title
        case .shortcut(let binding): binding.chord.label
        }
    }

    private var symbol: String {
        switch self {
        case .app, .openApp: "app.fill"
        case .quit: "xmark.app.fill"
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
        var old: FaceSuggestion?
        if !new.suggestsAppIcon, case .local(let current)? = boundAction(longPress: longPress) { old = current.face }
        suggest(new.face, for: .local(new), replacing: old, longPress: longPress)
        bind(.local(new), longPress: longPress)
    }
}

// MARK: - Pick

/// A slow or unavailable volume must not block the editor or the cooperative executor.
func localLookup<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
    }
}

extension LocalAction {
    var suggestsAppIcon: Bool { kind == .app || kind == .quit }

    var selectedApp: AppTarget? {
        switch self {
        case .openApp(let target), .quit(let target): target
        default: nil
        }
    }
}

/// A suggestion is never a change to the key. Only the confirmation button starts a new pick.
struct LocalTargetReview: Sendable {
    let action: LocalAction
    let notice: String?
    let candidates: [AppTarget]
    let replacement: LocalAction?

    init(_ action: LocalAction, state: LocalPath.State, candidates: [AppTarget]) {
        self.action = action
        guard state == .missing, let original = action.selectedApp else {
            self.candidates = []
            replacement = nil
            if state == .missing, case .app = action {
                notice = "저장된 경로에 앱이 없습니다. 이전 설정에는 앱 식별자가 없어 후보를 찾을 수 없습니다. 앱을 직접 선택하세요."
            } else if state == .unsupported, action.selectedApp != nil {
                notice = "앱이 바뀌었거나 확인할 수 없습니다. 앱을 다시 선택하세요."
            } else {
                notice = action.kind.notice(for: state)
            }
            return
        }
        self.candidates = candidates
        guard candidates.count == 1, let candidate = candidates.first else {
            replacement = nil
            notice = candidates.isEmpty
                ? "기존 위치에서 앱을 찾지 못했고 일치하는 후보도 없습니다. 직접 선택하세요."
                : "같은 식별자의 앱이 여러 개입니다. 경로를 확인하고 직접 선택하세요."
            return
        }
        guard candidate.isValid, candidate.path != original.path, candidate.bundleID == original.bundleID,
              candidate.identity == original.identity, candidate.isWebApp == original.isWebApp else {
            replacement = nil
            notice = "후보가 기존 앱과 일치하지 않습니다. 대상 앱을 직접 확인하고 선택하세요."
            return
        }
        notice = "기존 위치에 앱이 없습니다. 아래 경로와 식별자를 확인한 뒤 다시 연결하세요."
        replacement = action.kind == .quit ? .quit(candidate) : .openApp(candidate)
    }

    static func load(_ action: LocalAction,
                     check: @escaping @Sendable (LocalAction) -> LocalPath.State = LocalPath.state,
                     find: @escaping @Sendable (String) -> [AppTarget] = AppTarget.candidates) async -> Self {
        await localLookup {
            let state = check(action)
            let candidates = state == .missing ? action.selectedApp.map { find($0.bundleID) } : nil
            return Self(action, state: state, candidates: candidates ?? [])
        }
    }
}

extension LocalKind {
    /// Keys and steps resolve panel/drop paths identically. A confirmed suggestion must
    /// still be the unique replacement for the old target. Recheck disk state before use.
    func resolve(_ choice: LocalAction, replacing previous: LocalAction?,
                 inspect: @escaping @Sendable (String) -> AppTarget? = AppTarget.inspect,
                 review: @escaping @Sendable (LocalAction) async -> LocalTargetReview = { await .load($0) }
    ) async -> LocalAction? {
        guard choice.isValid else { return nil }
        switch choice {
        case .app(let path):
            guard self == .app || self == .quit,
                  let target = await localLookup({ inspect(path) }), target.isValid, target.path == path else { return nil }
            return self == .quit ? .quit(target) : .openApp(target)
        case .openApp, .quit:
            guard let previous, previous.kind == self, await review(previous).replacement == choice else { return nil }
        case .file, .folder: break
        default: return nil
        }
        return choice.kind == self ? choice : nil
    }
}

/// A target picked for one key, waiting for its check.
struct LocalPick: Equatable, Sendable {
    let id = UUID()
    private(set) var action: LocalAction
    let longPress: Bool
    fileprivate let scope: TargetPickScope
    fileprivate let previous: KeyAction?

    @MainActor
    init(_ action: LocalAction, longPress: Bool, in model: EditorModel) {
        self.action = action
        self.longPress = longPress
        scope = model.pickScope
        previous = model.draft.shownAction(longPress: longPress)
    }

    func resolved(for kind: LocalKind,
                  inspect: @escaping @Sendable (String) -> AppTarget? = AppTarget.inspect,
                  review: @escaping @Sendable (LocalAction) async -> LocalTargetReview = { await .load($0) }
    ) async -> LocalPick? {
        let old: LocalAction? = if case .local(let old)? = previous { old } else { nil }
        guard let resolved = await kind.resolve(action, replacing: old, inspect: inspect, review: review) else { return nil }
        var result = self
        result.action = resolved
        return result
    }
}

extension EditorModel {
    /// Assigns a usable target, unless the key or its action changed during the check.
    func assign(_ pick: LocalPick, state: LocalPath.State) {
        if case .app = pick.action { return } // A path alone cannot authorize a new single-key action.
        guard state == .usable, !readOnly, pickScope == pick.scope,
              draft.kind != .back, pick.action.isValid,
              pick.previous == draft.shownAction(longPress: pick.longPress),
              pick.previous != .local(pick.action) else { return }
        var updated = draft
        updated.setLocal(pick.action, longPress: pick.longPress)
        draft = updated
    }
}

// MARK: - Editor

/// A proposal is displayed with its exact identity and never applied without confirmation.
struct LocalTargetReviewNote: View {
    let review: LocalTargetReview
    let label: String
    let hint: String
    let confirm: (LocalAction) -> Void

    var body: some View {
        if let text = review.notice {
            Text(text).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            ForEach(review.candidates, id: \.self) { app in
                Text("\(app.path)\n\(app.bundleID)").font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let replacement = review.replacement {
                Button("이 앱으로 다시 연결") { confirm(replacement) }
                    .accessibilityLabel(label)
                    .accessibilityHint(hint)
            }
        }
    }
}

/// Chooses the target of one local action for the tap or the long press of the selected key.
struct LocalActionEditor: View {
    @ObservedObject var model: EditorModel
    let kind: LocalKind
    let longPress: Bool
    @Binding var modeSwitch: InputModeSwitch
    @State private var failure: String?
    @State private var review: LocalTargetReview?

    private var picked: LocalPick? {
        get { modeSwitch.localPicks[longPress] }
        nonmutating set { modeSwitch.localPicks[longPress] = newValue }
    }

    /// Nil while the key still has an action of another kind.
    private var current: LocalAction? {
        guard case .local(let action)? = model.draft.boundAction(longPress: longPress),
              action.kind == kind else { return nil }
        return action
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch kind {
            case .app, .quit:
                targetButton
                if kind == .quit {
                    note(LocalKind.quitHelp)
                }
                if let app = current?.selectedApp {
                    note("\(app.path)\n\(app.bundleID)")
                }
            case .file, .folder: targetButton
            case .url: addressField
            case .media: mediaPicker
            case .shortcut: ShortcutActionEditor(model: model, longPress: longPress)
            }
            if picked != nil { note("대상을 확인하고 있습니다. 확인이 끝나야 저장할 수 있습니다.") }
            if let failure { note(failure, .red) }
            if let review, current == review.action {
                LocalTargetReviewNote(review: review, label: "\(gesture) \(kind.title) 대상 다시 연결",
                                      hint: "표시된 앱을 확인하고 초안에 적용합니다. 저장해야 키가 바뀝니다.") { replacement in
                    guard picked == nil, current == review.action, !model.readOnly else { return }
                    failure = nil
                    picked = LocalPick(replacement, longPress: longPress, in: model)
                }
                .disabled(picked != nil || model.readOnly)
            }
            note("잠금 중에는 실행되지 않습니다.")
        }
        .task(id: current) {
            review = nil
            guard let current, current.path != nil else { return }
            let found = await LocalTargetReview.load(current)
            if !Task.isCancelled { review = found }
        }
        .task(id: picked) {
            guard let picked else { return }
            guard picked.scope == model.pickScope else { self.picked = nil; return }
            let resolved = await picked.resolved(for: kind)
            guard !Task.isCancelled, self.picked == picked else { return }
            if let resolved {
                let found = await resolved.action.targetState()
                guard !Task.isCancelled, self.picked == picked else { return }
                failure = kind.notice(for: found)
                model.assign(resolved, state: found)
            } else {
                failure = LocalKind.unconfirmed
                review = nil
            }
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

    private struct TargetScope: Equatable {
        let key: TargetPickScope
        let longPress: Bool
        let previous: KeyAction?
        let input: InputModeSwitch
    }

    private var targetScope: TargetScope {
        TargetScope(key: model.pickScope, longPress: longPress,
                    previous: model.draft.shownAction(longPress: longPress), input: modeSwitch)
    }

    private var targetButton: some View {
        let origin = targetScope
        let name = current?.path.map { ($0 as NSString).lastPathComponent }
        return Button(action: pick) {
            HStack {
                Text(name ?? prompt).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "ellipsis").foregroundStyle(.secondary)
            }
        }
        .help((current?.path ?? prompt) + "\nFinder에서 항목 하나를 여기에 놓아도 됩니다.")
        .disabled(picked != nil)
        .accessibilityLabel("\(gesture) \(prompt)")
        .accessibilityValue(current?.path ?? "선택 안 함")
        .finderDrop(kind: kind, enabled: picked == nil && !model.readOnly, scope: origin) { url in
            choose(url, from: origin)
        }
    }

    private var gesture: String { longPress ? "길게 누르기" : "짧게 누르기" }

    private var prompt: String {
        switch kind {
        case .app: "열 앱 선택…"
        case .quit: "종료할 앱 선택…"
        case .file: "파일 선택…"
        default: "Finder 폴더 선택…"
        }
    }

    private func pick() {
        guard !model.readOnly else { return }
        let origin = targetScope
        guard let url = kind.pickURL(context: gesture) else { return }
        choose(url, from: origin)
    }

    private func choose(_ url: URL, from origin: TargetScope) {
        guard !model.readOnly, picked == nil, targetScope == origin else { return }
        guard let action = kind.action(for: url) else {
            failure = kind.wrongItem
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
        let scope = model.modeScope
        TextField("https://example.com", text: Binding(get: { address }, set: {
            if model.modeScope == scope { edit($0) }
        }))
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

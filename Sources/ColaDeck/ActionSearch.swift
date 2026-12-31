import DeckCore
import SwiftUI

// MARK: - Catalog

/// Something the search can pick. Services that need a target are only opened by it.
enum ActionChoice: Hashable, Sendable {
    case service(ActionService)
    case discord(DiscordAction)
    case obs(OBSAction)
    case media(MediaAction)
}

struct ActionSearchItem: Identifiable, Sendable {
    let id: ActionChoice
    /// Tells apart rows with similar titles, such as the folders of Finder and ColaDeck.
    let service: String
    let title: String
    /// Never searched, because it may mention other actions.
    let detail: String
    let symbol: String
    let aliases: [String]

    /// VoiceOver describes the same choice whether it was highlighted by typing or by an arrow key.
    func announcement(current: ActionChoice?, blockedReason: String?) -> String {
        let reason = blockedReason.map { ", 선택할 수 없음. \($0)" } ?? ""
        return "\(service), \(title)\(id == current ? ", 현재 동작" : "")\(reason)"
    }

    /// The rest of the row. Being selected in the list does not tell which action the key has now.
    func spokenDetail(isCurrent: Bool, blockedReason: String?) -> String {
        (isCurrent ? "현재 동작. " : "") + (blockedReason.map { "선택할 수 없음. \($0)" } ?? detail)
    }

    /// Every word has to appear somewhere in the service, the title or an alias.
    func matches(_ query: String) -> Bool {
        let fields = ([service, title] + aliases).map(Self.searchable)
        return query.split(whereSeparator: \.isWhitespace).map { Self.searchable(String($0)) }.allSatisfy { word in
            word.isEmpty || fields.contains { $0.contains(word) }
        }
    }

    /// NFC keeps decomposed Hangul input comparable. Spacing in Korean names varies, so it is ignored.
    private static func searchable(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.lowercased().filter { !$0.isWhitespace && $0 != "·" && $0 != "-" }
    }
}

/// Built in and fixed. Knows no devices, accounts or connections.
extension ActionSearchItem {
    static let all: [ActionSearchItem] = basics + home + discord + obs + deck + mac + media + usage

    /// The default action exists only for a long press.
    static func search(_ query: String, longPress: Bool) -> [ActionSearchItem] {
        all.filter { (longPress || $0.id != .service(.standard)) && $0.matches(query) }
    }

    private static let basics = [
        ActionSearchItem(id: .service(.standard), service: "기본", title: "기본 동작", detail: "키에 정해진 길게 누르기 동작",
                         symbol: "arrow.uturn.backward", aliases: ["기본값", "default"]),
        ActionSearchItem(id: .service(.unassigned), service: "기본", title: "없음", detail: "이 누르기에 할당한 동작 해제",
                         symbol: "minus.circle", aliases: ["해제", "제거", "비우기", "none"])
    ]

    private static let home = [
        ActionSearchItem(id: .service(.ha), service: "Home Assistant", title: "Home Assistant 기기",
                         detail: "이어서 기기 선택", symbol: "house.fill",
                         aliases: ["HA", "홈 어시스턴트", "스마트홈", "조명", "전등", "에어컨", "난방", "팬", "선풍기",
                                   "스위치", "콘센트", "light", "climate", "switch", "fan"])
    ]

    private static let discord = DiscordAction.allCases.map { action in
        let (detail, aliases): (String, [String]) = switch action {
        case .mute: ("누를 때마다 마이크 음소거 전환", ["디스코드", "마이크", "뮤트", "mute", "mic"])
        case .deafen: ("누를 때마다 듣기 차단 전환", ["디스코드", "헤드셋", "헤드폰", "deafen"])
        case .talk: ("누르는 동안만 마이크 켜기",
                     ["디스코드", "마이크", "PTT", "push to talk", "푸시 투 토크", "눌러서 말하기", "mic"])
        case .silence: ("누르는 동안만 마이크 끄기",
                        ["디스코드", "마이크", "PTM", "push to mute", "푸시 투 뮤트", "눌러서 음소거", "뮤트", "mic"])
        }
        return ActionSearchItem(id: .discord(action), service: "Discord", title: action.title, detail: detail,
                                symbol: action.symbol, aliases: aliases)
    }

    private static let obs = OBSAction.choices.map { action in
        let aliases = switch action {
        case .launch: ["옵스", "방송", "켜기", "launch"]
        case .buffer: ["옵스", "리플레이 버퍼", "다시보기", "replay", "buffer"]
        case .record: ["옵스", "레코딩", "record", "recording"]
        }
        return ActionSearchItem(id: .obs(action), service: "OBS", title: action.singleTitle, detail: action.singleHelp,
                                symbol: action.symbol, aliases: aliases)
    }

    private static let deck = [
        ActionSearchItem(id: .service(.folder), service: "ColaDeck", title: "ColaDeck 폴더 열기",
                         detail: "Stream Deck에서 키 폴더로 이동 · 이어서 폴더 선택", symbol: "folder.fill",
                         aliases: ["콜라덱", "키 폴더", "folder"]),
        ActionSearchItem(id: .service(.previousPage), service: "ColaDeck", title: "이전 페이지",
                         detail: "Stream Deck의 앞 페이지로 이동", symbol: "chevron.left",
                         aliases: ["콜라덱", "페이지 이동", "previous page"]),
        ActionSearchItem(id: .service(.nextPage), service: "ColaDeck", title: "다음 페이지",
                         detail: "Stream Deck의 뒤 페이지로 이동", symbol: "chevron.right",
                         aliases: ["콜라덱", "페이지 이동", "next page"]),
        ActionSearchItem(id: .service(.multi), service: "ColaDeck", title: "다중 동작",
                         detail: "여러 단계를 차례로 실행 · 이어서 다중 동작 선택", symbol: "list.number",
                         aliases: ["콜라덱", "멀티 액션", "매크로", "여러 동작", "multi action", "macro"])
    ]

    /// Media keys are listed one by one instead.
    private static let mac = LocalKind.allCases.filter { $0 != .media }.map { kind in
        let (detail, symbol, aliases): (String, String, [String]) = switch kind {
        case .app: ("이어서 앱 선택", "app.fill",
                    ["프로그램", "애플리케이션", "앱 실행", "app", "application", "Safari", "사파리", "Dock", "웹 앱", "open"])
        case .quit: ("실행 중인 앱에 정상 종료 요청 · 이어서 앱 선택", "xmark.app.fill",
                     ["프로그램", "애플리케이션", "앱 닫기", "앱 끄기", "app", "application", "quit", "close"])
        case .file: ("이어서 파일 선택", "doc.fill", ["문서", "file", "document"])
        case .folder: ("Mac의 폴더를 Finder에서 열기 · 이어서 폴더 선택", "folder", ["파인더", "맥 폴더", "folder"])
        case .url: ("이어서 주소 입력", "globe", ["URL", "링크", "웹사이트", "인터넷", "브라우저", "link", "website"])
        case .shortcut: ("이어서 키 입력", "keyboard.fill", ["키보드", "핫키", "shortcut", "hotkey", "keyboard"])
        case .media: ("", "", [])
        }
        return ActionSearchItem(id: .service(.local(kind)), service: "이 Mac", title: kind.title, detail: detail,
                                symbol: symbol, aliases: aliases)
    }

    private static let media = MediaAction.allCases.map { action in
        let (detail, aliases): (String, [String]) = switch action {
        case .playPause: ("미디어 재생 키", ["음악", "멈춤", "play", "pause"])
        case .previous: ("미디어 이전 키", ["음악", "이전 트랙", "previous track"])
        case .next: ("미디어 다음 키", ["음악", "다음 트랙", "next track"])
        case .volumeUp: ("Mac 출력 음량", ["볼륨 올리기", "소리 크게", "volume up"])
        case .volumeDown: ("Mac 출력 음량", ["볼륨 내리기", "소리 작게", "volume down"])
        case .mute: ("Mac에서 나는 소리만 끄기 · 마이크는 그대로", ["소리 끄기", "뮤트", "스피커", "mute"])
        }
        return ActionSearchItem(id: .media(action), service: "이 Mac · 미디어", title: action.title, detail: detail,
                                symbol: action.symbol, aliases: aliases)
    }

    private static let usage = [
        ActionSearchItem(id: .service(.quota), service: "AI 사용량", title: QuotaTarget.actionTitle,
                         detail: "이어서 계정 확인", symbol: QuotaTarget.symbol,
                         aliases: ["Claude", "클로드", "Codex", "코덱스", "한도", "quota", "usage", "refresh"])
    ]
}

// MARK: - Results

/// The rows of the search and the one that Return picks. Blocked rows stay, so that their reason can be read.
struct ActionSearchResults {
    let longPress: Bool
    private(set) var items: [ActionSearchItem]
    var highlight: ActionChoice?
    private var applied = ""

    init(longPress: Bool) {
        self.longPress = longPress
        items = ActionSearchItem.search("", longPress: longPress)
    }

    /// Highlights the first row that can be picked. Without a query, Return picks nothing by accident.
    mutating func search(_ query: String, isBlocked: (ActionChoice) -> Bool) {
        applied = query
        items = ActionSearchItem.search(query, longPress: longPress)
        let isBlank = query.allSatisfy(\.isWhitespace)
        highlight = isBlank ? nil : (items.first { !isBlocked($0.id) } ?? items.first)?.id
    }

    /// Returns the row that is highlighted now, or nil if there is none.
    mutating func move(_ delta: Int) -> ActionSearchItem? {
        guard !items.isEmpty else { return nil }
        let index = items.firstIndex { $0.id == highlight }
        let item = items[index.map { min(max($0 + delta, 0), items.count - 1) } ?? 0]
        highlight = item.id
        return item
    }

    /// Whether the rows belong to this text. Return can arrive before the search for the last letter.
    func isCurrent(for query: String) -> Bool { applied == query }
}

// MARK: - Edits

extension EditorModel {
    /// What the gesture of the draft does now, whether or not another service is being opened.
    func currentChoice(longPress: Bool) -> ActionChoice? {
        let current = draft
        guard current.kind != .back else { return nil }
        switch current.shownAction(longPress: longPress) {
        case .discord(let binding)?: return .discord(binding.action)
        case .obs(let action)?: return .obs(action)
        case .local(.media(let action))?: return .media(action)
        case let action?: return .service(action.service)
        case nil:
            // A new folder key has no folder before it is saved.
            if current.kind == .folder && !longPress { return .service(.folder) }
            return .service(longPress && usesDefaultLong ? .standard : .unassigned)
        }
    }

    /// Why the action cannot be picked for this gesture, or nil if it can.
    func blockedReason(for choice: ActionChoice, longPress: Bool, mode: KeyInputMode) -> String? {
        if readOnly { return "지금은 편집할 수 없습니다." }
        if draft.kind == .back { return "뒤로 키는 동작을 바꿀 수 없습니다." }
        if longPress && (mode == .hold || draft.isHoldKey) {
            return "짧게 누르기 동작이나 ‘없음’을 먼저 고르세요."
        }
        let fits = if case .discord(let action) = choice { mode.allows(action) } else { mode == .press }
        guard fits else {
            let needed: KeyInputMode = mode == .press ? .hold : .press
            return "입력 방식이 ‘\(needed.title)’일 때만 고를 수 있습니다."
        }
        if choice == .service(.standard), !longPress || !offersDefaultLong { return "이 키에는 기본 동작이 없습니다." }
        return nil
    }

    /// Assigns the action, or opens its service if a target is needed. Never changes the input mode,
    /// and never leaves a service open that the gesture already uses. False if nothing may be picked.
    func chooseAction(_ choice: ActionChoice, longPress: Bool, mode: KeyInputMode,
                      with modeSwitch: inout InputModeSwitch) -> Bool {
        guard modeSwitch.mode(for: draft) == mode,
              blockedReason(for: choice, longPress: longPress, mode: mode) == nil else { return false }
        defer { setIncomplete(modeSwitch.isUnfinished(for: draft)) }
        var updated = draft
        let isChanged: Bool
        switch choice {
        case .service(let service):
            open(service, longPress: longPress, with: &modeSwitch)
            return true
        case .discord(let action):
            isChanged = updated.chooseDiscord(action, mode: mode, longPress: longPress)
        case .obs(let action):
            isChanged = updated.chooseOBS(action, longPress: longPress)
        case .media(let action):
            isChanged = updated.boundAction(longPress: longPress) != .local(.media(action))
            if isChanged { updated.setLocal(.media(action), longPress: longPress) }
        }
        modeSwitch.open(nil, longPress: longPress)
        if isChanged { draft = updated }
        return true
    }

    private func open(_ service: ActionService, longPress: Bool, with modeSwitch: inout InputModeSwitch) {
        if showsEditor(of: service, longPress: longPress) {
            modeSwitch.open(nil, longPress: longPress)
        } else if service == .quota {
            openQuota(longPress: longPress, with: &modeSwitch)
        } else {
            chooseService(service, longPress: longPress, with: &modeSwitch)
        }
    }

    /// Whether the inspector shows this service anyway. Opening it would wait for a target that is
    /// already there, or that the key does not need.
    private func showsEditor(of service: ActionService, longPress: Bool) -> Bool {
        let current = draft
        if let action = current.shownAction(longPress: longPress) { return action.service == service }
        return !longPress && current.kind == .folder && service == .folder
    }

    private var usesDefaultLong: Bool {
        offersDefaultLong && draft.longAction == nil && !draft.suppressDefaultLong
    }
}

// MARK: - Summary

extension EditorModel {
    /// What the gesture does and to what, read from the action and never from the title of the key.
    func gestureSummary(longPress: Bool) -> String {
        let current = draft
        if current.kind == .back { return longPress ? "없음" : "상위 폴더로 이동" }
        if longPress && current.isHoldKey { return "사용 안 함 · 누르는 동안 작동하는 키" }
        if let action = current.shownAction(longPress: longPress) { return targetSummary(action) }
        if !longPress { return current.kind == .folder ? "ColaDeck 새 폴더 열기 · 저장할 때 만듦" : "없음" }
        guard usesDefaultLong else { return offersDefaultLong ? "없음 · 기본 동작 끔" : "없음" }
        switch current.obs {
        case .record?: return "기본 동작 · OBS 녹화 종료"
        case .buffer?: return "기본 동작 · OBS 리플레이 버퍼 종료"
        default: return "기본 동작 · 에어컨 프리셋 폴더 열기"
        }
    }

    private func targetSummary(_ action: KeyAction) -> String {
        switch action {
        case .ha(let binding):
            guard binding.canTogglePower else { return "Home Assistant · 상태만 표시 (\(binding.entityID))" }
            return "Home Assistant · \(MultiCommand.deviceKind(binding.entityID)) \(binding.power.title) (\(binding.entityID))"
        case .discord(let binding):
            return "Discord · \(binding.action.title)"
        case .obs(let action):
            return action == .launch ? action.title : "OBS · \(action.singleTitle)"
        case .folder(let id):
            guard let name = layout.folderName(id) else { return "ColaDeck 폴더 · 찾을 수 없음" }
            return "ColaDeck 폴더 ‘\(name)’ 열기\(layout.climateSource(id) == nil ? "" : " · 에어컨 프리셋")"
        case .multi(let id):
            return layout.multi(id).map { "다중 동작 ‘\($0.name)’" } ?? "다중 동작 · 찾을 수 없음"
        case .local(let action):
            return MultiCommand.title(action, wait: false)
        case .preset, .previousPage, .nextPage, .quota:
            return summary(of: action)
        }
    }
}

// MARK: - Inspector

/// Shows what one gesture of the selected key does, and searches for another action.
@MainActor
struct ActionSearch: View {
    /// The open sheet ends when another key may have taken the slot.
    private struct Scope: Hashable {
        let page: UUID, selection: Int, revision: Int
    }

    @ObservedObject private var model: EditorModel
    @Binding private var modeSwitch: InputModeSwitch
    private let longPress: Bool
    private let mode: KeyInputMode
    @State private var isSearching = false

    init(model: EditorModel, modeSwitch: Binding<InputModeSwitch>, longPress: Bool, mode: KeyInputMode) {
        self.model = model
        _modeSwitch = modeSwitch
        self.longPress = longPress
        self.mode = mode
    }

    private var scope: Scope { Scope(page: model.page, selection: model.selection, revision: model.slotRevision) }

    private var gesture: String {
        if mode == .hold { return "누르는 동안" }
        return longPress ? "길게 누르기" : "짧게 누르기"
    }

    var body: some View {
        let summary = model.gestureSummary(longPress: longPress)
        VStack(alignment: .leading, spacing: 7) {
            Text(verbatim: summary)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("\(gesture) 현재 동작")
                .accessibilityValue(summary)
            Button { isSearching = true } label: {
                Label("동작 검색…", systemImage: "magnifyingglass")
            }
            .controlSize(.small)
            .disabled(model.readOnly || model.draft.kind == .back)
            .accessibilityLabel("\(gesture) 동작 검색")
        }
        .onChange(of: scope) { isSearching = false }
        .sheet(isPresented: $isSearching) { sheet(scope) }
    }

    private func sheet(_ scope: Scope) -> some View {
        ActionSearchSheet(
            title: "\(gesture) 동작 검색",
            longPress: longPress,
            current: model.currentChoice(longPress: longPress),
            blockedReason: { model.blockedReason(for: $0, longPress: longPress, mode: mode) },
            onPick: { choice in
                guard scope == self.scope else { return false }
                var next = modeSwitch
                guard model.chooseAction(choice, longPress: longPress, mode: mode, with: &next) else { return false }
                if next != modeSwitch { modeSwitch = next }
                isSearching = false
                return true
            },
            onClose: { isSearching = false }
        )
    }
}

// MARK: - Sheet

@MainActor
private struct ActionSearchSheet: View {
    private let title: String
    private let current: ActionChoice?
    private let blockedReason: (ActionChoice) -> String?
    private let onPick: (ActionChoice) -> Bool
    private let onClose: () -> Void
    @State private var query = ""
    @State private var results: ActionSearchResults
    @State private var failed = false
    @FocusState private var searching: Bool

    init(title: String, longPress: Bool, current: ActionChoice?, blockedReason: @escaping (ActionChoice) -> String?,
         onPick: @escaping (ActionChoice) -> Bool, onClose: @escaping () -> Void) {
        self.title = title
        self.current = current
        self.blockedReason = blockedReason
        self.onPick = onPick
        self.onClose = onClose
        _results = State(initialValue: ActionSearchResults(longPress: longPress))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("취소", role: .cancel, action: onClose).keyboardShortcut(.cancelAction)
            }
            TextField("서비스, 동작 검색 (예: OBS, 음소거, PTT)", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searching)
                .accessibilityLabel("동작 검색")
                .onSubmit(submit)
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
            list.frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .padding(16)
        .frame(width: 440, height: 460)
        .onAppear { searching = true }
        .onChange(of: query) { refresh() }
    }

    @ViewBuilder private var list: some View {
        if results.items.isEmpty {
            ContentUnavailableView("맞는 동작 없음", systemImage: "magnifyingglass",
                                   description: Text("다른 이름으로 검색하세요."))
        } else {
            ScrollViewReader { proxy in
                List(results.items, selection: $results.highlight) { row($0) }
                    // A held Return must not pick twice.
                    .onKeyPress(keys: [.return], phases: .down) { _ in submit(); return .handled }
                    .onChange(of: results.highlight) { _, id in
                        failed = false
                        if let id { proxy.scrollTo(id) }
                    }
            }
        }
    }

    private func row(_ item: ActionSearchItem) -> some View {
        let reason = blockedReason(item.id)
        let isCurrent = item.id == current
        return Button { choose(item.id) } label: {
            HStack(spacing: 10) {
                Image(systemName: item.symbol).frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: item.title)
                        Text(verbatim: item.service).font(.caption).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    Text(verbatim: reason ?? item.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if isCurrent { Image(systemName: "checkmark") }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(reason != nil)
        .accessibilityLabel("\(item.service), \(item.title)")
        .accessibilityValue(item.spokenDetail(isCurrent: isCurrent, blockedReason: reason))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    @ViewBuilder private var footer: some View {
        let reason = failed ? Self.failure : results.highlight.flatMap(blockedReason)
        Text(verbatim: reason ?? "\(results.items.count)개 · ↑↓ 이동 · Return 선택 · Esc 취소")
            .font(.caption)
            .foregroundStyle(reason == nil ? Color.secondary : Color.orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func refresh() {
        failed = false
        results.search(query) { blockedReason($0) != nil }
        if let item = results.items.first(where: { $0.id == results.highlight }) {
            announce(item.announcement(current: current, blockedReason: blockedReason(item.id)))
        } else if results.items.isEmpty {
            announce("맞는 동작 없음")
        }
    }

    /// If typing outran the search, the first Return only shows the new results.
    private func submit() {
        guard results.isCurrent(for: query) else { refresh(); return }
        if let highlight = results.highlight { choose(highlight) }
    }

    private func choose(_ choice: ActionChoice) {
        if let reason = blockedReason(choice) { return announce(reason) }
        let isPicked = onPick(choice)
        failed = !isPicked
        if !isPicked { announce(Self.failure) }
    }

    private static let failure = "키가 바뀌어 적용하지 않았습니다. 닫고 다시 여세요."

    /// The focus stays in the search field, so VoiceOver would not read the highlighted row by itself.
    private func move(_ delta: Int) -> KeyPress.Result {
        guard let item = results.move(delta) else { return .ignored }
        announce(item.announcement(current: current, blockedReason: blockedReason(item.id)))
        return .handled
    }

    private func announce(_ text: String) {
        AccessibilityNotification.Announcement(text).post()
    }
}

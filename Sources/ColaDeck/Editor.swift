import AppKit
import SwiftUI
import DeckCore

// MARK: - Style

extension Profile {
    var displayName: String {
        switch self {
        case .normal: return "일반"
        case .locked: return "잠금"
        }
    }
}

private enum Palette {
    static let window = Color(red: 0.115, green: 0.120, blue: 0.130)
    static let sidebar = Color(red: 0.145, green: 0.150, blue: 0.162)
    static let panelTop = Color(red: 0.105, green: 0.110, blue: 0.120)
    static let panelBottom = Color(red: 0.060, green: 0.063, blue: 0.070)
    static let keyTop = Color(red: 0.215, green: 0.222, blue: 0.240)
    static let keyBottom = Color(red: 0.145, green: 0.150, blue: 0.165)
    static let well = Color(red: 0.080, green: 0.084, blue: 0.092)
    static let hairline = Color.white.opacity(0.09)

    static let accents: [Color] = [
        Color(red: 0.36, green: 0.70, blue: 1.00),
        Color(red: 0.36, green: 0.90, blue: 0.60),
        Color(red: 1.00, green: 0.82, blue: 0.32),
        Color(red: 1.00, green: 0.58, blue: 0.30),
        Color(red: 1.00, green: 0.42, blue: 0.52),
        Color(red: 0.76, green: 0.58, blue: 1.00)
    ]

    static let accentNames: [String] = ["파랑", "초록", "노랑", "주황", "빨강", "보라"]

    static func accent(_ index: Int) -> Color {
        accents.indices.contains(index) ? accents[index] : accents[0]
    }
}

private struct IconChoice: Identifiable {
    let symbol: String
    let name: String
    var id: String { symbol }

    init(_ symbol: String, _ name: String) {
        self.symbol = symbol
        self.name = name
    }

    /// Leaves only the captions on a static key.
    static let noIcon = IconChoice("", "아이콘 없음")

    /// What the grid draws for this choice.
    var image: String { symbol.isEmpty ? "nosign" : symbol }

    static let all: [IconChoice] = [
        IconChoice("air.conditioner.horizontal.fill", "에어컨"),
        IconChoice("fan.fill", "선풍기"),
        IconChoice("record.circle", "녹화"),
        IconChoice("chart.bar.fill", "차트"),
        IconChoice("star.fill", "별"),
        IconChoice("heart.fill", "하트"),
        IconChoice("bolt.fill", "번개"),
        IconChoice("house.fill", "홈"),
        IconChoice("folder.fill", "폴더"),
        IconChoice("doc.fill", "문서"),
        IconChoice("bookmark.fill", "책갈피"),
        IconChoice("play.fill", "재생"),
        IconChoice("pause.fill", "일시 정지"),
        IconChoice("stop.fill", "정지"),
        IconChoice("backward.fill", "뒤로"),
        IconChoice("forward.fill", "앞으로"),
        IconChoice("music.note", "음악"),
        IconChoice("speaker.wave.2.fill", "소리"),
        IconChoice("mic.fill", "마이크"),
        IconChoice("mic.slash.fill", "마이크 끔"),
        IconChoice("video.fill", "비디오"),
        IconChoice("camera.fill", "카메라"),
        IconChoice("photo.fill", "사진"),
        IconChoice("display", "디스플레이"),
        IconChoice("keyboard.fill", "키보드"),
        IconChoice("terminal.fill", "터미널"),
        IconChoice("globe", "웹"),
        IconChoice("envelope.fill", "메일"),
        IconChoice("message.fill", "메시지"),
        IconChoice("paperplane.fill", "보내기"),
        IconChoice("bell.fill", "알림"),
        IconChoice("calendar", "캘린더"),
        IconChoice("clock.fill", "시계"),
        IconChoice("magnifyingglass", "검색"),
        IconChoice("gearshape.fill", "설정"),
        IconChoice("lock.fill", "잠금"),
        IconChoice("sun.max.fill", "밝게"),
        IconChoice("moon.fill", "어둡게"),
        IconChoice("power", "전원")
    ]
}

/// Identifies keys that show nothing but an icon.
enum KeyIconName {
    /// Nil for icons that the editor does not offer.
    static func name(of symbol: String) -> String? {
        IconChoice.all.first { $0.symbol == symbol }?.name
    }
}

// MARK: - Editor

struct Editor: View {
    @ObservedObject var model: EditorModel

    @ObservedObject var device: DeckController

    @ObservedObject var session: EditorSession

    @State var grid = GridLink()

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(model: model, device: device, workspace: device.workspace)
            if let diagnostic = model.diagnostic {
                Divider()
                BoardFailureView(model: model, diagnostic: diagnostic, device: device)
            } else {
                board
            }
            Divider()
            StatusBar(model: model, session: session)
        }
        .background(Palette.window)
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { note in
            if let menu = note.object as? NSMenu { model.trackNavigationMenu(menu, active: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { note in
            if let menu = note.object as? NSMenu { model.trackNavigationMenu(menu, active: false) }
            resumeNavigation()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            resumeNavigation()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { _ in
            resumeNavigation()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSText.didEndEditingNotification)) { _ in
            resumeNavigation()
        }
        .onReceive(NotificationCenter.default.publisher(for: ShortcutFieldView.finishedEditing)) { _ in
            resumeNavigation()
        }
        .task(id: model.navigationPause) {
            // Unmarking the last character need not change the string, selection or focus.
            // Check only while a move is actually waiting for composition to finish.
            while model.navigationPause == .composition {
                do { try await Task.sleep(for: .milliseconds(75)) } catch { return }
                if model.navigationInput() != .composing {
                    resumeIfReady()
                }
            }
        }
        .onChange(of: model.hasIncompleteInput) { resumeNavigation() }
        .onChange(of: session.isUnfinished(in: model)) { resumeNavigation() }
        .onChange(of: session.sheet(for: model)) { resumeNavigation() }
        .onAppear { resumeNavigation() }
        .preferredColorScheme(.dark)
        .sheet(item: sheet, onDismiss: { grid.returnToGrid() }) { sheet in
            Group {
                switch sheet {
                case .review(let purpose): UnsavedReviewSheet(model: model, session: session, purpose: purpose)
                case .history: HistoryWarningSheet(model: model)
                case .timing:
                    TimingComparisonSheet(model: model) {
                        model.confirmTimingChange()
                        GridVoice.say(model.status.text)
                    }
                }
            }
            .interactiveDismissDisabled()
        }
        // The inspector is gone while there is no board, and cannot notice that its key is, too.
        .onChange(of: model.diagnostic == nil) { session.cancelSelection(in: model) }
    }

    private func resumeNavigation() {
        // AppKit may still have the sheet or field editor attached during its notification.
        guard model.navigationPause != nil else { return }
        Task { @MainActor in resumeIfReady() }
    }

    private func resumeIfReady() {
        guard device.workspace.current === model else { return }
        if model.resumeNavigation(refreshDevice: device.refreshEditorLocation) { grid.returnToGrid() }
    }

    private var sheet: Binding<EditorSession.Sheet?> {
        Binding(
            get: { session.sheet(for: model) },
            set: { if $0 == nil { session.dismissSheet(in: model) } }
        )
    }

    private var sources: PreviewSources {
        PreviewSources(home: device.home, discord: device.discord, obs: device.obs, quota: device.quota)
    }

    @ViewBuilder private var board: some View {
        PageControls(model: model, home: device.home)
        Divider()
        EditBar(model: model, session: session, issues: device.backups(for: model.grid).issues)
        Divider()
        HStack(spacing: 0) {
            DeckPreview(sources: sources, model: model, issues: device.backups(for: model.grid).issues, link: $grid)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            InspectorView(home: device.home, sources: sources, model: model, modeSwitch: $session.modeSwitch,
                          link: $grid)
                .frame(width: 288)
                .frame(maxHeight: .infinity)
        }
    }
}

// MARK: - Timing change

struct TimingComparisonSheet: View {
    @ObservedObject var model: EditorModel
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("누르기 시간이 바뀝니다").font(.title2.bold())
            Text("저장하면 배치의 모든 키가 공통 롱클릭 타이밍을 씁니다. 아래 키의 동작이 달라집니다. 확인하기 전에는 아무것도 저장하지 않습니다.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView(.vertical) {
                Text(model.timingComparison ?? "")
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.well))
            HStack {
                Spacer()
                Button("취소", role: .cancel) {
                    model.cancelTimingChange()
                    GridVoice.say(model.status.text)
                }
                .keyboardShortcut(.cancelAction)
                Button("시간을 바꾸고 저장", action: onConfirm)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 520, height: 420)
    }
}

// MARK: - Header

private enum SettingsSheet: Hashable, Identifiable {
    /// The deck matters only to the section about decks. Nil leaves the choice to the hub.
    case hub(SettingsSection, deck: DeckGrid? = nil)
    case lockPreview, permissions
    var id: Self { self }
}

private struct EditorHeader: View {
    /// The inspector stays mounted behind every sheet, so searches and unfinished choices survive.
    @State private var settings: SettingsSheet?
    @State private var accessibilityFailed = false
    @AppStorage(FirstUseGuide.hiddenKey) private var hidesFirstUse = false
    @ObservedObject var model: EditorModel
    @ObservedObject var device: DeckController
    @ObservedObject var workspace: EditorWorkspace

    /// Only of the devices that use this profile. Those of another one are in the device settings.
    private var deviceControls: EditorDeviceControls {
        EditorDeviceControls(assigned: workspace.assignedKinds(to: model.grid))
    }

    /// `device.status` is that of the MK.2.
    private var needsAccessibility: Bool {
        deviceControls.showsMK2 && AccessibilitySettings.isNeeded(for: device.status)
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            if needsAccessibility {
                HStack(spacing: 12) {
                    statusText
                    AccessibilitySettingsButton().controlSize(.small).fixedSize()
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 10)
            }
            D200HeaderRow(controller: device.d200Controller, controls: deviceControls) {
                settings = .hub(.deck, deck: .d200)
            }
            // The examples are in this profile only.
            if model.grid == .mk2, FirstUseGuide.offersBanner(isHidden: hidesFirstUse, isProtected: model.isProtected) {
                FirstUseBanner(onOpen: { settings = .hub(.firstUse) }, onSkip: { hidesFirstUse = true })
                    .padding(.horizontal, 18)
                    .padding(.bottom, 10)
            }
            if deviceControls.showsMK2, device.brightnessFailed {
                BrightnessWarning()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 10)
            }
        }
        .accessibilitySettingsFallback(isPresented: $accessibilityFailed)
        .sheet(item: $settings) { sheet in
            switch sheet {
            case .hub(let section, let deck): SettingsHub(model: model, device: device, section: section, deck: deck)
            case .lockPreview: LockPreview(model: model, device: device)
            case .permissions: LockPermissions(model: model, device: device)
            }
        }
    }

    /// Takes the width that the controls beside it leave, never theirs.
    private var statusText: some View {
        Text(device.status)
            .foregroundStyle(needsAccessibility || device.status == StartupPolicy.elgatoNotice
                             ? Color.orange : Color.secondary)
            .lineLimit(2)
            .minimumScaleFactor(0.8)
            .layoutPriority(1)
            .help(device.status)
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Label {
                Text("ColaDeck")
            } icon: {
                if let icon = MenuBarController.icon {
                    Image(nsImage: icon).renderingMode(.template).accessibilityHidden(true)
                } else {
                    Image(systemName: "square.grid.3x3.fill").accessibilityHidden(true)
                }
            }
            .font(.system(size: 16, weight: .semibold))
            .lineLimit(1)
            .fixedSize()
            ProfileMenu(workspace: workspace, model: model)
            if deviceControls.showsMK2 {
                if !needsAccessibility { statusText }
                if let key = device.pressed.min() {
                    Text("\(key + 1)번 눌림").foregroundStyle(.cyan).fixedSize()
                }
                DeckUSBButton(device: device)
            } else if deviceControls.isEmpty {
                Text("사용하는 기기 없음").foregroundStyle(.secondary).lineLimit(1)
                ProfileManagerButton(title: "기기 지정…").fixedSize()
            }
            Spacer()
            settingsMenu
            // Keep the inspector mounted so even a partially chosen action survives a preview.
            Button("잠금 미리보기", systemImage: "lock.rectangle") { settings = .lockPreview }
                .disabled(model.diagnostic != nil)
                .accessibilityIdentifier("lock.preview")
                .help("저장한 배치와 편집 중인 초안을 실제 동작 없이 확인합니다.")
            Button("권한 관리", systemImage: "checklist") { settings = .permissions }
                .disabled(model.diagnostic != nil)
                .accessibilityIdentifier("lock.permissions")
                .help("잠금 중 표시할 키와 정보, 실행을 허용할 입력을 확인합니다.")
        }
        .padding(.horizontal, 18)
        .frame(height: 54)
    }

    /// One menu for all settings keeps the header within the minimum window width. Every section can be
    /// opened, even with a protected board; the hub tells what is unavailable and why.
    private var settingsMenu: some View {
        Menu {
            ForEach(SettingsSection.allCases) { section in
                Button(section.menuTitle) { settings = .hub(section) }
            }
            Divider()
            ProfileManagerButton()
            Button(AccessibilitySettings.title) { accessibilityFailed = !AccessibilitySettings.open() }
        } label: {
            Label("설정", systemImage: "gearshape")
        }
        .fixedSize()
        .accessibilityIdentifier("settings.menu")
        .help("키 누르기, 기기와 자동 복구, 시작, 서비스 연결, AI 사용량, 권한, 가져오기, 백업과 복원을 설정하고 처음 사용 안내를 봅니다.")
    }
}

private struct PageControls: View {
    @ObservedObject var model: EditorModel
    let home: HomeAssistant
    @State private var managingPages = false
    @State private var managingFolders = false
    @State private var managingMultis = false

    var body: some View {
        HStack(spacing: 6) {
            FolderBackButton(model: model)
            HStack(spacing: 2) {
                pageButton(forward: false)
                Menu(model.pageMenuTitle) {
                    ForEach(model.menuPages, id: \.self) { id in
                        Button(model.label(for: id)) { model.browsePage(id) }
                    }
                }
                .frame(width: 115)
                .disabled(model.menuPages.isEmpty)
                .help(model.pageMenuTitle)
                pageButton(forward: true)
                linkToggle
            }
            Button { managingPages = true } label: { Label("페이지 관리", systemImage: "rectangle.stack") }
                .disabled(model.readOnly)
                .help("페이지를 추가·삭제하고 이름, 순서와 잠금 중 표시를 바꿉니다.")
                .accessibilityIdentifier("page.manage")
                .sheet(isPresented: $managingPages) { PageManager(model: model) }
            Button { managingFolders = true } label: { Label("폴더 관리", systemImage: "folder") }
                .disabled(model.readOnly)
                .sheet(isPresented: $managingFolders) { FolderManager(model: model) }
            Button { managingMultis = true } label: { Label("다중 동작", systemImage: MultiAction.symbol) }
                .disabled(model.readOnly)
                .help("여러 키가 함께 쓰는 다중 동작을 만들고 편집합니다.")
                .sheet(isPresented: $managingMultis) { MultiLibrarySheet(model: model, home: home) }
            Spacer()
            // The locked preview must not name pages that the device would not show.
            if !model.preview {
                StartPagePicker(model: model, locked: true).frame(width: 178)
                StartPagePicker(model: model, locked: false).frame(width: 178)
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 12)
    }

    private func pageButton(forward: Bool) -> some View {
        let name = forward ? "다음 페이지" : "이전 페이지"
        return Button { model.cyclePage(forward: forward) } label: {
            Image(systemName: forward ? "chevron.right" : "chevron.left")
        }
        .disabled(!model.canCyclePage)
        .help("\(name) (격자에서 \(forward ? "⌘→" : "⌘←"))")
        .accessibilityLabel(name)
        .accessibilityIdentifier(forward ? "page.next" : "page.previous")
    }

    private var linkToggle: some View {
        Toggle(isOn: $model.navigationLinked) { Image(systemName: "link") }
            .toggleStyle(.button)
            .disabled(model.readOnly)
            .help(linkHelp)
            .accessibilityLabel("편집 화면과 기기의 이동 연동")
            .accessibilityHint(linkHelp)
            .accessibilityIdentifier("page.link")
    }

    private var linkHelp: String {
        if model.readOnly { return "잠금 미리보기나 편집 보호 상태에서는 이동 연동을 바꿀 수 없습니다." }
        return model.navigationLinked
            ? "이동 연동 켜짐 · 편집 화면과 기기가 페이지·폴더를 함께 이동합니다. 누르면 끕니다."
            : "이동 연동 꺼짐 · 편집 화면만 따로 이동합니다. 같은 프로필을 쓰는 기기끼리는 계속 함께 이동합니다. 누르면 켭니다."
    }
}

// MARK: - Deck preview

private struct DeckMetrics {
    let key: CGFloat
    let gap: CGFloat = 14
    let inset: CGFloat = 22

    init(size: CGSize, storage: Bool) {
        let columns = CGFloat(DeckSpec.columns + (storage ? 1 : 0))
        let rows = CGFloat(DeckSpec.rows)
        let usableWidth: CGFloat = size.width - inset * 2 - gap * (columns - 1) - (storage ? 24 : 0)
        let usableHeight: CGFloat = size.height - inset * 2 - gap * (rows - 1)
        let fitted: CGFloat = min(usableWidth / columns, usableHeight / rows)
        key = max(48, min(120, fitted.rounded(.down)))
    }
}

private struct DeckPreview: View {
    /// Observed only by the keys that show something live.
    let sources: PreviewSources
    @ObservedObject var model: EditorModel
    @ObservedObject var issues: RestoreIssueTracker
    @Binding var link: GridLink
    @State private var dropTarget: Int?
    /// Aimed with the keyboard. May be outdated; see `activeMove`.
    @State private var move: GridMove?
    @FocusState private var isGridFocused: Bool
    @AccessibilityFocusState private var voiceFocus: Int?

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { proxy in
                panel(DeckMetrics(size: proxy.size, storage: model.showsStorage))
                    .frame(width: proxy.size.width, height: proxy.size.height)
            }
            Text(model.navigationPause.map { "이동 보류 · \($0.rawValue)" } ?? hint)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2, reservesSpace: true)
                .minimumScaleFactor(0.8)
        }
        .padding(22)
        .background(ClipKeys(enabled: isGridFocused && !model.readOnly && activeMove == nil) {
            transfer($0, at: model.selection)
        })
        .alert("키를 붙여넣을까요?", isPresented: Binding(
            get: { model.pasteQuestion != nil }, set: { _ in }
        ), presenting: model.pasteQuestion) { _ in
            Button("취소", role: .cancel) { model.cancelPaste() }
            Button("붙여넣기") {
                if model.confirmPaste() { voiceFocus = model.selection }
                GridVoice.say(model.status.text)
            }
        } message: { Text($0) }
        .onChange(of: isGridFocused) { if !isGridFocused { move = nil } }
        .onChange(of: link.returns) {
            isGridFocused = true
            voiceFocus = model.selection
        }
    }

    private var activeMove: GridMove? { move.flatMap { $0.isCurrent(in: model) ? $0 : nil } }

    private var hint: String {
        if let activeMove { return model.moveText(activeMove) }
        if let dropTarget, !model.readOnly { return model.dropText(at: dropTarget) }
        if model.isBlackout {
            return "잠금 시작 페이지가 없어 잠금 중 모든 키가 꺼집니다."
        }
        if model.preview {
            return "실제 잠금 화면 미리보기 · 이동 키를 눌러 탐색하세요. 길게 누르기는 오른쪽 클릭으로 엽니다."
        }
        if model.hasForeignClip, !model.readOnly {
            return "다른 프로필에서 복사한 키입니다. 붙여넣을 칸을 선택하고 ⌘V 또는 Ctrl+V를 누르세요."
        }
        if case .key(_, _, let cut) = model.clipboard, !model.readOnly {
            return cut ? "붙여넣을 칸을 선택하고 ⌘V 또는 Ctrl+V로 이동하세요. 키가 있으면 서로 교환합니다."
                : "⌘V 또는 Ctrl+V로 복사 · ⌥⌘V로 이동 · 다른 페이지나 폴더에도 붙여넣을 수 있습니다."
        }
        let fixed = model.slots.contains { $0?.kind == .back } ? " 뒤로 키는 움직이지 않습니다." : ""
        return "키를 끌거나 ⌥방향키로 위치를 고른 뒤 Return으로 이동·교환하세요.\(fixed)\n"
            + "방향키 선택 · Return 편집 · Esc 격자로 · Delete 비우기 · ⌘↓/두 번 클릭 탐색 · ⌘↑ 돌아가기 · ⌘←→ 페이지"
    }

    // MARK: Keyboard

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        guard isGridFocused, model.navigationInput() == .idle else { return .ignored }
        guard let command = GridCommand(press.key, modifiers: press.modifiers,
                                        isRepeat: press.phase.contains(.repeat)) else { return .ignored }
        switch command {
        case .held: break
        case .select(let direction):
            if activeMove == nil { select(direction) } else { aim(direction) }
        case .move(let direction): aim(direction)
        case .activate: activate()
        case .cancel:
            guard activeMove != nil else { return .ignored }
            cancelMove()
        case .clear:
            guard activeMove == nil else { break }
            if let block = model.clearBlock { GridVoice.refuse(block) } else { link.request = .clear }
        case .save: link.request = .save
        case .open: openLink()
        case .back:
            guard model.canGoBack else {
                GridVoice.refuse("돌아갈 곳이 없습니다. 페이지 메뉴에서 이동하세요.")
                break
            }
            model.goBack()
            announcePlace()
        case .previousPage: cyclePage(forward: false)
        case .nextPage: cyclePage(forward: true)
        }
        return .handled
    }

    /// Does nothing while a move is aimed, which belongs to this page.
    private func cyclePage(forward: Bool) {
        guard activeMove == nil else { return }
        guard model.canCyclePage else { return GridVoice.refuse("이동할 다른 페이지가 없습니다.") }
        model.cyclePage(forward: forward)
        announcePlace()
    }

    /// Let the simultaneous single click select the source key before navigating.
    private func doubleClick(_ index: Int, nonce: String) {
        guard !model.readOnly else { return }
        Task { @MainActor in
            let page = model.page
            model.browseOnDoubleClick(index, nonce: nonce)
            if model.page != page { announcePlace() }
        }
    }

    private func transfer(_ command: ClipCommand, at index: Int) {
        move = nil
        switch command {
        case .copy, .cut: model.copyKey(at: index, cut: command == .cut)
        case .paste, .move:
            if model.pasteKey(at: index, move: command == .move) { voiceFocus = model.selection }
        }
        if model.pasteQuestion == nil { GridVoice.say(model.status.text) }
    }

    @ViewBuilder private func clipActions(at index: Int) -> some View {
        if model.canMoveKey(at: index) {
            Button("키 복사  ⌘C / Ctrl+C") { transfer(.copy, at: index) }
            Button("키 잘라내기  ⌘X / Ctrl+X") { transfer(.cut, at: index) }
        }
        if model.acceptsKey(at: index), case .key(_, _, let cut) = model.clipboard {
            let exchange = model.slots[index] != nil
            Button((cut ? (exchange ? "키 교환" : "키 이동") : "키 붙여넣기") + "  ⌘V / Ctrl+V") {
                transfer(.paste, at: index)
            }
            if !cut && !model.hasForeignClip {
                Button((exchange ? "키 교환" : "이동하여 붙여넣기") + "  ⌥⌘V") { transfer(.move, at: index) }
            }
        }
    }

    private func select(_ direction: MoveCommandDirection) {
        let old = model.selection
        model.moveSelection(direction)
        if model.selection != old { GridVoice.say(model.selectionText, isResult: false) }
    }

    /// Starts a move or changes its target. Only `activate` moves the key.
    private func aim(_ direction: MoveCommandDirection) {
        guard var next = activeMove else {
            let target = DeckSpec.neighbor(of: model.selection, toward: direction, grid: model.displayGrid)
            guard let started = GridMove(model, toward: direction) else {
                if let block = model.moveBlock(from: model.selection, to: target) { GridVoice.refuse(block) }
                return
            }
            move = started
            GridVoice.say(model.moveText(started), isResult: false)
            return
        }
        guard next.step(direction) else { return }
        move = next
        GridVoice.say(model.moveText(next), isResult: false)
    }

    private func cancelMove() {
        move = nil
        GridVoice.say("옮기기를 취소했습니다.")
    }

    private func activate() {
        if let current = activeMove {
            guard current.target != current.source else { return cancelMove() }
            if let block = model.moveBlock(from: current.source, to: current.target) { return GridVoice.refuse(block) }
            move = nil
            if model.moveKeyAndAnnounce(from: current.source, to: current.target) { voiceFocus = model.selection }
        } else if model.preview {
            openLink()
        } else if let block = model.editBlock {
            GridVoice.refuse(block)
        } else {
            link.request = .edit
        }
    }

    /// Only shows the page or folder in the editor. Actions never run from here.
    private func openLink() {
        guard model.linkOpens(model.selection, longPress: false) else {
            return GridVoice.refuse("이 키로 여는 페이지나 폴더가 없습니다.")
        }
        model.follow(model.selection)
        announcePlace()
    }

    private func announcePlace() {
        GridVoice.say("\(model.pageMenuTitle). \(model.selectionText)")
    }

    // MARK: Slots

    private func panel(_ metrics: DeckMetrics) -> some View {
        let lockedSlots = model.layout.slots(model.page, locked: true)
        return HStack(spacing: metrics.gap) {
            VStack(spacing: metrics.gap) {
                ForEach(0..<model.displayGrid.rows, id: \.self) { row in
                    HStack(spacing: metrics.gap) {
                        ForEach(model.displayGrid.keys(inRow: row), id: \.self) { index in
                            slot(index, metrics: metrics, lockedSlots: lockedSlots)
                        }
                    }
                }
            }
            .padding(metrics.inset)
            .background(PanelBackground(isFocused: isGridFocused))
            if model.showsStorage {
                VStack(spacing: metrics.gap) {
                    Text("보관함").font(.caption.bold())
                    slot(model.displayGrid.keyCount, metrics: metrics, lockedSlots: lockedSlots)
                    Text("15번").font(.caption).foregroundStyle(.secondary)
                }
                .padding(12)
                .background(Palette.sidebar, in: RoundedRectangle(cornerRadius: 14))
                .help("D200에는 없는 15번 키입니다. D200에서는 표시하거나 실행하지 않으며, 15키 기기에서는 제자리에 나옵니다.")
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isGridFocused)
        .onKeyPress(phases: [.down, .repeat]) { handle($0) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("키 배치, \(model.pageMenuTitle)")
    }

    private func drop(at index: Int) -> SlotDrop? {
        let isAimed = activeMove.map { $0.target == index && $0.source != index } ?? false
        guard isAimed || (dropTarget == index && !model.readOnly) else { return nil }
        guard let result = model.keyDrop(at: index) else { return .blocked }
        return .allowed(result)
    }

    private func slot(_ index: Int, metrics: DeckMetrics, lockedSlots: [Entry?]) -> some View {
        let nonce = model.dragNonce
        let entry = model.slots[index]
        let slotDrop = drop(at: index)
        let status = GridSlotStatus(model, at: index, lockedSlots: lockedSlots)
        return LiveKey(sources: sources, entry: entry, locked: model.preview, stored: model.isStorage(index)) { key in
            SlotView(
                index: index,
                key: key,
                size: metrics.key,
                width: model.displayGrid.editorWidth(of: index, side: metrics.key, gap: metrics.gap),
                isSelected: model.selection == index && !model.preview,
                blank: model.preview && entry == nil,
                drop: slotDrop,
                status: status,
                canDrag: model.canMoveKey(at: index),
                payload: model.dragPayload(for: index),
                onSelect: {
                    guard model.selectGridSlot(index, nonce: nonce) else { return }
                    isGridFocused = true
                    move = nil
                    if model.preview { model.follow(index) }
                },
                onDoubleClick: { doubleClick(index, nonce: nonce) }
            )
            .id(nonce) // A first tap must not pair with a tap on another page at the same coordinates.
        }
        .accessibilityActions {
            GridSlotActions(model: model, index: index) { request in
                model.select(index)
                link.request = request
            }
            SlotLinks(model: model, index: index)
            clipActions(at: index)
            KeyMoveActions(model: model, source: index) { voiceFocus = model.selection }
        }
        .overlay(alignment: .topLeading) {
            if !model.preview && !model.isProtected && issues.slots.contains(EditorSlot(page: model.page, index: index)) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).padding(4).background(.black.opacity(0.8), in: Circle())
                    .padding(6).allowsHitTesting(false).accessibilityLabel("복원 확인 필요")
            }
        }
        .accessibilityFocused($voiceFocus, equals: index)
        .contextMenu {
            SlotLinks(model: model, index: index)
            clipActions(at: index)
            if model.canMoveKey(at: index) {
                Menu("키 옮기기") { KeyMoveItems(model: model, source: index) }
            }
        }
        .dropDestination(for: String.self) { items, _ in
            nonce == model.dragNonce && model.acceptDrop(items, at: index)
        } isTargeted: { targeted in
            if targeted {
                dropTarget = index
            } else if dropTarget == index {
                dropTarget = nil
            }
        }
    }
}

/// Follows the saved links of a key. The locked preview offers only what would open on the device.
private struct SlotLinks: View {
    @ObservedObject var model: EditorModel
    let index: Int

    var body: some View {
        if model.linkOpens(index, longPress: false) {
            Button("짧게 눌러 이동") { model.follow(index) }
        }
        if model.linkOpens(index, longPress: true) {
            Button("길게 눌러 이동") { model.follow(index, longPress: true) }
        }
    }
}

private struct PanelBackground: View {
    let isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        let gradient = LinearGradient(
            colors: [Palette.panelTop, Palette.panelBottom],
            startPoint: .top,
            endPoint: .bottom
        )
        let border = Color.white.opacity(isFocused ? 0.24 : 0.10)
        shape
            .fill(gradient.shadow(.inner(color: .black.opacity(0.7), radius: 8, x: 0, y: 3)))
            .overlay(shape.strokeBorder(border, lineWidth: 1))
    }
}

// MARK: - Live keys

/// The clients whose state previews read. Previews never send or fetch anything through them.
private struct PreviewSources {
    let home: HomeAssistant
    let discord: DiscordClient
    let obs: OBSClient
    let quota: QuotaCoordinator
}

/// Everything drawn on a key in the editor, by the same rules as on the device.
struct KeyPreview: Equatable {
    var backgroundRGB: Int? = nil
    private var batteryDescription: String?
    private(set) var tile: Tile
    /// The state of a service, or its warning.
    let state: String?
    /// The Home Assistant value.
    private(set) var value: String?
    /// The AI usage, drawn between a small icon and the captions.
    let quota: QuotaPresentation?

    init(_ entry: Entry, face: (tile: Tile, state: String?)? = nil, value: String? = nil,
         quota: QuotaPresentation? = nil) {
        let shown = face?.tile ?? entry.tile
        tile = shown
        state = face?.state
        // A title changed by the service is a warning, which outranks the value.
        self.value = shown.title == entry.tile.title ? value : nil
        // Usage has no state of its own, so any state here is a warning about something the key controls.
        self.quota = face?.state == nil && shown.title == entry.tile.title ? quota : nil
    }

    var iconTint: Color {
        guard let backgroundRGB else { return Palette.accent(tile.colorIndex) }
        let colors = KeyRenderer.tints
        let tint = colors[min(max(tile.colorIndex, 0), colors.count - 1)]
        return Color(nsColor: tint.legible(on: KeyRenderer.backgroundColor(backgroundRGB)).nsColor)
    }

    func painted(_ rgb: Int?, battery: BatteryFace? = nil) -> Self {
        var copy = self
        copy.backgroundRGB = rgb
        battery?.decorate(&copy.tile, value: &copy.value, background: &copy.backgroundRGB, warning: state != nil)
        if let battery, !battery.rule.icon, battery.rule.background != nil {
            copy.batteryDescription = "배터리 " + battery.reading
        }
        return copy
    }

    var hasIcon: Bool { !tile.symbol.isEmpty }

    /// Without an icon or a title, the rest shares the whole key.
    var isSparse: Bool { !hasIcon || KeyRenderer.visibleText(tile.title) == nil }

    /// Next to a state, the value takes the place of the title. With two captions, both of them stay.
    /// A sparse key has room for everything.
    private var valueReplacesTitle: Bool { state != nil && value != nil && subtitle == nil && !isSparse }

    /// The value, if it has a row of its own between the icon and the captions.
    var valueRow: String? { valueReplacesTitle ? nil : value }

    var title: String { valueReplacesTitle ? value ?? tile.title : tile.title }

    var subtitle: String? { tile.subtitle.flatMap { $0.isEmpty ? nil : $0 } }

    /// The title and the subtitle, as far as they exist.
    var captionLines: [String] { [tile.title, tile.subtitle].compactMap { KeyRenderer.visibleText($0) } }

    var captions: String { captionLines.joined(separator: " ") }

    var helpText: String { quota?.detail ?? (captionLines.isEmpty ? Self.nameless : captions) }

    var accessibilityText: String {
        // The usage names its account by itself.
        let names = captionLines.isEmpty && quota == nil ? [Self.nameless] : captionLines
        return (names + [state, value, quota?.detail, batteryDescription].compactMap { $0 }).joined(separator: ", ")
    }

    /// Never drawn on the key.
    private static let nameless = "이름 없는 키"
}

extension Entry {
    /// The account whose usage the preview may show. While locked, that takes a chosen display with its
    /// own permission; the permission to refresh never counts.
    func previewQuota(locked: Bool) -> QuotaTarget? {
        (locked ? shownService(locked: true) : effectiveService)?.quotaTarget
    }

    /// Whether Discord, OBS or AI usage may decide how the device draws this key.
    var followsService: Bool {
        if effectiveService != nil { return true }
        switch action ?? longAction {
        case .discord?, .obs?: return true
        default: return false
        }
    }
}

extension TileDraft {
    /// The key as the device would draw it if it were saved now. For previews only.
    var previewEntry: Entry {
        var tile = Tile(title: trimmedTitle, symbol: symbol, colorIndex: colorIndex)
        tile.appIcon = appIcon
        tile.subtitle = trimmedSubtitle.isEmpty ? nil : trimmedSubtitle
        var entry = Entry(tile: tile, kind: kind, visible: visible)
        entry.appBackground = appBackground
        entry.battery = battery
        entry.action = action
        entry.longAction = longAction
        entry.display = display?.isReadyToSave == true ? display : nil
        entry.serviceDisplay = serviceDisplay
        entry.serviceLocked = serviceLocked
        entry.homeStatusLocked = homeStatusLocked
        entry.longHomeStatusLocked = longHomeStatusLocked
        entry.showStatus = showStatus
        return entry
    }
}

/// Passes on what the key shows right now. Only keys with live information observe a client.
private struct LiveKey<Content: View>: View {
    let sources: PreviewSources
    let entry: Entry?
    let locked: Bool
    let stored: Bool
    @ViewBuilder let content: (KeyPreview?) -> Content

    var body: some View {
        if stored {
            // Never attach live observers to a retained key, even in the inspector.
            content(entry.map { KeyPreview($0) })
        } else if let rule = entry?.shownBattery(locked: locked) {
            LiveBattery(rule: rule) { battery in painted(battery) }
        } else {
            painted(nil)
        }
    }

    @ViewBuilder private func painted(_ battery: BatteryFace?) -> some View {
        if let rule = entry?.shownAppBackground(locked: locked) {
            LiveBackground(rule: rule) { rgb in live(rgb, battery: battery) }
        } else {
            live(nil, battery: battery)
        }
    }

    private func live(_ background: Int?, battery: BatteryFace?) -> some View {
        LiveValue(home: sources.home, display: entry?.shownDisplay(locked: locked)) { value in
            if let entry, entry.followsService {
                ObservedFace(discord: sources.discord, obs: sources.obs, quota: sources.quota,
                             entry: entry, locked: locked) { face, usage in
                    content(KeyPreview(entry, face: face, value: value, quota: usage).painted(background, battery: battery))
                }
            } else {
                content(entry.map { KeyPreview($0, value: value).painted(background, battery: battery) })
            }
        }
    }
}

private struct LiveBattery<Content: View>: View {
    let rule: BatteryRule
    @ViewBuilder let content: (BatteryFace) -> Content
    @ObservedObject private var monitor = BatteryMonitor.shared

    init(rule: BatteryRule, @ViewBuilder content: @escaping (BatteryFace) -> Content) {
        self.rule = rule
        self.content = content
    }

    var body: some View {
        content(BatteryFace(rule, percent: monitor.percent(rule)))
            .onAppear { monitor.beginPicking() }
            .onDisappear { monitor.endPicking() }
    }
}

private struct LiveBackground<Content: View>: View {
    let rule: AppBackground
    @ViewBuilder let content: (Int?) -> Content
    @State private var refresh = 0

    var body: some View {
        let _ = refresh
        content(AppRunState.color(rule))
            .onReceive(AppRunState.changes) { refresh &+= 1 }
    }
}

/// Short hints and expiring badges are not published by the clients, so the face is also read again
/// every second.
private struct ObservedFace<Content: View>: View {
    @ObservedObject var discord: DiscordClient
    @ObservedObject var obs: OBSClient
    @ObservedObject var quota: QuotaCoordinator
    let entry: Entry
    let locked: Bool
    @ViewBuilder let content: ((tile: Tile, state: String?), QuotaPresentation?) -> Content

    var body: some View {
        TimelineView(.periodic(from: .now, by: DisplayRefresh.spacing)) { _ in
            content(DeviceFace.preview(entry, locked: locked, discord: discord, obs: obs),
                    entry.previewQuota(locked: locked).map { quota.presentation($0, at: Date()) })
        }
    }
}

/// Passes on the current text of a display, or nil without one. Values can also expire without an event.
private struct LiveValue<Content: View>: View {
    let home: HomeAssistant
    let display: KeyDisplay?
    @ViewBuilder let content: (String?) -> Content

    var body: some View {
        if let display {
            ObservedValue(home: home, display: display, content: content)
        } else {
            content(nil)
        }
    }
}

private struct ObservedValue<Content: View>: View {
    @ObservedObject var home: HomeAssistant
    let display: KeyDisplay
    let content: (String?) -> Content

    var body: some View {
        TimelineView(.periodic(from: .now, by: DisplayRefresh.interval)) { _ in
            content(home.displayText(display))
        }
    }
}

private struct SlotView: View {
    let index: Int
    let key: KeyPreview?
    let size: CGFloat
    let width: CGFloat
    let isSelected: Bool
    let blank: Bool
    /// What dropping the key that is dragged or aimed here would do. Nil without one.
    let drop: SlotDrop?
    let status: GridSlotStatus
    let canDrag: Bool
    let payload: String
    let onSelect: () -> Void
    let onDoubleClick: () -> Void

    var body: some View {
        draggableFace
            .overlay(ring)
            .overlay(alignment: .topTrailing) { draftDot }
            .overlay { dropBadge }
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)
            // Simultaneous, so that a single click does not wait for a second one.
            .simultaneousGesture(TapGesture(count: 2).onEnded { onDoubleClick() })
            .help(helpText)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(index + 1)번 키")
            .accessibilityValue(status.text(for: key))
            .accessibilityHint(status.hint)
            .accessibilityAddTraits(traits)
            .accessibilityAction { onSelect() }
    }

    @ViewBuilder
    private var dropBadge: some View {
        if let drop {
            Image(systemName: drop.symbol)
                .font(.system(size: size * 0.2, weight: .bold))
                .foregroundStyle(.white)
                .padding(size * 0.1)
                .background(Circle().fill(.black.opacity(0.8)))
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var draggableFace: some View {
        if blank {
            RoundedRectangle(cornerRadius: size * 0.2).fill(.black)
                .frame(width: width, height: size)
        } else if key != nil, canDrag {
            face
                .contentShape(Rectangle())
                .draggable(payload) { face }
        } else {
            face
        }
    }

    private var face: some View {
        KeyFace(key: key, size: size, width: width)
    }

    private var ring: some View {
        RoundedRectangle(cornerRadius: size * 0.2 + 4, style: .continuous)
            .strokeBorder(ringColor, lineWidth: 2)
            .padding(-4)
            .allowsHitTesting(false)
    }

    private var ringColor: Color {
        if let drop { return drop == .blocked ? Color.red : Color.green }
        return isSelected ? Color.white.opacity(0.9) : Color.clear
    }

    @ViewBuilder
    private var draftDot: some View {
        if status.hasDraft {
            Circle()
                .fill(Color.orange)
                .frame(width: 7, height: 7)
                .padding(8)
                .allowsHitTesting(false)
        }
    }

    private var traits: AccessibilityTraits {
        isSelected ? [.isButton, .isSelected] : [.isButton]
    }

    private var helpText: String {
        key?.helpText ?? (blank ? "꺼짐" : "빈 칸")
    }
}

private struct KeyFace: View {
    /// Fractions of the key size. Every added line takes its room from the icon.
    private struct Proportions {
        var symbol: CGFloat
        var icon: CGFloat
        var spacing: CGFloat
        var state: CGFloat = 0.17
        var value: CGFloat = 0.21
        var caption: CGFloat = 0.125
        var smallestCaption: CGFloat = 9

        static func fitting(_ key: KeyPreview) -> Proportions {
            let rows = (key.state == nil ? 0 : 1) + (key.valueRow == nil ? 0 : 1)
            switch (rows, key.subtitle != nil) {
            case (0, false): return Proportions(symbol: 0.32, icon: 0.42, spacing: 0.07)
            case (_, false): return Proportions(symbol: 0.25, icon: 0.31, spacing: 0.03)
            case (0, true): return Proportions(symbol: 0.32, icon: 0.4, spacing: 0.03)
            case (1, true): return Proportions(symbol: 0.23, icon: 0.28, spacing: 0.01, value: 0.18)
            case (_, true): return Proportions(symbol: 0.16, icon: 0.2, spacing: 0, state: 0.15, value: 0.14,
                                               caption: 0.115, smallestCaption: 8)
            }
        }
    }

    let key: KeyPreview?
    let size: CGFloat
    var width: CGFloat? = nil

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.2, style: .continuous)
        ZStack {
            if let key {
                filledBackground(shape, rgb: key.backgroundRGB)
                if let quota = key.quota {
                    usage(quota, on: key)
                } else if key.isSparse {
                    sparse(key)
                } else {
                    content(key)
                }
            } else {
                shape.fill(Color.white.opacity(0.025))
                shape.strokeBorder(Palette.hairline, lineWidth: 1)
                Image(systemName: "plus")
                    .font(.system(size: size * 0.18, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.22))
            }
        }
        .frame(width: width ?? size, height: size)
    }

    private func filledBackground(_ shape: RoundedRectangle, rgb: Int?) -> some View {
        let tint = rgb.map { Color(nsColor: KeyRenderer.backgroundColor($0).nsColor) }
        let gradient = LinearGradient(
            colors: [tint ?? Palette.keyTop, tint ?? Palette.keyBottom],
            startPoint: .top,
            endPoint: .bottom
        )
        return shape
            .fill(gradient)
            .overlay(shape.strokeBorder(Color.white.opacity(0.13), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 3, x: 0, y: 2)
    }

    private func content(_ key: KeyPreview) -> some View {
        let layout = Proportions.fitting(key)
        let captionSize = max(layout.smallestCaption, size * layout.caption)
        return VStack(spacing: size * layout.spacing) {
            if let icon = key.tile.staticArtwork {
                Image(nsImage: icon.image).resizable().scaledToFit()
                    .frame(width: size * 0.7, height: size * layout.icon)
            } else {
                Image(systemName: key.tile.symbol)
                .font(.system(size: size * layout.symbol, weight: .semibold))
                .foregroundStyle(key.iconTint)
                .frame(width: size * 0.7, height: size * layout.icon)
            }
            if let state = key.state { liveRow(state, fontSize: size * layout.state) }
            if let value = key.valueRow { liveRow(value, fontSize: size * layout.value) }
            VStack(spacing: 0) {
                caption(key.title, fontSize: captionSize)
                if let subtitle = key.subtitle { caption(subtitle, fontSize: captionSize) }
            }
        }
    }

    /// A key without an icon or without a title. Uses the rows of the device.
    private func sparse(_ key: KeyPreview) -> some View {
        let state = KeyRenderer.visibleText(key.state), value = KeyRenderer.visibleText(key.value)
        let captions = key.captionLines
        let layout = KeyLayout.sparse(hasIcon: key.hasIcon, hasState: state != nil, hasValue: value != nil,
                                      captions: captions.count, badge: .none)
        let scale = size / 72
        return ZStack {
            if let icon = layout.icon {
                (key.tile.staticArtwork.map { Image(nsImage: $0.image) } ?? Image(systemName: key.tile.symbol))
                    .resizable()
                    .scaledToFit()
                    .font(.system(size: icon.height * scale, weight: .semibold))
                    .foregroundStyle(key.iconTint)
                    .frame(width: icon.width * scale, height: icon.height * scale)
                    .position(x: icon.midX * scale, y: (72 - icon.midY) * scale)
            }
            if let state, let row = layout.state { usageRow(Text(state), in: row) }
            if let value, let row = layout.value { usageRow(Text(value), in: row) }
            ForEach(captions.indices, id: \.self) { line in
                usageRow(Text(captions[line]), in: layout.captions[line], color: .white.opacity(0.88))
            }
        }
    }

    /// Uses the rows of the device.
    private func usage(_ quota: QuotaPresentation, on key: KeyPreview) -> some View {
        let layout = KeyLayout.quota(hasSecondary: quota.secondary != nil, hasNote: quota.note != nil, badge: .none,
                                     hasIcon: key.hasIcon, hasCaptions: !key.captionLines.isEmpty)
        return ZStack {
            if let icon = layout.icon {
                if let artwork = key.tile.staticArtwork {
                    Image(nsImage: artwork.image).resizable().scaledToFit()
                        .frame(width: icon.width * size / 72, height: icon.height * size / 72)
                        .position(x: icon.midX * size / 72, y: (72 - icon.midY) * size / 72)
                } else {
                    usageRow(Text(Image(systemName: key.tile.symbol)), in: icon, color: key.iconTint)
                }
            }
            usageRow(Text(quota.account), in: layout.account, alignment: .leading)
            usageRow(Text(quota.primary), in: layout.primary)
            usageRow(Text(quota.countdown), in: layout.countdown)
            if let secondary = quota.secondary, let row = layout.secondary { usageRow(Text(secondary), in: row) }
            if let note = quota.note, let row = layout.note { usageRow(Text(note), in: row, color: .orange) }
            if let row = layout.captions { usageRow(Text(key.captions), in: row) }
        }
    }

    /// `row` has its origin at the bottom left of a 72pt key.
    private func usageRow(_ text: Text, in row: NSRect, color: Color = .white,
                          alignment: Alignment = .center) -> some View {
        let scale = size / 72
        return text
            .font(.system(size: row.height * scale * 0.95, weight: .semibold).monospacedDigit())
            .foregroundStyle(color)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .fixedSize(horizontal: false, vertical: true) // Lines are higher than their glyphs.
            .frame(width: row.width * scale, height: row.height * scale, alignment: alignment)
            .position(x: row.midX * scale, y: (72 - row.midY) * scale)
    }

    private func liveRow(_ text: String, fontSize: CGFloat) -> some View {
        Text(text)
            .font(.system(size: fontSize, weight: .semibold).monospacedDigit())
            .foregroundStyle(Color.white)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .frame(width: size * 0.9)
    }

    private func caption(_ text: String, fontSize: CGFloat) -> some View {
        Text(text)
            .font(.system(size: fontSize, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.88))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .truncationMode(.tail)
            .frame(width: size * 0.84)
    }
}

// MARK: - Captions

/// One caption line against its limits and the width of a key.
struct CaptionCheck: Equatable {
    let count: Int
    /// Too many characters or bytes to be saved.
    let isTooLong: Bool
    /// Can be saved, but the device may cut off its end.
    let mayBeCut: Bool

    /// A single caption has a fixed size. Two captions shrink before they are cut off.
    @MainActor init(_ trimmed: String, isOneOfTwo: Bool) {
        count = trimmed.count
        isTooLong = trimmed.count > DeckSpec.maxTitleLength || trimmed.utf8.count > Tile.maxTitleBytes
        if isTooLong {
            mayBeCut = false
        } else {
            let fontSize = isOneOfTwo ? KeyRenderer.smallestCaption : 12
            let width = isOneOfTwo
                ? KeyLayout.captions(hasState: false, hasValue: false, badge: .none).subtitle.width
                : KeyLayout.title(hasState: false).width
            let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
            mayBeCut = NSAttributedString(string: trimmed, attributes: [.font: font]).size().width > width
        }
    }
}

private struct CaptionField: View {
    let label: String
    /// Starts the message about the limits, with its particle.
    let subject: String
    let prompt: String
    let accessibilityLabel: String
    @ObservedObject var model: EditorModel
    let caption: WritableKeyPath<TileDraft, String>
    /// The key and state that the text belongs to.
    let scope: ModeScope
    let trimmed: String
    let isOneOfTwo: Bool
    /// Takes the focus whenever this changes.
    var focusRequest = 0
    let onSubmit: () -> Void
    /// The key was replaced while its text was edited.
    let onLeave: () -> Void
    @FocusState private var isFocused: Bool
    /// Lasts until the field loses the focus.
    @State private var typingSession = UUID()

    private var text: Binding<String> {
        Binding(
            get: { model.draft[keyPath: caption] },
            set: { model.typeCaption($0, into: caption, session: isFocused ? typingSession : nil, scope: scope) }
        )
    }

    var body: some View {
        let check = CaptionCheck(trimmed, isOneOfTwo: isOneOfTwo)
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                SectionLabel(text: label)
                Spacer()
                Text("\(check.count)/\(DeckSpec.maxTitleLength)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(check.isTooLong ? Color.red : Color.secondary)
                    .accessibilityLabel("\(check.count)자, 최대 \(DeckSpec.maxTitleLength)자")
            }
            TextField(prompt, text: text)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onChange(of: isFocused) { _, focused in
                    if !focused { typingSession = UUID() }
                }
                // The field's own undo must not bring back text from before an undo here, or of another key.
                .onChange(of: scope) {
                    guard isFocused else { return }
                    isFocused = false
                    onLeave()
                }
                // The tab of this field may have been enabled just now.
                .onChange(of: focusRequest) { Task { @MainActor in isFocused = true } }
                .onSubmit { if model.modeScope == scope { onSubmit() } }
                .accessibilityLabel(accessibilityLabel)
            if check.isTooLong {
                Text("\(subject) \(DeckSpec.maxTitleLength)자, \(Tile.maxTitleBytes)바이트까지 쓸 수 있습니다.")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if check.mayBeCut {
                ActionNote(text: "길어서 기기에서는 끝이 ‘…’로 잘릴 수 있습니다.")
            }
        }
    }
}

// MARK: - Inspector

private struct InspectorView: View {
    @ObservedObject var home: HomeAssistant
    let sources: PreviewSources
    @ObservedObject var model: EditorModel
    @Binding var modeSwitch: InputModeSwitch
    @Binding var link: GridLink
    @State private var tab = InspectorTab.display
    @State private var nameFocus = 0
    @State private var showsName = true
    @State private var showsIcon = false
    @State private var showsBackground = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 18) {
                    FolderContext(model: model)
                    if model.preview { PreviewLinks(model: model) }
                    editingSections
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            InspectorActions(model: model, modeSwitch: $modeSwitch, link: $link)
        }
        .background(Palette.sidebar)
        // Input methods and recorders take Esc first.
        .onExitCommand { link.returnToGrid() }
        .onChange(of: link.request) {
            guard link.request == .edit else { return }
            link.request = nil
            // Another key may have been selected with the request, which settles the tab first.
            Task { @MainActor in
                tab = .display
                showsName = true
                nameFocus += 1
            }
        }
        .onChange(of: inputState, initial: true) { old, new in
            var next = modeSwitch, nextTab = tab
            model.followInput(from: old, to: new, with: &next, showing: &nextTab)
            if next != modeSwitch { modeSwitch = next }
            if nextTab != tab { tab = nextTab }
            // Also blocks saving everything, even if the switch is the only thing that was touched.
            model.setIncomplete(next.isUnfinished(for: model.draft))
        }
    }

    private var inputState: InputState { model.inputState(with: modeSwitch) }

    private var modeScope: ModeScope { model.modeScope }

    /// The locked preview shows no input, so it has no tabs either.
    private var activeTab: InspectorTab { model.preview ? .display : tab }

    private var editingSections: some View {
        VStack(alignment: .leading, spacing: 14) {
            InspectorSummary(sources: sources, model: model)
            if model.isNeverLocked(model.selection) {
                ActionNote(text: "이 프로필의 15번 키는 잠금 중에 표시하거나 실행하지 않습니다. 다른 칸으로 옮길 때 권한을 확인하세요.")
            } else {
                lockSection.disabled(model.readOnly)
            }
            if !model.preview { tabBar }
            ZStack(alignment: .topLeading) {
                InspectorPane(isActive: activeTab == .display) {
                    fold("이름", summary: model.draft.nameSummary, expanded: $showsName) { captionSection }
                    fold("아이콘", summary: iconSummary, expanded: $showsIcon, icon: model.draft.appIcon) {
                        iconSection
                        accentSection
                    }
                    fold("배경", summary: model.draft.backgroundSummary, expanded: $showsBackground) {
                        AppBackgroundEditor(model: model)
                    }
                }
                if !model.preview {
                    InspectorPane(isActive: activeTab == .input) { inputSection }
                }
            }
            .disabled(model.readOnly)
        }
    }

    private var iconSummary: String {
        let draft = model.draft
        let name = IconChoice.all.first { $0.symbol == draft.symbol }?.name ?? draft.symbol
        return draft.iconSummary(symbolName: name)
    }

    private func fold<Content: View>(_ title: String, summary: String, expanded: Binding<Bool>,
                                     icon: AppIcon? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { expanded.wrappedValue.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.caption).frame(width: 12)
                    Text(title).fontWeight(.semibold).fixedSize()
                    Spacer(minLength: 0)
                    if !expanded.wrappedValue {
                        if let icon { Image(nsImage: icon.image).resizable().scaledToFit().frame(width: 20, height: 20) }
                        Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            .multilineTextAlignment(.trailing).help(summary)
                    }
                }
                .padding(.vertical, 4).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(expanded.wrappedValue ? "펼쳐짐" : "접힘, \(summary)")
            InspectorPane(isActive: expanded.wrappedValue) { content().padding(.top, 8) }
        }
    }

    private var tabBar: some View {
        VStack(alignment: .leading, spacing: 7) {
            Picker("편집 항목", selection: $tab) {
                Text("표시").tag(InspectorTab.display)
                Text("입력").tag(InspectorTab.input)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if tab == .display, modeSwitch.isUnfinished(for: model.draft) {
                ActionNote(text: "‘입력’에서 고르던 동작이 아직 할당되지 않았습니다.", color: .orange)
            }
        }
    }

    @ViewBuilder private var lockSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            switch model.draft.kind {
            case .regular:
                Toggle("잠금 중 표시", isOn: $model.draft.visible)
                    .toggleStyle(.switch)
                if model.hidesFormerNavigationKey {
                    ActionNote(text: "일반 키로 바뀌어 잠금 중에는 숨깁니다. 계속 보이려면 켜세요.", color: .orange)
                } else {
                    ActionNote(text: "허용하면 이름과 아이콘이 잠금 중에도 보입니다.")
                }
                if !model.preview, model.draft.visible, model.layout.pages.contains(model.page),
                   !model.layout.lockedPages.contains(model.page) {
                    ActionNote(text: "이 페이지는 잠금 중 숨겨져 있습니다. 저장한 뒤 ‘페이지 관리’에서 ‘잠금 중 표시’를 켜세요.",
                               color: .orange)
                }
            case .folder:
                ActionNote(text: "잠금 중 표시하는 일반 키가 안에 있을 때만 잠금 중에 보입니다.")
            case .previous, .next, .back:
                ActionNote(text: "이동 키는 잠금 중에도 표시됩니다.")
            }
        }
    }

    @ViewBuilder private var inputSection: some View {
        if model.draft.kind == .back {
            Label("상위 폴더로 이동", systemImage: "arrow.uturn.backward")
            ActionNote(text: "폴더의 뒤로 키는 동작을 바꿀 수 없습니다.")
        } else {
            KeyActionsEditor(home: home, sources: sources, model: model, modeSwitch: $modeSwitch, tab: $tab)
        }
    }

    private var captionSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            CaptionField(label: "이름 (선택)", subject: "이름은", prompt: "비우면 이름 없이 표시",
                         accessibilityLabel: "키 이름, 선택 사항",
                         model: model, caption: \.title, scope: modeScope, trimmed: model.draft.trimmedTitle,
                         isOneOfTwo: !model.draft.trimmedSubtitle.isEmpty, focusRequest: nameFocus,
                         onSubmit: submitCaption, onLeave: { link.returnToGrid() })
            CaptionField(label: "둘째 줄 (선택)", subject: "둘째 줄은", prompt: "비우면 한 줄만 표시",
                         accessibilityLabel: "키 이름 둘째 줄, 선택 사항",
                         model: model, caption: \.subtitle, scope: modeScope, trimmed: model.draft.trimmedSubtitle,
                         isOneOfTwo: !model.draft.trimmedTitle.isEmpty,
                         onSubmit: submitCaption, onLeave: { link.returnToGrid() })
        }
    }

    /// Reports like the save button, which also tells why nothing was saved.
    private func submitCaption() { link.request = .save }

    private var iconSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            DisplaySection(home: home, quota: sources.quota, model: model, actionText: actionText)
                .padding(.bottom, 6)
            let fallback = model.draft.display != nil || model.draft.battery?.icon == true
            SectionLabel(text: fallback ? "대체 아이콘" : "아이콘")
            if fallback {
                ActionNote(text: "값을 숨길 때 이 아이콘을 표시합니다.")
            } else if let service = model.draft.effectiveService, service.quotaTarget == nil {
                ActionNote(text: "상태를 표시하는 동안에는 아이콘이나 색이 달라질 수 있습니다.")
            } else if model.draft.symbol.isEmpty {
                ActionNote(text: "아이콘 없이 이름과 둘째 줄만 표시합니다.")
            }
            AppIconEditor(model: model)
            IconGrid(
                selection: model.draft.appIcon == nil ? model.draft.symbol : nil,
                choose: { symbol in
                    let isNew = !model.isSelectionOccupied
                    model.draft.chooseIcon(symbol, isNew: isNew)
                },
                accent: Palette.accent(model.draft.colorIndex),
                // Dynamic information needs an icon to fall back on.
                allowsNone: model.draft.displayInformation == nil
            )
        }
    }

    /// What the key does, shown next to the display choice that leaves it alone.
    private var actionText: String {
        let draft = model.draft
        switch draft.kind {
        case .folder: return "폴더 열기"
        case .previous: return "이전 페이지"
        case .next: return "다음 페이지"
        case .back: return "상위 폴더로 이동"
        case .regular: break
        }
        if draft.inputChoice == .readOnly { return "없음 (읽기 전용)" }
        let tap = draft.action.map { model.summary(of: $0) } ?? "없음"
        if draft.isHoldKey { return "누르는 동안 \(tap)" }
        let usesDefault = model.offersDefaultLong && !draft.suppressDefaultLong
        let long = draft.longAction.map { model.summary(of: $0) } ?? (usesDefault ? "기본 동작" : "없음")
        return "짧게 \(tap) · 길게 \(long)"
    }

    private var accentSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionLabel(text: "강조 색")
            AccentRow(selection: $model.draft.colorIndex)
        }
    }
}

/// Keeps a tab mounted while the other one is shown, so that unfinished input and running checks
/// survive. A hidden tab takes no space, clicks, keyboard focus or shortcuts.
private struct InspectorPane<Content: View>: View {
    let isActive: Bool
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(height: isActive ? nil : 0, alignment: .top)
            // The visible tab keeps some room for focus rings.
            .clipShape(Rectangle().inset(by: isActive ? -8 : 0))
            .opacity(isActive ? 1 : 0)
            .disabled(!isActive)
            .allowsHitTesting(isActive)
            .accessibilityHidden(!isActive)
    }
}

/// Resets per-key view state when another key is selected.
private struct SlotIdentity: Hashable {
    let page: UUID
    let index: Int
    let longPress: Bool
    var mode = KeyInputMode.press
}

private struct PreviewLinks: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionLabel(text: "잠금 중 이동")
            HStack {
                link("짧게 눌러 이동", longPress: false)
                link("길게 눌러 이동", longPress: true)
            }
            .controlSize(.small)
        }
    }

    private func link(_ title: String, longPress: Bool) -> some View {
        Button(title) { model.follow(model.selection, longPress: longPress) }
            .disabled(!model.linkOpens(model.selection, longPress: longPress))
    }
}

// MARK: - Key actions

enum ActionService: Hashable {
    case unassigned, standard, ha, discord, obs, folder, previousPage, nextPage, quota, multi
    case local(LocalKind)
}

extension KeyAction {
    var service: ActionService {
        switch self {
        case .ha, .preset: return .ha
        case .discord: return .discord
        case .obs: return .obs
        case .folder: return .folder
        case .previousPage: return .previousPage
        case .nextPage: return .nextPage
        case .local(let action): return .local(action.kind)
        case .quota: return .quota
        case .multi: return .multi
        }
    }
}

extension EditorModel {
    /// The service the editor of a gesture shows: the one being opened, or else what the key has.
    /// Never one that nobody chose, not even in a climate folder.
    func shownService(longPress: Bool, with modeSwitch: InputModeSwitch) -> ActionService {
        if let pending = modeSwitch.service(longPress: longPress) { return pending }
        if let action = draft.shownAction(longPress: longPress) { return action.service }
        // A new folder key has no folder before it is saved.
        if !longPress && draft.kind == .folder { return .folder }
        return longPress && offersDefaultLong && !draft.suppressDefaultLong ? .standard : .unassigned
    }

    /// Stopping OBS, or the preset folder that `saveDraft` links to a climate key. A climate key
    /// already saved without a long press stays that way, so it has no default to offer.
    var offersDefaultLong: Bool {
        guard let climate = draft.climateBinding else { return draft.hasBuiltInLong }
        guard let entry = selectedEntry, let saved = entry.ha,
              saved.entityID == climate.entityID, saved.serverID == climate.serverID else { return true }
        return entry.longAction != nil || entry.suppressDefaultLong
    }

    func summary(of action: KeyAction) -> String {
        switch action {
        case .ha(let binding): return binding.fixedPowerTitle.map { "Home Assistant \($0)" } ?? "Home Assistant"
        case .preset(let preset): return "프리셋 ‘\(preset.item.title)’"
        case .discord(let binding): return "Discord \(binding.action.title)"
        case .obs(let action): return action.title
        case .folder(let id): return "폴더 ‘\(layout.folderName(id) ?? "없음")’"
        case .previousPage: return "이전 페이지"
        case .nextPage: return "다음 페이지"
        case .local(let action): return action.label
        case .quota(let binding): return binding.target.refreshTitle
        case .multi(let id): return "다중 동작 ‘\(layout.multi(id)?.name ?? "없음")’"
        }
    }
}

/// How a regular key reads a press.
enum KeyInputMode: Hashable, Sendable {
    /// Separate click and long-click actions.
    case press
    /// One temporary Discord action that lasts as long as the press.
    case hold

    var title: String {
        switch self {
        case .press: return "클릭·롱클릭"
        case .hold: return "누르는 동안"
        }
    }

    func allows(_ action: DiscordAction) -> Bool {
        action.temporary == (self == .hold)
    }
}

extension TileDraft {
    /// The mode is never stored; it follows from the action.
    var inputMode: KeyInputMode { isHoldKey ? .hold : .press }
}

/// A mode the user opened before choosing an action for it. The draft stays as it is until then,
/// so switching between modes that run something never changes what the key does to the microphone.
struct InputModeSwitch: Equatable {
    private(set) var requested: InputChoice?
    /// Services whose target is not chosen yet. The current actions stay until then.
    private var tapService: ActionService?
    private var longService: ActionService?
    /// A path still being verified is an incomplete choice, even when replacing an app with another app.
    var localPicks: [Bool: LocalPick] = [:]

    func choice(for draft: TileDraft) -> InputChoice { requested ?? draft.inputChoice }

    func mode(for draft: TileDraft) -> KeyInputMode { choice(for: draft) == .hold ? .hold : .press }

    /// Whether the draft still lacks an action of the opened mode, and so must not be saved.
    /// Clicks may stay empty, but a hold needs its action.
    func isPending(for draft: TileDraft) -> Bool {
        draft.kind != .back && mode(for: draft) != draft.inputMode
    }

    /// `draft` is the one before the switch.
    mutating func request(_ choice: InputChoice, for draft: TileDraft) {
        reset()
        if choice != draft.inputChoice { requested = choice }
    }

    /// Ends the request once the draft fits it. Removing the last action by hand keeps the click
    /// editor open, but reverting or clearing the key does not.
    mutating func settle(from old: InputChoice, to new: InputChoice, isEdited: Bool) {
        if requested == new {
            requested = nil
        } else if requested == nil, old == .press, new == .readOnly, isEdited {
            requested = .press
        }
    }

    func service(longPress: Bool) -> ActionService? { longPress ? longService : tapService }

    mutating func open(_ service: ActionService?, longPress: Bool) {
        localPicks[longPress] = nil
        if longPress { longService = service } else { tapService = service }
    }

    /// Whether a service was opened for this gesture, but the draft has no action of it yet.
    func awaitsTarget(in draft: TileDraft, longPress: Bool) -> Bool {
        guard mode(for: draft) == .press, let service = service(longPress: longPress) else { return false }
        return service != .unassigned && service != draft.shownAction(longPress: longPress)?.service
    }

    func isUnfinished(for draft: TileDraft) -> Bool {
        !localPicks.isEmpty || isPending(for: draft)
            || awaitsTarget(in: draft, longPress: false) || awaitsTarget(in: draft, longPress: true)
    }

    mutating func reset() { self = InputModeSwitch() }
}

private struct KeyActionsEditor: View {
    let home: HomeAssistant
    let sources: PreviewSources
    @ObservedObject var model: EditorModel
    @Binding var modeSwitch: InputModeSwitch
    @Binding var tab: InspectorTab
    /// Set while the user is asked whether to give up the current inputs.
    @State private var asked: InputChange?

    private var choice: InputChoice { modeSwitch.choice(for: model.draft) }
    private var mode: KeyInputMode { modeSwitch.mode(for: model.draft) }
    /// Nil once the key is not the one the question was about anymore.
    private var change: InputChange? { asked.flatMap { model.canConfirm($0) ? $0 : nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            choicePicker
            switch choice {
            case .readOnly:
                EmptyView()
            case .press:
                slot(longPress: false)
                Divider()
                // The draft may still hold a temporary action, which cannot be paired.
                slot(longPress: true).disabled(model.draft.isHoldKey)
                if model.draft.isHoldKey {
                    ActionNote(text: "짧게 누르기 동작이나 ‘없음’을 먼저 고르면 길게 누르기를 할당할 수 있습니다.")
                }
            case .hold:
                slot(longPress: false)
            }
        }
        .confirmationDialog(change?.title ?? "", isPresented: isAsking, titleVisibility: .visible,
                            presenting: change) { change in
            Button("바꾸기", role: .destructive) {
                model.confirmInput(change, with: &modeSwitch, showing: &tab)
                asked = nil
            }
            Button("취소", role: .cancel) { asked = nil }
        } message: { change in
            Text(change.message)
        }
        .onChange(of: change == nil) { _, isOver in
            if isOver { asked = nil }
        }
    }

    private var isAsking: Binding<Bool> {
        Binding(get: { change != nil }, set: { if !$0 { asked = nil } })
    }

    private var choicePicker: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionLabel(text: "입력 방식")
            // Shows the new choice during the question, so that declining visibly moves it back.
            Picker("입력 방식", selection: Binding(get: { change?.choice ?? choice }, set: { choose($0) })) {
                ForEach(InputChoice.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if modeSwitch.isPending(for: model.draft) {
                ActionNote(text: pendingText, color: .orange)
            } else if model.removesSavedInputs {
                ActionNote(text: "저장하면 이 키의 기존 입력이 제거됩니다. 표시 내용은 유지되며, 저장 전에는 ‘되돌리기’로 취소할 수 있습니다.",
                           color: .orange)
            } else if choice == .readOnly {
                ActionNote(text: "표시만 하는 키입니다. 눌러도 아무 동작도 하지 않습니다.")
            }
            if modeSwitch.isUnfinished(for: model.draft) {
                Button("고르던 동작 취소") {
                    modeSwitch = model.openingSwitch
                    model.setIncomplete(false)
                }
                .controlSize(.small)
                .help("새로 고르던 것만 취소하고 현재 입력을 유지합니다.")
            }
        }
    }

    private var pendingText: String {
        let current = model.draft.shownAction(longPress: false).map { "현재 동작(\(model.summary(of: $0)))은 그대로입니다. " } ?? ""
        return "\(current)새 동작을 고르거나 ‘\(model.draft.inputChoice.title)’으로 돌아가야 저장할 수 있습니다."
    }

    private func choose(_ choice: InputChoice) {
        asked = model.requestInput(choice, with: &modeSwitch, showing: &tab)
    }

    private func slot(longPress: Bool) -> some View {
        ActionSlotEditor(home: home, sources: sources, model: model, modeSwitch: $modeSwitch, longPress: longPress, mode: mode,
                         onSwitch: { choose(InputChoice($0)) })
            .id(SlotIdentity(page: model.page, index: model.selection, longPress: longPress, mode: mode))
    }
}

private struct ActionNote: View {
    let text: String
    var color: Color = .secondary

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ActionSlotEditor: View {
    let home: HomeAssistant
    let sources: PreviewSources
    @ObservedObject var model: EditorModel
    @Binding var modeSwitch: InputModeSwitch
    let longPress: Bool
    let mode: KeyInputMode
    let onSwitch: (KeyInputMode) -> Void

    private var action: KeyAction? { model.draft.shownAction(longPress: longPress) }

    private var service: ActionService {
        mode == .hold ? .discord : model.shownService(longPress: longPress, with: modeSwitch)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            SectionLabel(text: mode == .hold ? "누르는 동안" : longPress ? "길게 누르기" : "짧게 누르기")
            ActionSearch(model: model, modeSwitch: $modeSwitch, longPress: longPress, mode: mode)
            picker
            detail
            ActionConnectionLink(service: service, home: home, discord: sources.discord,
                                 obs: sources.obs, quota: sources.quota)
            if !modeSwitch.isUnfinished(for: model.draft), action != nil {
                SuggestedFace(model: model, longPress: longPress)
            }
            if awaitsTarget {
                ActionNote(text: pendingText, color: .orange)
            }
            if longPress { LongPressNotes(model: model, showsTiming: !awaitsTarget) }
        }
        .onChange(of: action) { _, new in
            if new != nil { modeSwitch.open(nil, longPress: longPress) }
        }
    }

    private var awaitsTarget: Bool { modeSwitch.awaitsTarget(in: model.draft, longPress: longPress) }

    private var picker: some View {
        Picker("동작", selection: Binding(get: { service }, set: { choose($0) })) {
            if longPress && model.offersDefaultLong {
                option("기본 동작", .standard)
            }
            option("없음", .unassigned)
            option("Home Assistant", .ha)
            option("Discord", .discord)
            option("OBS", .obs)
            option("ColaDeck 폴더 열기", .folder)
            option("이전 페이지", .previousPage)
            option("다음 페이지", .nextPage)
            ForEach(LocalKind.allCases, id: \.self) { option($0.title, .local($0)) }
            option(QuotaTarget.actionTitle, .quota)
            option("다중 동작", .multi)
        }
    }

    @ViewBuilder private var detail: some View {
        switch service {
        case .ha: HAEditor(model: model, home: home, longPress: longPress)
        case .discord: DiscordEditor(model: model, longPress: longPress, mode: mode, onSwitch: onSwitch)
        case .obs: OBSEditor(model: model, longPress: longPress)
        case .folder: FolderTargetEditor(model: model, longPress: longPress)
        case .local(let kind):
            LocalActionEditor(model: model, kind: kind, longPress: longPress, modeSwitch: $modeSwitch).id(kind)
        case .quota: QuotaEditor(model: model, longPress: longPress)
        case .multi: MultiTargetEditor(model: model, home: home, longPress: longPress)
        case .unassigned, .standard, .previousPage, .nextPage: EmptyView()
        }
    }

    private var pendingText: String {
        if let action {
            return "대상을 고를 때까지 현재 동작(\(model.summary(of: action)))을 유지합니다."
        }
        if longPress && model.offersDefaultLong && !model.draft.suppressDefaultLong {
            return "대상을 고를 때까지 기본 동작을 유지합니다."
        }
        return "대상을 고르면 할당됩니다."
    }

    private func allows(_ service: ActionService) -> Bool {
        mode == .press || service == .discord
    }

    private func option(_ title: String, _ service: ActionService) -> some View {
        Text(title).selectionDisabled(!allows(service)).tag(service)
    }

    private func choose(_ service: ActionService) {
        // A hold key has a single service, so there is nothing else to choose here.
        guard mode == .press, service != self.service else { return }
        if service == .quota { return model.openQuota(longPress: longPress, with: &modeSwitch) }
        model.chooseService(service, longPress: longPress, with: &modeSwitch)
    }
}

/// The long press times of the selected key.
struct LongPressState: Equatable {
    /// What the saved key uses until the change is confirmed. Set only with `needsConfirmation`.
    var previous: PressTiming?
    /// What the key uses once the draft is saved.
    var timing: PressTiming
    /// Saving first asks to move the whole board from its old timing to the common one.
    var needsConfirmation = false
}

extension EditorModel {
    /// Nil if the draft has no long press, including keys that act for as long as they are held.
    var longPressState: LongPressState? {
        let current = self.draft
        guard current.kind == .regular, !current.isHoldKey,
              current.longAction != nil || (offersDefaultLong && !current.suppressDefaultLong) else { return nil }
        let configured = PressTiming.configured(layout.timing, override: current.cancelOverride)
        if layout.usesCommonTiming { return LongPressState(timing: configured) }
        guard isDirty, current.cancelOverride != nil || !longOpensOwnPresets(current) else {
            return LongPressState(timing: Self.legacyTiming(of: current))
        }
        var previous: PressTiming?
        if let entry = selectedEntry, entry.longAction != nil || entry.integratedOBS != nil {
            previous = Self.legacyTiming(of: TileDraft(entry: entry))
        }
        return LongPressState(previous: previous, timing: configured, needsConfirmation: true)
    }

    /// Whether the long press is a default that old boards already had.
    private func longOpensOwnPresets(_ draft: TileDraft) -> Bool {
        guard let action = draft.longAction else { return true }
        guard case .folder(let id) = action, let climate = draft.climateBinding,
              let source = layout.climateSource(id) else { return false }
        return source.serverID == climate.serverID && source.entityID == climate.entityID
    }

    /// Expects a draft with a long press.
    private static func legacyTiming(of draft: TileDraft) -> PressTiming {
        if draft.climateBinding != nil {
            // The default long press of a climate key is a folder, too.
            guard let action = draft.longAction else { return .legacyClimate }
            if case .folder = action { return .legacyClimate }
        }
        return draft.stopsOBSOnLongPress ? .legacyOBS : .legacyCustom
    }
}

extension PressTiming {
    static func inspectorSeconds(_ value: TimeInterval) -> String {
        String(format: "%.2f초", value)
    }

    var inspectorText: String {
        let start = Self.inspectorSeconds(long)
        if actsWhileHeld { return "\(start)가 되면 손을 떼기 전에 실행되며 취소할 수 없습니다." }
        let end = Self.inspectorSeconds(cancel)
        return "\(start) 이상 누르고 \(end)가 되기 전에 떼면 실행됩니다. \(end)부터는 취소됩니다."
    }
}

/// Chooses whether holding on for too long cancels this key, and shows the resulting times.
private struct LongPressTimingEditor: View {
    @ObservedObject var model: EditorModel
    let state: LongPressState

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionLabel(text: "롱클릭 취소")
            Picker("롱클릭 취소", selection: Binding(get: { model.draft.cancelOverride }, set: { choose($0) })) {
                Text("롱클릭 취소 타이밍 기본값 따르기").tag(nil as Bool?)
                Text("이 키는 항상 취소 사용").tag(Optional(true))
                Text("이 키는 취소 사용 안 함").tag(Optional(false))
            }
            .labelsHidden()
            if let previous = state.previous {
                ActionNote(text: "현재(이전 누르기 시간): \(previous.inspectorText)")
            }
            ActionNote(text: timingText, color: state.timing.actsWhileHeld ? .orange : .secondary)
            if state.needsConfirmation {
                ActionNote(text: "저장하면 먼저 비교 화면을 보여 줍니다. 확인하면 이 배치의 모든 키가 공통 롱클릭 타이밍을 씁니다.")
            }
        }
    }

    private var timingText: String {
        if state.needsConfirmation { return "저장 확인 후: \(state.timing.inspectorText)" }
        if model.layout.usesCommonTiming { return state.timing.inspectorText }
        return "이 배치는 이전 누르기 시간을 씁니다. \(state.timing.inspectorText)"
    }

    private func choose(_ value: Bool?) {
        guard !model.readOnly else { return }
        var draft = model.draft
        draft.cancelOverride = value
        model.draft = draft
    }
}

private struct LongPressNotes: View {
    @ObservedObject var model: EditorModel
    /// False while another long action is being chosen, whose timing is not known yet.
    let showsTiming: Bool

    private var isDefault: Bool {
        model.draft.longAction == nil && !model.draft.suppressDefaultLong
    }

    var body: some View {
        if model.draft.stopsOBSOnLongPress {
            obsNote
        } else if isDefault && model.draft.climateBinding != nil && model.offersDefaultLong {
            ActionNote(text: "저장하면 이 에어컨의 프리셋 폴더를 연결합니다. 이 키에 연결된 폴더가 없으면 새로 만듭니다.")
        }
        if showsTiming, let state = model.longPressState {
            LongPressTimingEditor(model: model, state: state)
        }
    }

    @ViewBuilder private var obsNote: some View {
        if isDefault {
            ActionNote(text: "기본 동작은 OBS 종료입니다. 다른 동작이나 ‘없음’으로 바꾸면 이 키로 종료할 수 없습니다.")
        } else {
            ActionNote(text: "OBS 기본 종료 동작을 대체했습니다. 짧게 누르기는 시작과 분할·저장만 하며, 이 키로는 종료할 수 없습니다.",
                       color: .orange)
        }
    }
}

private struct SectionLabel: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}

private struct InspectorSummary: View {
    let sources: PreviewSources
    @ObservedObject var model: EditorModel

    var body: some View {
        HStack(spacing: 12) {
            LiveKey(sources: sources, entry: previewEntry, locked: model.preview, stored: model.isStorage(model.selection)) {
                KeyFace(key: $0, size: 58)
            }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(model.selection + 1)번 키")
                    .font(.system(size: 14, weight: .semibold))
                Text(stateText)
                    .font(.system(size: 11))
                    .foregroundStyle(model.isDirty ? Color.orange : Color.secondary)
            }
            Spacer(minLength: 0)
            if !model.preview {
                Menu { KeyMoveItems(model: model, source: model.selection) } label: {
                    Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(!model.canMoveKey(at: model.selection))
                .help("이 키를 다른 칸으로 옮기거나 자리를 바꿉니다. (격자에서 ⌥방향키, Return으로 확정)")
                .accessibilityLabel("키 옮기기")
            }
        }
    }

    private var previewEntry: Entry? {
        guard model.isSelectionOccupied || model.isDirty else { return nil }
        return model.draft.previewEntry
    }

    private var stateText: String {
        if model.isDirty { return "저장 전 · 종료 시 사라짐" }
        return model.isSelectionOccupied ? (model.preview ? "잠금 중 표시" : "저장됨") : "빈 칸"
    }
}

private struct IconGrid: View {
    let selection: String?
    let choose: (String) -> Void
    let accent: Color
    let allowsNone: Bool

    private var choices: [IconChoice] { (allowsNone ? [IconChoice.noIcon] : []) + IconChoice.all }

    private static let columns: [GridItem] = Array(
        repeating: GridItem(.fixed(32), spacing: 5),
        count: 7
    )

    var body: some View {
        LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 5) {
            ForEach(choices) { choice in
                IconCell(
                    choice: choice,
                    isSelected: selection == choice.symbol,
                    accent: accent
                ) {
                    choose(choice.symbol)
                }
            }
        }
    }
}

private struct IconCell: View {
    let choice: IconChoice
    let isSelected: Bool
    let accent: Color
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Button(action: action) {
            Image(systemName: choice.image)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isSelected ? accent : Color.white.opacity(0.7))
                .frame(width: 32, height: 30)
                .background(shape.fill(Palette.well))
                .overlay(shape.strokeBorder(isSelected ? accent : Palette.hairline, lineWidth: isSelected ? 1.5 : 1))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help(choice.name)
        .accessibilityLabel(choice.name)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

private struct AccentRow: View {
    @Binding var selection: Int

    var body: some View {
        HStack(spacing: 10) {
            ForEach(0..<DeckSpec.colorCount, id: \.self) { index in
                swatch(index)
            }
        }
    }

    private func swatch(_ index: Int) -> some View {
        let isSelected = selection == index
        let name = Palette.accentNames[index]
        return Button {
            selection = index
        } label: {
            Circle()
                .fill(Palette.accent(index))
                .frame(width: 20, height: 20)
                .padding(4)
                .overlay(
                    Circle().strokeBorder(isSelected ? Color.white : Color.clear, lineWidth: 2)
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

private struct InspectorActions: View {
    @ObservedObject var model: EditorModel
    @Binding var modeSwitch: InputModeSwitch
    @Binding var link: GridLink
    @State private var confirmingClear = false
    /// The grid asked, so it gets the focus back even if nothing is cleared.
    @State private var clearsFromGrid = false
    @FocusState private var focusedButton: GridLink.Request?

    private static let targetText = "‘입력’ 탭 · 고르던 동작의 대상을 정하거나 ‘고르던 동작 취소’를 눌러야 저장할 수 있습니다."

    private var awaitsAction: Bool { modeSwitch.isPending(for: model.draft) }
    private var isUnfinished: Bool { modeSwitch.isUnfinished(for: model.draft) }
    /// Saving the other changes would silently drop the selection.
    private var needsTarget: Bool { isUnfinished && !awaitsAction && model.isDirty }
    private var block: SaveBlock? { model.saveBlock(awaitsAction: awaitsAction, awaitsTarget: isUnfinished) }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if needsTarget {
                    ActionNote(text: Self.targetText, color: .orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if let block {
                    SaveBlockNote(block: block)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            buttons(needsTarget ? Self.targetText : block?.text)
        }
        .onChange(of: link.request) {
            guard let request = link.request, request != .edit else { return }
            link.request = nil
            // Another key may have been selected with the request, which settles the mode switch first.
            Task { @MainActor in
                clearsFromGrid = request == .clear && model.canClear
                perform(request)
            }
        }
        .onChange(of: confirmingClear) {
            guard !confirmingClear, clearsFromGrid else { return }
            clearsFromGrid = false
            link.returnToGrid()
        }
    }

    /// Does the same for the buttons, the grid and VoiceOver, and says once what came of it.
    private func perform(_ request: GridLink.Request) {
        // The button is about to be disabled, which would leave the focus nowhere.
        let hadFocus = focusedButton != nil
        switch request {
        case .edit:
            return
        case .clear:
            if let reason = model.clearBlock { GridVoice.refuse(reason) } else { confirmingClear = true }
            return
        case .save:
            guard model.canSave, !isUnfinished else {
                if needsTarget { return GridVoice.refuse(Self.targetText) }
                let reason = block ?? .unchanged
                // Return in an unchanged text field is no mistake.
                return reason.isNeutral ? GridVoice.say(reason.text) : GridVoice.refuse(reason.text)
            }
            if let result = model.saveReport() { GridVoice.say(result) }
        case .revert:
            guard model.isDirty || isUnfinished else { return GridVoice.refuse("되돌릴 변경이 없습니다.") }
            modeSwitch.reset()
            model.setIncomplete(false)
            let result = model.revertReport()
            modeSwitch = model.openingSwitch
            GridVoice.say(result)
        }
        if hadFocus { link.returnToGrid() }
    }

    private func buttons(_ reason: String?) -> some View {
        HStack(spacing: 8) {
            Button("비우기", role: .destructive) { perform(.clear) }
            .focused($focusedButton, equals: .clear)
            .confirmationDialog("\(model.selection + 1)번 키와 저장하지 않은 편집 내용을 지울까요?",
                                isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("키 비우기", role: .destructive) {
                    modeSwitch.reset()
                    model.setIncomplete(false)
                    GridVoice.say(model.clearReport())
                    link.returnToGrid()
                }
                Button("취소", role: .cancel) {}
            }
            .disabled(!model.canClear)
            .help("이 키를 배치에서 지웁니다. (격자에서 Delete)")
            .accessibilityHint(model.clearBlock ?? "")

            Button("되돌리기") { perform(.revert) }
            .focused($focusedButton, equals: .revert)
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(!model.isDirty && !isUnfinished)
            .help("저장하지 않은 변경을 취소합니다. (⌥⌘R)")

            Spacer(minLength: 0)

            Button(model.isSelectionOccupied ? "저장" : "추가") { perform(.save) }
            .focused($focusedButton, equals: .save)
            .buttonStyle(.borderedProminent)
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!model.canSave || isUnfinished)
            .help(reason ?? "변경을 파일에 저장합니다. (⌘S)")
            .accessibilityHint(reason ?? "")
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }
}

// MARK: - Status bar

private struct StatusBar: View {
    @ObservedObject var model: EditorModel
    let session: EditorSession

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: iconName)
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)
            Text(model.status.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(model.status.text)
            if model.isProtected && model.diagnostic == nil {
                Button("편집 취소 후 다시 불러오기") { session.requestReload(of: model) }
                .controlSize(.small)
            }
            Spacer(minLength: 12)
            if model.diagnostic == nil {
                Text(model.occupancyText)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 18)
        .frame(height: 32)
    }

    private var iconName: String {
        switch model.status.kind {
        case .info: return "info.circle"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.circle.fill"
        case .failure: return "exclamationmark.triangle.fill"
        }
    }

    private var iconColor: Color {
        switch model.status.kind {
        case .info: return Color.secondary
        case .success: return Color.green
        case .warning: return Color.orange
        case .failure: return Color.red
        }
    }
}

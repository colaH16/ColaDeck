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

// MARK: - Editor

struct Editor: View {
    @ObservedObject var model: EditorModel

    @ObservedObject var device: DeckController

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(model: model, device: device)
            if let diagnostic = model.diagnostic {
                Divider()
                BoardFailureView(model: model, diagnostic: diagnostic)
            } else {
                board
            }
            Divider()
            StatusBar(model: model)
        }
        .background(Palette.window)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private var board: some View {
        if model.editingPresets {
            HStack {
                Button { model.endPresets() } label: { Label("배치로 돌아가기", systemImage: "chevron.left") }
                Text(model.draft.title).fontWeight(.semibold).lineLimit(1)
                Text("길게 누르기 · 프리셋 편집").foregroundStyle(.secondary)
                Spacer()
                Text("\(model.draft.ha?.presets.compactMap { $0 }.count ?? 0)/6개 할당")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18).frame(height: 48)
        } else {
            PageControls(model: model)
        }
        Divider()
        HStack(spacing: 0) {
            DeckPreview(model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            InspectorView(home: device.home, model: model)
                .frame(width: 288)
                .frame(maxHeight: .infinity)
        }
    }
}

// MARK: - Header

private struct EditorHeader: View {
    @State private var showingOBS = false
    @State private var showingDiscord = false
    @State private var showingHA = false
    @State private var showingStartup = false
    @ObservedObject var model: EditorModel
    @ObservedObject var device: DeckController

    var body: some View {
        HStack(spacing: 12) {
            Label("ColaDeck", systemImage: "square.grid.3x3.fill")
                .font(.system(size: 16, weight: .semibold))
            Divider().frame(height: 16)
            Text(device.status)
                .foregroundStyle(device.status == StartupPolicy.elgatoNotice ? Color.orange : Color.secondary)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .layoutPriority(1)
                .help(device.status)
            if let key = device.pressed.min() {
                Text("\(key + 1)번 눌림").foregroundStyle(.cyan)
            }
            Button(device.isConnected ? "USB 반납" : "MK.2 연결") { device.toggle(editor: model) }
                .disabled(device.stopping || (!device.isConnected && model.diagnostic != nil))
                .help("연결하면 실제 기기에 저장된 배치를 표시합니다. 할당한 키로 실제 가전과 Discord 마이크, OBS 녹화를 제어합니다.")
            Spacer()
            Button("OBS") { showingOBS = true }
                .sheet(isPresented: $showingOBS) { OBSSettings(obs: device.obs) }
            Button { showingDiscord = true } label: { Text("Discord") }
                .sheet(isPresented: $showingDiscord) { DiscordSettings(discord: device.discord) }
            Button { showingStartup = true } label: { Label("시작 설정", systemImage: "gearshape") }
                .sheet(isPresented: $showingStartup) { StartupSettings() }
            Button { showingHA = true } label: { Label("HA 설정", systemImage: "house") }
                .sheet(isPresented: $showingHA) { HASettings(home: device.home) }
            Picker("보기", selection: $model.activeProfile) {
                Text("배치 편집").tag(Profile.normal)
                Text("잠금 미리보기").tag(Profile.locked)
            }
            .disabled(model.editingPresets || model.diagnostic != nil)
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 210)
        }
        .padding(.horizontal, 18)
        .frame(height: 54)
    }
}

private struct PageControls: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        HStack(spacing: 10) {
            Button { if let parent = model.layout.parent(of: model.page) { model.navigate(to: parent) } }
                label: { Image(systemName: "chevron.left") }
                .disabled(model.layout.parent(of: model.page) == nil)
                .help("상위 페이지로")
            Menu(model.pageLabel) {
                ForEach(model.layout.pages, id: \.self) { id in
                    Button(name(id)) { model.navigate(to: id) }
                }
            }
            .frame(width: 135)
            Button { model.addPage() } label: { Label("페이지 추가", systemImage: "plus") }
                .disabled(model.readOnly)
            Spacer()
            startPicker(locked: true)
            startPicker(locked: false)
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 12)
    }

    private func name(_ id: UUID) -> String {
        "페이지 \((model.layout.pages.firstIndex(of: id) ?? 0) + 1)"
    }

    private func startPicker(locked: Bool) -> some View {
        Picker(locked ? "잠글 때" : "잠금 해제 시", selection: Binding(
            get: { locked ? model.layout.lockedStart : model.layout.normalStart },
            set: { model.setStart($0, locked: locked) }
        )) {
            ForEach(model.layout.pages, id: \.self) { id in Text(name(id)).tag(id) }
        }
        .frame(width: 178)
        .disabled(model.readOnly)
    }
}

// MARK: - Deck preview

private struct DeckMetrics {
    let key: CGFloat
    let gap: CGFloat = 14
    let inset: CGFloat = 22

    init(size: CGSize) {
        let columns = CGFloat(DeckSpec.columns)
        let rows = CGFloat(DeckSpec.rows)
        let usableWidth: CGFloat = size.width - inset * 2 - gap * (columns - 1)
        let usableHeight: CGFloat = size.height - inset * 2 - gap * (rows - 1)
        let fitted: CGFloat = min(usableWidth / columns, usableHeight / rows)
        key = max(48, min(120, fitted.rounded(.down)))
    }
}

private struct DeckPreview: View {
    @ObservedObject var model: EditorModel
    @State private var dropTarget: Int?
    @FocusState private var isGridFocused: Bool

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { proxy in
                panel(DeckMetrics(size: proxy.size))
                    .frame(width: proxy.size.width, height: proxy.size.height)
            }
            Text(model.editingPresets ? "프리셋을 끌어 이동하거나 서로 바꾸세요. 왼쪽 위는 뒤로 가기입니다." : model.preview ? "실제 잠금 화면 미리보기 · 이동 키를 눌러 탐색하세요." : "키를 빈칸으로 끌어 이동하세요. 저장한 배치는 연결된 기기에 반영됩니다.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(22)
    }

    private func panel(_ metrics: DeckMetrics) -> some View {
        VStack(spacing: metrics.gap) {
            ForEach(0..<DeckSpec.rows, id: \.self) { row in
                HStack(spacing: metrics.gap) {
                    ForEach(0..<DeckSpec.columns, id: \.self) { column in
                        slot(row * DeckSpec.columns + column, size: metrics.key)
                    }
                }
            }
        }
        .padding(metrics.inset)
        .background(PanelBackground(isFocused: isGridFocused))
        .focusable()
        .focusEffectDisabled()
        .focused($isGridFocused)
        .onMoveCommand { direction in
            model.moveSelection(direction)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("키 배치 미리보기")
    }

    private func slot(_ index: Int, size: CGFloat) -> some View {
        let presets = model.editingPresets
        let tile = presets ? model.presetTiles[index] : model.tile(at: index)
        return SlotView(
            index: index,
            tile: tile,
            size: size,
            isSelected: !presets && model.selection == index && !model.preview,
            blank: model.preview && tile == nil,
            isDropTarget: dropTarget == index,
            canExchange: presets && index != 0,
            hasDraft: !presets && model.hasDraft(at: index),
            canDrag: !model.readOnly && (!presets || index != 0),
            payload: presets ? model.presetPayload(index) : model.dragPayload(for: index),
            onSelect: {
                isGridFocused = true
                if presets {
                    if index == 0 { model.endPresets() }
                    return
                }
                model.select(index)
                if model.preview { model.follow(index) }
            }
        )
        .dropDestination(for: String.self) { items, _ in
            presets ? model.dropPreset(items, at: index) : model.acceptDrop(items, at: index)
        } isTargeted: { targeted in
            if targeted {
                dropTarget = index
            } else if dropTarget == index {
                dropTarget = nil
            }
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

private struct SlotView: View {
    let index: Int
    let tile: Tile?
    let size: CGFloat
    let isSelected: Bool
    let blank: Bool
    let isDropTarget: Bool
    let canExchange: Bool
    let hasDraft: Bool
    let canDrag: Bool
    let payload: String
    let onSelect: () -> Void

    var body: some View {
        draggableFace
            .overlay(ring)
            .overlay(alignment: .topTrailing) { draftDot }
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)
            .help(helpText)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(index + 1)번 키")
            .accessibilityValue(accessibilityText)
            .accessibilityAddTraits(traits)
            .accessibilityAction { onSelect() }
    }

    @ViewBuilder
    private var draggableFace: some View {
        if blank {
            RoundedRectangle(cornerRadius: size * 0.2).fill(.black)
                .frame(width: size, height: size)
        } else if let tile, canDrag {
            KeyFace(tile: tile, size: size)
                .contentShape(Rectangle())
                .draggable(payload) {
                    KeyFace(tile: tile, size: size)
                }
        } else {
            KeyFace(tile: tile, size: size)
        }
    }

    private var ring: some View {
        RoundedRectangle(cornerRadius: size * 0.2 + 4, style: .continuous)
            .strokeBorder(ringColor, lineWidth: 2)
            .padding(-4)
            .allowsHitTesting(false)
    }

    private var ringColor: Color {
        if isDropTarget && canDrag {
            return canExchange || (tile == nil && !hasDraft) ? Color.green : Color.red
        }
        return isSelected ? Color.white.opacity(0.9) : Color.clear
    }

    @ViewBuilder
    private var draftDot: some View {
        if hasDraft {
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
        tile?.title ?? "빈 칸"
    }

    private var accessibilityText: String {
        let base = helpText
        return hasDraft ? "\(base), 저장 안 된 변경 있음" : base
    }
}

private struct KeyFace: View {
    let tile: Tile?
    let size: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.2, style: .continuous)
        ZStack {
            if let tile {
                filledBackground(shape)
                content(tile)
            } else {
                shape.fill(Color.white.opacity(0.025))
                shape.strokeBorder(Palette.hairline, lineWidth: 1)
                Image(systemName: "plus")
                    .font(.system(size: size * 0.18, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.22))
            }
        }
        .frame(width: size, height: size)
    }

    private func filledBackground(_ shape: RoundedRectangle) -> some View {
        let gradient = LinearGradient(
            colors: [Palette.keyTop, Palette.keyBottom],
            startPoint: .top,
            endPoint: .bottom
        )
        return shape
            .fill(gradient)
            .overlay(shape.strokeBorder(Color.white.opacity(0.13), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 3, x: 0, y: 2)
    }

    private func content(_ tile: Tile) -> some View {
        VStack(spacing: size * 0.07) {
            Image(systemName: tile.symbol)
                .font(.system(size: size * 0.32, weight: .semibold))
                .foregroundStyle(Palette.accent(tile.colorIndex))
                .frame(width: size * 0.7, height: size * 0.42)
            Text(tile.title)
                .font(.system(size: max(9, size * 0.125), weight: .medium))
                .foregroundStyle(Color.white.opacity(0.88))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .truncationMode(.tail)
                .frame(width: size * 0.84)
        }
    }
}

// MARK: - Inspector

private struct InspectorView: View {
    @ObservedObject var home: HomeAssistant
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 18) {
                    if !model.editingPresets {
                        InspectorSummary(model: model)
                        keyType
                    }
                    if model.draft.kind == .regular && !model.preview {
                        if model.draft.ha == nil && model.draft.discord == nil {
                            OBSEditor(model: model)
                        }
                        if model.draft.obs == nil {
                            if model.draft.ha == nil { DiscordEditor(model: model) }
                            if model.draft.discord == nil { HAEditor(model: model, home: home) }
                        }
                    }
                    if !model.editingPresets {
                        titleSection
                        iconSection
                        accentSection
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(model.readOnly)
            Divider()
            InspectorActions(model: model)
        }
        .background(Palette.sidebar)
    }

    @ViewBuilder private var keyType: some View {
        VStack(alignment: .leading, spacing: 9) {
            if model.selectedEntry?.kind == .back {
                Label("상위 폴더로 이동", systemImage: "arrow.uturn.backward")
            } else {
                Picker("키 유형", selection: Binding(get: { model.draft.kind }, set: model.chooseKind)) {
                    Text("일반 키").tag(KeyKind.regular)
                    Text("폴더").tag(KeyKind.folder)
                    Text("이전 페이지").tag(KeyKind.previous)
                    Text("다음 페이지").tag(KeyKind.next)
                }
            }
            switch model.draft.kind {
            case .regular:
                Toggle("잠금 중 표시", isOn: $model.draft.visible)
                    .toggleStyle(.switch)
                Text("허용하면 이름과 아이콘이 잠금 중에도 보입니다.")
                    .font(.caption).foregroundStyle(.secondary)
            case .folder:
                if model.selectedEntry?.kind == .folder {
                    Button("폴더 열기") { model.follow(model.selection) }
                }
                Text("잠금 중 표시하는 일반 키가 안에 있을 때만 보입니다.")
                    .font(.caption).foregroundStyle(.secondary)
            default:
                Text("이동 키는 잠금 중에도 표시됩니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var titleSection: some View {
        let count = model.draft.trimmedTitle.count
        let isTooLong = count > DeckSpec.maxTitleLength || model.draft.trimmedTitle.utf8.count > Tile.maxTitleBytes
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                SectionLabel(text: "이름")
                Spacer()
                Text("\(count)/\(DeckSpec.maxTitleLength)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(isTooLong ? Color.red : Color.secondary)
            }
            TextField("키 이름", text: $model.draft.title)
                .textFieldStyle(.roundedBorder)
                .onSubmit { model.saveDraft() }
                .accessibilityLabel("키 이름")
            if isTooLong {
                Text("이름은 \(DeckSpec.maxTitleLength)자, \(Tile.maxTitleBytes)바이트까지 쓸 수 있습니다.")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.red)
            }
        }
    }

    private var iconSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionLabel(text: "아이콘")
            IconGrid(
                selection: $model.draft.symbol,
                accent: Palette.accent(model.draft.colorIndex)
            )
        }
    }

    private var accentSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionLabel(text: "강조 색")
            AccentRow(selection: $model.draft.colorIndex)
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
    @ObservedObject var model: EditorModel

    var body: some View {
        HStack(spacing: 12) {
            KeyFace(tile: previewTile, size: 58)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(model.selection + 1)번 키")
                    .font(.system(size: 14, weight: .semibold))
                Text(stateText)
                    .font(.system(size: 11))
                    .foregroundStyle(model.isDirty ? Color.orange : Color.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var previewTile: Tile? {
        guard model.isSelectionOccupied || model.isDirty else { return nil }
        let draft = model.draft
        return Tile(
            title: draft.trimmedTitle,
            symbol: draft.symbol,
            colorIndex: draft.colorIndex
        )
    }

    private var stateText: String {
        if model.isDirty { return "저장 전 · 종료 시 사라짐" }
        return model.isSelectionOccupied ? (model.preview ? "잠금 중 표시" : "저장됨") : "빈 칸"
    }
}

private struct IconGrid: View {
    @Binding var selection: String
    let accent: Color

    private static let columns: [GridItem] = Array(
        repeating: GridItem(.fixed(32), spacing: 5),
        count: 7
    )

    var body: some View {
        LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 5) {
            ForEach(IconChoice.all) { choice in
                IconCell(
                    choice: choice,
                    isSelected: selection == choice.symbol,
                    accent: accent
                ) {
                    selection = choice.symbol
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
            Image(systemName: choice.symbol)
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
    @State private var confirmingClear = false

    var body: some View {
        HStack(spacing: 8) {
            Button("비우기", role: .destructive) {
                confirmingClear = true
            }
            .confirmationDialog("선택한 키와 저장하지 않은 편집 내용을 지울까요?",
                                isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("키 비우기", role: .destructive) { model.clearSelection() }
                Button("취소", role: .cancel) {}
            }
            .disabled(!model.canClear)
            .help("이 키를 배치에서 지웁니다.")

            Button("되돌리기") {
                model.revertDraft()
            }
            .disabled(!model.isDirty)
            .help("저장하지 않은 변경을 취소합니다.")

            Spacer(minLength: 0)

            Button(model.isSelectionOccupied ? "저장" : "추가") {
                model.saveDraft()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!model.canSave)
            .help("변경을 파일에 저장합니다. (⌘S)")
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }
}

// MARK: - Status bar

private struct StatusBar: View {
    @ObservedObject var model: EditorModel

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
                Button("편집 취소 후 다시 불러오기") {
                    model.reload()
                }
                .controlSize(.small)
            }
            Spacer(minLength: 12)
            if model.diagnostic == nil {
                Text(model.editingPresets ? "프리셋 편집" : "\(model.occupiedCount)/\(DeckSpec.slotCount)칸 사용")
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

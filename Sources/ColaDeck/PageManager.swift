import Accessibility
import DeckCore
import SwiftUI

// MARK: - Plan

/// Where the previous and next page keys lead from a page.
struct PageRoute: Equatable {
    let previous: UUID
    let next: UUID
}

/// Warnings about moving between pages. None of them blocks an edit.
enum PageNote: Hashable {
    case noExit, noLockedExit, unreachable

    var text: String {
        switch self {
        case .noExit: "일반: 다른 페이지로 가는 키가 없습니다."
        case .noLockedExit: "잠금: 다른 페이지로 가는 키가 없어 이 페이지에 머뭅니다."
        case .unreachable: "잠금 시작 페이지에서 올 수 없어 잠금 중에는 나타나지 않습니다."
        }
    }
}

/// What the page manager shows about a board. It only reads boards.
enum PagePlan {
    /// The pages that can be shown while locked, in page order.
    static func eligible(in board: Board) -> [UUID] {
        board.lockedPages.filter { board.lockableKeyCount($0) > 0 }
    }

    /// Nil if the page is hidden while locked, or if there is no other page to go to.
    static func route(of id: UUID, in board: Board, locked: Bool) -> PageRoute? {
        let ring = locked ? eligible(in: board) : board.pages
        guard ring.count > 1, let index = ring.firstIndex(of: id) else { return nil }
        return PageRoute(previous: ring[(index + ring.count - 1) % ring.count], next: ring[(index + 1) % ring.count])
    }

    static func notes(for id: UUID, in board: Board) -> [PageNote] {
        var notes: [PageNote] = []
        if board.pages.count > 1, !board.hasPageExit(id, locked: false) { notes.append(.noExit) }
        guard board.activeLockedStart != nil, eligible(in: board).contains(id) else { return notes }
        if !board.reachableLockedPages.contains(id) {
            notes.append(.unreachable)
        } else if route(of: id, in: board, locked: true) != nil, !board.hasPageExit(id, locked: true) {
            notes.append(.noLockedExit)
        }
        return notes
    }

    /// Without a key to show, a page can only be switched off.
    static func canSwitchLock(_ id: UUID, in board: Board) -> Bool {
        board.lockableKeyCount(id) > 0 || board.lockedPages.contains(id)
    }

    /// The final index of a dragged row. A list reports the gap it was dropped into, before it is removed.
    static func finalIndex(from source: Int, toGap gap: Int) -> Int {
        gap > source ? gap - 1 : gap
    }
}

extension EditorModel {
    static let allHidden = "모두 숨김"

    /// Whether the locked preview has nothing to show, and so must not name any page either.
    var isBlackout: Bool { preview && layout.activeLockedStart == nil }

    /// The pages offered for jumping. The locked preview offers only what the device could reach.
    var menuPages: [UUID] {
        guard preview else { return layout.pages }
        guard !isBlackout else { return [] }
        let reachable = layout.reachableLockedPages
        return layout.pages.filter(reachable.contains)
    }

    var pageMenuTitle: String { isBlackout ? Self.allHidden : pageLabel }
}

// MARK: - Start pages

/// Chooses the page shown after unlocking, or the one shown while locked, which may be none.
struct StartPagePicker: View {
    @ObservedObject var model: EditorModel
    let locked: Bool

    var body: some View {
        Group {
            if locked { lockedPicker } else { normalPicker }
        }
        .disabled(model.readOnly)
    }

    private var normalPicker: some View {
        Picker("잠금 해제 시", selection: Binding(
            get: { model.layout.normalStart },
            set: { id in
                guard id != model.layout.normalStart else { return }
                model.setStart(id, locked: false)
                Spoken.status(of: model)
            }
        )) {
            ForEach(model.layout.pages, id: \.self) { id in Text(model.label(for: id)).tag(id) }
        }
        .accessibilityIdentifier("page.start.normal")
    }

    private var lockedPicker: some View {
        Picker("잠글 때", selection: Binding(
            get: { model.layout.activeLockedStart },
            set: { id in
                guard id != model.layout.activeLockedStart else { return }
                model.setLockedStart(id)
                Spoken.status(of: model)
            }
        )) {
            Text(EditorModel.allHidden).tag(nil as UUID?)
            ForEach(PagePlan.eligible(in: model.layout), id: \.self) { id in
                Text(model.label(for: id)).tag(Optional(id))
            }
        }
        .help("‘잠금 중 표시’를 켠 페이지만 고를 수 있습니다.")
        .accessibilityIdentifier("page.start.locked")
    }
}

// MARK: - Manager

private struct Note: View {
    let text: String
    var color: Color = .secondary

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct PageManager: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var selection: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            starts
            HStack(spacing: 14) {
                VStack(spacing: 8) {
                    list
                    listButtons
                }
                .frame(width: 270)
                Divider()
                detail
            }
            Note(text: "이 버전의 배치(v6)는 이전 ColaDeck에서 열 수 없습니다. 변환 전 백업에는 변환 뒤의 편집이 들어 있지 않습니다.")
            Text(model.status.text)
                .font(.caption)
                .foregroundStyle(model.status.kind == .failure ? Color.red : Color.secondary)
                .lineLimit(2)
                .help(model.status.text)
        }
        .padding(20)
        .frame(width: 720, height: 560)
        .onAppear {
            if selection == nil { selection = pages.contains(model.page) ? model.page : model.layout.normalStart }
        }
    }

    private var pages: [UUID] { model.layout.pages }

    private var selectedIndex: Int? { selection.flatMap { pages.firstIndex(of: $0) } }

    private var header: some View {
        HStack {
            Text("페이지 관리").font(.title2.bold())
            Spacer()
            Button(action: add) { Label("페이지 추가", systemImage: "plus") }
                .disabled(model.readOnly)
                .help("새 페이지는 잠금 중 숨겨집니다.")
                .accessibilityIdentifier("page.add")
            Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    private var starts: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 16) {
                StartPagePicker(model: model, locked: true)
                StartPagePicker(model: model, locked: false)
            }
            if model.layout.activeLockedStart == nil {
                Note(text: PagePlan.eligible(in: model.layout).isEmpty
                     ? "잠금 중에는 모든 키가 꺼집니다. 페이지의 ‘잠금 중 표시’를 켜면 그 페이지로 시작합니다."
                     : "잠금 중에는 모든 키가 꺼집니다. ‘잠글 때’에서 시작 페이지를 고르거나 ‘모두 숨김’으로 두세요.",
                     color: .orange)
            }
        }
    }

    private var list: some View {
        List(selection: $selection) {
            ForEach(pages, id: \.self) { id in
                PageRow(model: model, id: id)
                    .tag(id)
                    .accessibilityActions {
                        if !model.readOnly {
                            if id != pages.first { Button("위로 이동") { move(id, by: -1) } }
                            if id != pages.last { Button("아래로 이동") { move(id, by: 1) } }
                        }
                        Button("이 페이지 열기") { open(id) }
                    }
            }
            .onMove(perform: drop)
            .moveDisabled(model.readOnly)
        }
        .accessibilityLabel("페이지 순서")
        .accessibilityIdentifier("page.list")
    }

    private var listButtons: some View {
        HStack(spacing: 6) {
            Button { moveSelection(by: -1) } label: { Image(systemName: "arrow.up") }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(model.readOnly || (selectedIndex ?? 0) == 0)
                .help("위로 이동 (⌥⌘↑)")
                .accessibilityLabel("위로 이동")
                .accessibilityIdentifier("page.moveUp")
            Button { moveSelection(by: 1) } label: { Image(systemName: "arrow.down") }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(model.readOnly || (selectedIndex ?? pages.count) >= pages.count - 1)
                .help("아래로 이동 (⌥⌘↓)")
                .accessibilityLabel("아래로 이동")
                .accessibilityIdentifier("page.moveDown")
            Note(text: "끌어서도 옮길 수 있습니다.")
            Spacer(minLength: 0)
        }
        .controlSize(.small)
    }

    @ViewBuilder private var detail: some View {
        if let selection, pages.contains(selection) {
            ScrollView(.vertical) {
                PageDetail(model: model, id: selection, onOpen: { open(selection) }, onDelete: delete)
                    .id(selection)
                    .padding(.trailing, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("페이지를 고르세요", systemImage: "rectangle.stack")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Actions

    private func add() {
        let before = Set(pages)
        model.addPage()
        if let added = pages.first(where: { !before.contains($0) }) {
            selection = added
            Spoken.say("‘\(model.label(for: added))’ 페이지를 추가했습니다.")
        } else {
            Spoken.status(of: model)
        }
    }

    private func open(_ id: UUID) {
        model.navigate(to: id)
        dismiss()
    }

    private func drop(_ sources: IndexSet, _ gap: Int) {
        guard sources.count == 1, let source = sources.first, pages.indices.contains(source) else { return }
        move(pages[source], to: PagePlan.finalIndex(from: source, toGap: gap))
    }

    private func moveSelection(by offset: Int) {
        if let selection { move(selection, by: offset) }
    }

    private func move(_ id: UUID, by offset: Int) {
        guard let index = pages.firstIndex(of: id) else { return }
        move(id, to: index + offset)
    }

    private func move(_ id: UUID, to index: Int) {
        guard pages.indices.contains(index), pages[index] != id else { return }
        selection = id
        let moved = model.movePage(id, to: index)
        let text = moved ? "\(model.label(for: id)), \(pages.count)개 중 \(index + 1)번째" : model.status.text
        AccessibilityNotification.Announcement(text).post()
    }

    private func delete(_ deletion: PageDeletion) {
        let index = pages.firstIndex(of: deletion.id) ?? 0
        if model.deletePage(deletion.id, expected: deletion.board), !pages.isEmpty {
            selection = pages[min(index, pages.count - 1)]
        }
        AccessibilityNotification.Announcement(model.status.text).post()
    }
}

private struct PageRow: View {
    @ObservedObject var model: EditorModel
    let id: UUID

    private var badges: [(symbol: String, name: String)] {
        let board = model.layout
        var badges: [(symbol: String, name: String)] = []
        if board.normalStart == id { badges.append(("house.fill", "잠금 해제 시 시작")) }
        if board.activeLockedStart == id {
            badges.append(("lock.fill", "잠금 시작"))
        } else if board.lockedPages.contains(id) {
            badges.append(("eye", "잠금 중 표시"))
        }
        return badges
    }

    var body: some View {
        let badges = self.badges
        let number = (model.layout.pages.firstIndex(of: id) ?? 0) + 1
        HStack(spacing: 8) {
            Text("\(number)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 20, alignment: .trailing)
            Text(model.label(for: id)).lineLimit(1).help(model.label(for: id))
            Spacer(minLength: 4)
            ForEach(badges, id: \.symbol) { badge in
                Image(systemName: badge.symbol)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(badge.name)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.label(for: id))
        .accessibilityValue((["\(number)번째"] + badges.map(\.name)).joined(separator: ", "))
    }
}

/// A deletion waiting for confirmation, and the board it was asked for.
private struct PageDeletion {
    let id: UUID
    let name: String
    let keys: Int
    let board: Board

    var message: String {
        let content = keys == 0 ? "빈 페이지입니다." : "안의 키 \(keys)개도 함께 지워집니다."
        return "\(content) 폴더와 다중 동작은 남습니다."
    }
}

private struct PageDetail: View {
    @ObservedObject var model: EditorModel
    let id: UUID
    let onOpen: () -> Void
    let onDelete: (PageDeletion) -> Void
    @State private var renaming = false
    @State private var name = ""
    @State private var hidingStart = false
    @State private var deletion: PageDeletion?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            title
            routes
            Divider()
            lockSwitch
            Divider()
            deleteSection
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .alert("페이지 이름", isPresented: $renaming) {
            TextField("페이지 이름", text: $name)
            Button("변경") { rename(to: name.trimmingCharacters(in: .whitespacesAndNewlines)) }
            Button("취소", role: .cancel) {}
        } message: {
            Text("비우면 순서 번호로 표시합니다.")
        }
        .confirmationDialog("‘\(deletion?.name ?? "")’ 페이지를 삭제할까요?", isPresented: isDeleting,
                            titleVisibility: .visible, presenting: deletion) { deletion in
            Button("페이지 삭제", role: .destructive) { onDelete(deletion) }
            Button("취소", role: .cancel) {}
        } message: { deletion in
            Text(deletion.message)
        }
        .sheet(isPresented: $hidingStart) { HideStartSheet(model: model, id: id) }
    }

    private var isDeleting: Binding<Bool> {
        Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } })
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.label(for: id)).font(.headline).lineLimit(2)
            HStack(spacing: 6) {
                Button("열기", action: onOpen)
                    .help("이 페이지를 편집합니다.")
                    .accessibilityIdentifier("page.open")
                Button("이름 변경…") {
                    name = model.layout.pageName(id) ?? ""
                    renaming = true
                }
                .disabled(model.readOnly)
                .accessibilityIdentifier("page.rename")
                Button("이름 지우기") { rename(to: "") }
                    .disabled(model.readOnly || model.layout.pageName(id) == nil)
                    .accessibilityIdentifier("page.clearName")
            }
            .controlSize(.small)
        }
    }

    private var routes: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("이전·다음 페이지").font(.caption.bold()).foregroundStyle(.secondary)
            route("일반", locked: false)
            route("잠금", locked: true)
            ForEach(PagePlan.notes(for: id, in: model.layout), id: \.self) { note in
                Note(text: note.text, color: .orange)
            }
        }
    }

    private func route(_ title: String, locked: Bool) -> some View {
        let route = PagePlan.route(of: id, in: model.layout, locked: locked)
        let isHidden = locked && !PagePlan.eligible(in: model.layout).contains(id)
        let missing = isHidden ? "숨김" : "이동할 다른 페이지 없음"
        let names = route.map { (previous: model.label(for: $0.previous), next: model.label(for: $0.next)) }
        return HStack(spacing: 8) {
            Text(title).foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
            if let names {
                Label(names.previous, systemImage: "arrow.left").lineLimit(1).help(names.previous)
                Text("·").foregroundStyle(.secondary)
                Text("\(names.next) \(Image(systemName: "arrow.right"))").lineLimit(1).help(names.next)
            } else {
                Text(missing).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title) 이동")
        .accessibilityValue(names.map { "이전 \($0.previous), 다음 \($0.next)" } ?? missing)
    }

    private var lockSwitch: some View {
        let count = model.layout.lockableKeyCount(id)
        return VStack(alignment: .leading, spacing: 5) {
            Toggle("잠금 중 표시", isOn: Binding(get: { model.layout.lockedPages.contains(id) }, set: { show($0) }))
                .toggleStyle(.switch)
                .disabled(model.readOnly || !PagePlan.canSwitchLock(id, in: model.layout))
                .accessibilityHint(count == 0 ? Self.noKeys : "")
                .accessibilityIdentifier("page.locked")
            if count == 0 {
                Note(text: Self.noKeys, color: .orange)
            } else {
                Note(text: "잠금 중 표시하도록 켠 키 \(count)개만 보입니다.")
            }
        }
    }

    private static let noKeys = "잠금 중 보여 줄 키가 없습니다. 이 페이지에서 키의 ‘잠금 중 표시’를 켜고 저장한 뒤 켜세요."

    private var deleteSection: some View {
        let blocks = model.pageDeletionBlocks(id)
        return VStack(alignment: .leading, spacing: 5) {
            Button("페이지 삭제…", role: .destructive, action: askDelete)
                .controlSize(.small)
                .disabled(model.readOnly || !blocks.isEmpty)
                .accessibilityHint(blocks.joined(separator: " "))
                .accessibilityIdentifier("page.delete")
            if !blocks.isEmpty {
                Note(text: "지금은 삭제할 수 없습니다.")
                ForEach(blocks.indices, id: \.self) { Note(text: "• \(blocks[$0])") }
            }
        }
    }

    private func show(_ enabled: Bool) {
        if !enabled, model.layout.activeLockedStart == id {
            hidingStart = true
        } else {
            model.setPageLocked(id, enabled: enabled)
            Spoken.status(of: model)
        }
    }

    private func rename(to name: String) {
        model.renamePage(id, to: name)
        Spoken.status(of: model)
    }

    private func askDelete() {
        let board = model.layout
        deletion = PageDeletion(id: id, name: model.label(for: id),
                                keys: board.slots(id).filter { $0 != nil }.count, board: board)
    }
}

/// Hiding the page that locking starts with needs another one, or the choice to hide everything.
private struct HideStartSheet: View {
    @ObservedObject var model: EditorModel
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var replacement: UUID?
    @State private var refused = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("잠금 시작 페이지를 숨길까요?").font(.headline)
            Text("‘\(model.label(for: id))’은(는) 잠글 때 처음 보이는 페이지입니다. 대신 보일 페이지를 고르세요. ‘모두 숨김’이면 잠금 중 모든 키가 꺼집니다.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Picker("잠글 때", selection: $replacement) {
                Text(EditorModel.allHidden).tag(nil as UUID?)
                ForEach(PagePlan.eligible(in: model.layout).filter { $0 != id }, id: \.self) { page in
                    Text(model.label(for: page)).tag(Optional(page))
                }
            }
            if refused { Note(text: model.status.text, color: .red) }
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(replacement == nil ? "모두 숨기기" : "바꾸고 숨기기") {
                    if model.hideLockedStart(id, replacement: replacement) { dismiss() } else { refused = true }
                    Spoken.status(of: model)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}

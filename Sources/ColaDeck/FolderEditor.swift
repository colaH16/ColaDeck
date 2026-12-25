import SwiftUI
import DeckCore

// MARK: - Slot helpers

extension TileDraft {
    func boundAction(longPress: Bool) -> KeyAction? {
        longPress ? longAction : action
    }

    /// Changes one gesture and keeps the other, except that a hold key cannot have a long press.
    /// A long press that was replaced or turned off stays off when the key stops being a hold key.
    /// Removing the long press also removes its cancellation setting.
    /// A folder or page key turns into a regular key here, and only if what it does changes.
    mutating func bind(_ newAction: KeyAction?, longPress: Bool) {
        if kind != .regular {
            guard kind != .back else { return }
            if kind == .folder, !longPress, case .folder(let id)? = newAction {
                child = id
                return
            }
            // Clearing the tap always counts, even for a folder key that has no folder yet.
            let isSame = newAction == shownAction(longPress: longPress) && (newAction != nil || longPress)
            guard !isSame else { return }
            becomeRegular()
        }
        if longPress {
            longAction = newAction
            suppressDefaultLong = newAction == nil && hasBuiltInLong
            if newAction == nil { cancelOverride = nil }
        } else {
            action = newAction
            if isHoldKey {
                suppressDefaultLong = suppressDefaultLong || longAction != nil
                longAction = nil
                cancelOverride = nil
            }
        }
    }

    /// Fills in a blank key only; existing titles and icons are the user's.
    mutating func suggest(title newTitle: String, symbol newSymbol: String) {
        if trimmedTitle.isEmpty { title = String(newTitle.prefix(DeckSpec.maxTitleLength)) }
        if symbol == TileDraft.blank.symbol { symbol = newSymbol }
    }

    var isHoldKey: Bool { discord?.action.temporary == true }

    var climateBinding: HABinding? {
        guard let ha, ha.entityID.hasPrefix("climate.") else { return nil }
        return ha
    }

    var stopsOBSOnLongPress: Bool { obs == .record || obs == .buffer }
    var hasBuiltInLong: Bool { stopsOBSOnLongPress || climateBinding != nil }
}

extension Entry {
    func folderTarget(longPress: Bool) -> UUID? {
        if kind == .folder { return longPress ? nil : child }
        guard case .folder(let id)? = longPress ? longAction : action else { return nil }
        return id
    }
}

extension EditorModel {
    func folderUsage(_ id: UUID) -> [String] {
        layout.references(to: id).map { reference in
            let gesture = reference.isLong ? "길게 누르기" : "짧게 누르기"
            return "\(label(for: reference.page)) · \(reference.index + 1)번 키 · \(gesture)"
        }
    }

    /// Folders that can be linked from this page. Links that would form a cycle are left out.
    var linkableFolders: [UUID] {
        layout.folderIDs.filter { !folder($0, leadsTo: page) }
    }

    private func folder(_ id: UUID, leadsTo target: UUID) -> Bool {
        var seen: Set<UUID> = [id]
        var queue = [id]
        while let next = queue.popLast() {
            if next == target { return true }
            for case let entry? in layout.slots(next) {
                for longPress in [false, true] {
                    guard let link = entry.folderTarget(longPress: longPress),
                          seen.insert(link).inserted else { continue }
                    queue.append(link)
                }
            }
        }
        return false
    }
}

// MARK: - Name prompt

private struct FolderNamePrompt: ViewModifier {
    let title: String
    let confirm: String
    @Binding var isPresented: Bool
    @Binding var name: String
    let onSubmit: (String) -> Void

    func body(content: Content) -> some View {
        content.alert(title, isPresented: $isPresented) {
            TextField("폴더 이름", text: $name)
            Button(confirm, action: submit)
            Button("취소", role: .cancel) {}
        } message: {
            Text("폴더 이름은 키 이름과 따로 관리됩니다.")
        }
    }

    private func submit() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { onSubmit(trimmed) }
    }
}

private extension View {
    func folderNamePrompt(
        _ title: String, confirm: String, isPresented: Binding<Bool>, name: Binding<String>,
        onSubmit: @escaping (String) -> Void
    ) -> some View {
        modifier(FolderNamePrompt(title: title, confirm: confirm, isPresented: isPresented,
                                  name: name, onSubmit: onSubmit))
    }
}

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

// MARK: - Link editor

/// Chooses the folder opened by a folder key, or by one gesture of a regular key.
struct FolderTargetEditor: View {
    @ObservedObject var model: EditorModel
    let longPress: Bool
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            picker
            Button(action: startNaming) {
                Label(climate == nil ? "새 폴더 만들기" : "새 에어컨 폴더 만들기", systemImage: "folder.badge.plus")
            }
            if let target {
                FolderLinkActions(model: model, target: target, longPress: longPress, isSaved: isSaved)
                notes(target)
            }
        }
        .folderNamePrompt("새 폴더", confirm: "만들기", isPresented: $naming, name: $name, onSubmit: create)
    }

    /// The long press of a folder key is still empty, and never means the folder of its tap.
    private var isFolderKey: Bool { model.draft.kind == .folder && !longPress }

    /// A long press on a climate key creates a folder that can hold its presets.
    private var climate: HABinding? {
        guard longPress, let ha = model.draft.climateBinding else { return nil }
        return HABinding(serverID: ha.serverID, entityID: ha.entityID)
    }

    private var target: UUID? {
        if isFolderKey { return model.draft.child ?? model.selectedEntry?.child }
        guard case .folder(let id)? = model.draft.boundAction(longPress: longPress) else { return nil }
        return id
    }

    private var isSaved: Bool {
        guard let entry = model.selectedEntry, entry.kind == model.draft.kind else { return false }
        return entry.folderTarget(longPress: longPress) == target
    }

    private var picker: some View {
        let selected = target
        var choices = model.linkableFolders
        if let selected, !choices.contains(selected) { choices.append(selected) }
        return Picker("폴더", selection: Binding(get: { target }, set: { link($0) })) {
            if selected == nil {
                Text(isFolderKey ? "저장할 때 새로 만들기" : "폴더 선택").tag(nil as UUID?)
            }
            ForEach(choices, id: \.self) { id in
                Text(title(id)).tag(Optional(id))
            }
        }
    }

    private func title(_ id: UUID) -> String {
        let name = model.layout.folderName(id) ?? "찾을 수 없는 폴더"
        let kind = model.layout.climateSource(id) == nil ? "" : " · 에어컨"
        return "\(name)\(kind) · \(model.layout.references(to: id).count)곳"
    }

    @ViewBuilder private func notes(_ target: UUID) -> some View {
        if !isSaved {
            Note(text: "저장해야 이 키에 연결됩니다.", color: .orange)
        }
        if model.layout.references(to: target).count > 1 {
            Note(text: "여러 키가 함께 쓰는 폴더입니다. 안의 내용을 바꾸면 모든 곳에 적용됩니다.")
        }
        if let text = climateNote(target) {
            Note(text: text, color: .orange)
        }
    }

    private func climateNote(_ target: UUID) -> String? {
        guard let source = model.layout.climateSource(target) else {
            return climate == nil ? nil : "일반 폴더에는 에어컨 프리셋을 넣을 수 없습니다."
        }
        guard let ha = model.draft.climateBinding, ha.serverID == source.serverID,
              ha.entityID == source.entityID else {
            return "에어컨 전용 폴더입니다. 잠금 중에는 같은 에어컨을 제어하는 키로만 열 수 있어 이 키로는 열리지 않습니다."
        }
        return ha.controlLocked ? nil : "잠금 중에는 열리지 않습니다. 열려면 에어컨의 ‘잠금 중 제어 허용’을 켜세요."
    }

    private func startNaming() {
        let title = model.draft.trimmedTitle
        name = title.isEmpty ? "새 폴더" : title
        naming = true
    }

    private func create(_ name: String) {
        if let id = model.createFolder(name: name, climate: climate) { link(id) }
    }

    private func link(_ id: UUID?) {
        guard let id else { return }
        var draft = model.draft
        draft.bind(.folder(id), longPress: longPress)
        draft.suggest(title: model.layout.folderName(id) ?? "폴더", symbol: "folder.fill")
        model.draft = draft
    }
}

private struct FolderLinkActions: View {
    @ObservedObject var model: EditorModel
    let target: UUID
    let longPress: Bool
    let isSaved: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button("폴더 열기") { model.follow(model.selection, longPress: longPress) }
                    .disabled(!isSaved)
                Button("연결 해제", action: detach)
                    .help("폴더와 안의 키는 지우지 않습니다.")
            }
            Button("여기만 따로 복사") { model.copyHere(longPress: longPress) }
                .disabled(!isSaved || model.isDirty)
                .help("하위 폴더까지 복사해 이 키에만 연결합니다. 먼저 키를 저장하세요.")
        }
        .controlSize(.small)
    }

    private func detach() {
        // A folder key always needs a folder, so detaching turns it into a regular key.
        guard longPress || model.draft.kind != .folder else {
            model.chooseKind(.regular)
            return
        }
        var draft = model.draft
        draft.bind(nil, longPress: longPress)
        model.draft = draft
    }
}

// MARK: - Current folder

/// Shown above the inspector while a folder is open. Back also works in the locked preview.
struct FolderContext: View {
    @ObservedObject var model: EditorModel
    @State private var renaming = false
    @State private var name = ""

    var body: some View {
        if let current = model.layout.folderName(model.page) {
            VStack(alignment: .leading, spacing: 7) {
                header(current)
                Note(text: usageText)
                if model.layout.climateSource(model.page) != nil {
                    Note(text: "에어컨 전용 폴더 · 프리셋과 일반 키를 함께 넣을 수 있습니다.")
                }
                Divider()
            }
            .folderNamePrompt("폴더 이름 바꾸기", confirm: "변경", isPresented: $renaming, name: $name) {
                model.renameFolder(model.page, name: $0)
            }
        }
    }

    private func header(_ current: String) -> some View {
        HStack(spacing: 8) {
            FolderBackButton(model: model)
            Label(current, systemImage: "folder.fill")
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: 0)
            Button {
                name = current
                renaming = true
            } label: {
                Image(systemName: "pencil")
            }
            .disabled(model.readOnly)
            .help("폴더 이름 바꾸기")
            .accessibilityLabel("폴더 이름 바꾸기")
        }
    }

    private var usageText: String {
        let count = model.layout.references(to: model.page).count
        switch count {
        case 0: return "연결된 키가 없습니다."
        case 1: return "키 1개에 연결됨"
        default: return "키 \(count)개에 연결됨 · 바꾸면 모든 곳에 적용됩니다."
        }
    }
}

struct FolderBackButton: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        Button {
            model.goBack()
        } label: {
            Image(systemName: "chevron.left")
        }
        .disabled(!model.canGoBack)
        .help("뒤로")
        .accessibilityLabel("뒤로")
    }
}

// MARK: - Folder manager

struct FolderManager: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            list
            Text(model.status.text)
                .font(.caption)
                .foregroundStyle(model.status.kind == .failure ? Color.red : Color.secondary)
                .lineLimit(2)
        }
        .padding(20)
        .frame(width: 680, height: 460)
        .folderNamePrompt("새 폴더", confirm: "만들기", isPresented: $creating, name: $name) {
            _ = model.createFolder(name: $0)
        }
    }

    private var header: some View {
        HStack {
            Text("폴더 관리").font(.title2.bold())
            Spacer()
            Button {
                name = "새 폴더"
                creating = true
            } label: {
                Label("새 폴더", systemImage: "folder.badge.plus")
            }
            .disabled(model.readOnly)
            Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder private var list: some View {
        let folders = model.layout.folderIDs
        if folders.isEmpty {
            ContentUnavailableView("폴더 없음", systemImage: "folder",
                                   description: Text("폴더를 만들고 여러 키에 연결할 수 있습니다."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(folders, id: \.self) { id in
                FolderRow(model: model, id: id) {
                    model.navigate(to: id)
                    dismiss()
                }
            }
        }
    }
}

private struct FolderRow: View {
    @ObservedObject var model: EditorModel
    let id: UUID
    let onOpen: () -> Void
    @State private var renaming = false
    @State private var confirmingDelete = false
    @State private var name = ""

    private var title: String { model.layout.folderName(id) ?? "폴더" }

    var body: some View {
        let usage = model.folderUsage(id)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "folder.fill").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                titleLine
                usageLines(usage)
            }
            Spacer(minLength: 8)
            buttons(isUnused: usage.isEmpty)
        }
        .padding(.vertical, 5)
        .folderNamePrompt("폴더 이름 바꾸기", confirm: "변경", isPresented: $renaming, name: $name) {
            model.renameFolder(id, name: $0)
        }
        .confirmationDialog("‘\(title)’ 폴더를 삭제할까요?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("폴더 삭제", role: .destructive) { model.deleteFolder(id) }
            Button("취소", role: .cancel) {}
        } message: {
            Text("안의 키도 지워집니다. 그 키가 여는 다른 폴더는 남습니다.")
        }
    }

    private var titleLine: some View {
        HStack(spacing: 6) {
            Text(title).fontWeight(.medium).lineLimit(1)
            if model.layout.climateSource(id) != nil {
                Text("에어컨").font(.caption).foregroundStyle(.cyan)
            }
        }
    }

    @ViewBuilder private func usageLines(_ usage: [String]) -> some View {
        if usage.isEmpty {
            Note(text: "사용하지 않음")
        }
        ForEach(Array(usage.enumerated()), id: \.offset) { item in
            Note(text: item.element)
        }
    }

    private func buttons(isUnused: Bool) -> some View {
        HStack(spacing: 6) {
            Button("열기", action: onOpen)
            FolderLinksButton(model: model, folder: id)
            Button("이름 변경") {
                name = title
                renaming = true
            }
            Button("삭제", role: .destructive) { confirmingDelete = true }
                .disabled(!isUnused)
                .help(isUnused ? "폴더를 삭제합니다." : "연결된 키가 있어 삭제할 수 없습니다.")
        }
        .controlSize(.small)
        .disabled(model.readOnly)
    }
}

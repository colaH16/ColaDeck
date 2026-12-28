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
    /// Where the open folder is used, except by unsaved keys inside it, which the deck already marks.
    /// Nil in the locked preview, which must not name or count places that the device would not show.
    var openFolderUsage: [FolderUsage]? {
        guard !preview else { return nil }
        return folderUsage(page).filter {
            if case .inside = $0 { false } else { true }
        }
    }

    /// Folders that can be linked from this page. Links that would form a cycle are left out, also
    /// those that lead back through a multi-action or an unsaved link.
    var linkableFolders: [UUID] {
        let blocked = FolderLinks.panels(leadingTo: page, in: layout, drafts: draftEntries)
        return layout.folderIDs.filter { !blocked.contains($0) }
    }

    /// Links a folder to one gesture of the draft. Changes nothing if that would form a cycle.
    @discardableResult
    func linkFolder(_ id: UUID, longPress: Bool) -> Bool {
        guard !readOnly, draft.kind != .back, linkableFolders.contains(id) else { return false }
        var updated = draft
        updated.bind(.folder(id), longPress: longPress)
        updated.suggest(title: layout.folderName(id) ?? "폴더", symbol: "folder.fill")
        draft = updated
        return true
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

/// The places from `folderUsage`. Unsaved ones stand out.
private struct FolderUsageLines: View {
    let usage: [FolderUsage]
    let names: [UUID: String]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(usage.enumerated()), id: \.offset) { item in
                Note(text: item.element.text(names: names), color: item.element.isDraft ? .orange : .secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
        let linkable = model.linkableFolders
        // The open folder itself is never expected in the list.
        let hidden = model.layout.folderIDs.filter { $0 != model.page && !linkable.contains($0) }.count
        VStack(alignment: .leading, spacing: 8) {
            picker(linkable)
            if hidden > 0 {
                Note(text: "현재 폴더로 돌아오는 폴더 \(hidden)개는 연결할 수 없습니다.")
            }
            Button(action: startNaming) {
                Label(climate == nil ? "새 폴더 만들기" : "새 에어컨 폴더 만들기", systemImage: "folder.badge.plus")
            }
            if let target {
                FolderLinkActions(model: model, target: target, longPress: longPress, isSaved: isSaved)
                notes(target, isLinkable: linkable.contains(target))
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

    /// The current folder stays visible even if it could not be chosen again.
    private func picker(_ linkable: [UUID]) -> some View {
        let selected = target
        var choices = linkable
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
        return "\(name)\(kind) · \(FolderUsage.saved(of: id, in: model.layout).count)곳"
    }

    @ViewBuilder private func notes(_ target: UUID, isLinkable: Bool) -> some View {
        if !isSaved {
            if isLinkable || model.layout.folderName(target) == nil {
                Note(text: "저장해야 이 키에 연결됩니다.", color: .orange)
            } else {
                Note(text: "이 폴더는 현재 폴더로 돌아옵니다. 다른 폴더를 고르세요.", color: .orange)
            }
        }
        if FolderUsage.saved(of: target, in: model.layout).count > 1 {
            Note(text: "여러 곳에서 함께 쓰는 폴더입니다. 안의 내용을 바꾸면 모든 곳에 적용됩니다.")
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
        guard let id, id != target else { return }
        model.linkFolder(id, longPress: longPress)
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
                if let usage = model.openFolderUsage {
                    Note(text: summary(usage))
                    if !usage.isEmpty {
                        DisclosureGroup("쓰는 곳 보기") {
                            FolderUsageLines(usage: usage, names: FolderLinks.names(in: model.layout))
                        }
                        .font(.caption)
                    }
                }
                if model.layout.climateSource(model.page) != nil {
                    Note(text: "에어컨 전용 폴더 · 프리셋과 일반 키를 함께 넣을 수 있습니다.")
                }
                Divider()
            }
            .folderNamePrompt("폴더 이름 바꾸기", confirm: "변경", isPresented: $renaming, name: $name) {
                model.renameFolder(model.page, name: $0)
                Spoken.status(of: model)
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

    private func summary(_ usage: [FolderUsage]) -> String {
        let count = usage.filter { !$0.isDraft }.count
        switch count {
        case 0: return "저장된 연결이 없습니다."
        case 1: return "1곳에서 사용 중"
        default: return "\(count)곳에서 사용 중 · 바꾸면 모든 곳에 적용됩니다."
        }
    }
}

struct FolderBackButton: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        Button {
            model.goBack()
        } label: {
            Image(systemName: "arrow.uturn.backward")
        }
        .disabled(!model.canGoBack)
        .help("들어오기 전 화면으로 돌아갑니다. (격자에서 ⌘↑)")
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
            Spoken.status(of: model)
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
            let names = FolderLinks.names(in: model.layout)
            List(folders, id: \.self) { id in
                FolderRow(model: model, id: id, names: names) {
                    model.browsePage(id)
                    dismiss()
                }
            }
        }
    }
}

private struct FolderRow: View {
    @ObservedObject var model: EditorModel
    let id: UUID
    /// From `FolderLinks.names(in:)`.
    let names: [UUID: String]
    let onOpen: () -> Void
    @State private var renaming = false
    @State private var confirmingDelete = false
    /// Set when a confirmed deletion was refused. The reason goes away with its cause.
    @State private var refusedDelete = false
    @State private var name = ""

    private var title: String { model.layout.folderName(id) ?? "폴더" }

    var body: some View {
        let usage = model.folderUsage(id)
        let block = FolderUsage.deletionBlock(for: usage)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "folder.fill").foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                titleLine
                if usage.isEmpty {
                    Note(text: "사용하지 않음")
                } else {
                    FolderUsageLines(usage: usage, names: names)
                }
                if refusedDelete, let block { Note(text: block, color: .red) }
            }
            Spacer(minLength: 8)
            buttons(block: block)
        }
        .padding(.vertical, 5)
        .folderNamePrompt("폴더 이름 바꾸기", confirm: "변경", isPresented: $renaming, name: $name) {
            model.renameFolder(id, name: $0)
            Spoken.status(of: model)
        }
        .confirmationDialog("‘\(title)’ 폴더를 삭제할까요?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("폴더 삭제", role: .destructive, action: delete)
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

    /// Asks again, since the folder may have come into use while the confirmation was open.
    private func delete() {
        let block = model.folderDeletionBlock(id)
        refusedDelete = block != nil
        if let block { return Spoken.say(block) }
        model.deleteFolder(id)
        Spoken.status(of: model)
    }

    private func buttons(block: String?) -> some View {
        HStack(spacing: 6) {
            // Every row has the same buttons, so each also says which folder it is for.
            Button("열기", action: onOpen).accessibilityLabel("열기, \(title)")
            FolderLinksButton(model: model, folder: id).accessibilityLabel("기존 키 연결, \(title)")
            Button("이름 변경") {
                name = title
                renaming = true
            }
            .accessibilityLabel("이름 변경, \(title)")
            Button("삭제", role: .destructive) { confirmingDelete = true }
                .disabled(block != nil)
                .accessibilityLabel("삭제, \(title)")
                .help(block ?? "폴더를 삭제합니다.")
        }
        .controlSize(.small)
        .disabled(model.readOnly)
    }
}

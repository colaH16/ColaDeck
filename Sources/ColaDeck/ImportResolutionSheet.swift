import Accessibility
import DeckCore
import SwiftUI

/// Lists the imported keys that still do nothing, until each has an action or is accepted as it is.
@MainActor
struct ImportResolutionSheet: View {
    @ObservedObject var model: EditorModel
    /// Called once the key is selected in the editor. Closes this sheet and the settings.
    let onOpenKey: () -> Void

    @State private var selection = ImportSelection()
    @State private var repairing: UnresolvedImport?
    @State private var notice: EditorStatus?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let keys = model.layout.unresolvedImports
        VStack(alignment: .leading, spacing: 14) {
            Text("가져온 키 확인")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            if keys.isEmpty {
                Label("확인할 키가 없습니다.", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                summary(keys)
                list(keys)
                SettingsNote("동작을 다시 정하거나, 이름과 아이콘만 보이는 키로 둘 수 있습니다. 해결 표시는 설정을 닫은 뒤 ⌘Z로 되돌립니다.")
            }
            if let text = model.saveAllBlock ?? notice?.text {
                let isSuccess = model.saveAllBlock == nil && notice?.kind == .success
                Label(text, systemImage: isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(isSuccess ? Color.green : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            buttons
        }
        .padding(20)
        .frame(width: 560, height: 480)
        .sheet(item: $repairing) { key in
            if let draft = key.entry.importDraft {
                ImportRepairSheet(model: model, key: key, draft: draft) { report() }
            }
        }
        .onAppear { if selection.key == nil { selection.advance(to: 0, in: keys) } }
        .onChange(of: keys) { selection.refresh(model.layout.unresolvedImports) }
    }

    private func summary(_ keys: [UnresolvedImport]) -> some View {
        let counts = ImportCounts(keys, in: model.layout)
        return VStack(alignment: .leading, spacing: 3) {
            Text("\(counts.total)곳 · \(counts.places)")
            Text(counts.reasons).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func list(_ keys: [UnresolvedImport]) -> some View {
        let unsaved = Set(model.draftEntries.map { EditorSlot(page: $0.page, index: $0.index) })
        return List(selection: Binding<EditorSlot?>(
            get: { selection.key?.slot },
            set: { selection.select($0, in: model.layout.unresolvedImports) }
        )) {
            ForEach(keys) { key in
                row(key, isUnsaved: unsaved.contains(key.slot)).tag(key.slot)
            }
        }
        .accessibilityLabel("확인할 키")
        .accessibilityIdentifier("import.unresolved")
    }

    private func row(_ key: UnresolvedImport, isUnsaved: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: key.issue.symbol).foregroundStyle(.orange).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: key.entry.tile.listName)
                Text(verbatim: BoardPlace.location(of: key.slot.index, on: key.slot.page, in: model.layout))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(key.issue.title).font(.caption)
                if isUnsaved { Text("저장 안 된 입력 있음").font(.caption).foregroundStyle(.orange) }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "키로 이동") { open(key) }
        .accessibilityAction(named: "표시 전용으로 해결") { resolve(key) }
    }

    private var buttons: some View {
        HStack {
            if let key = selection.key, key.entry.importDraft != nil {
                Button("동작 검토…") { repairing = key }
                    .disabled(model.readOnly || model.hasUnsavedInput)
            }
            Button("표시 전용으로 해결") { if let key = selection.key { resolve(key) } }
                .disabled(selection.key == nil || model.saveAllBlock != nil)
                .help("이름, 아이콘과 저장하지 않은 입력은 그대로 두고 목록에서만 뺍니다.")
            Spacer()
            Button("닫기", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("키로 이동") { if let key = selection.key { open(key) } }
                .keyboardShortcut(.defaultAction)
                .disabled(selection.key == nil || model.isProtected)
                .help("설정을 닫고 편집 화면에서 이 키를 엽니다.")
        }
    }

    private func open(_ key: UnresolvedImport) {
        if model.openImportedKey(key) { onOpenKey() } else { report() }
    }

    private func resolve(_ key: UnresolvedImport) {
        let position = model.layout.unresolvedImports.firstIndex(of: key) ?? 0
        if model.resolveImportedKey(key) {
            selection.advance(to: position, in: model.layout.unresolvedImports)
        }
        report()
    }

    private func report() {
        notice = model.status
        AccessibilityNotification.Announcement(model.status.text).post()
    }
}

/// Edits are local until the user chooses an explicit save action.
private struct ImportRepairSheet: View {
    @ObservedObject var model: EditorModel
    let key: UnresolvedImport
    @State var draft: ImportDraft
    let report: () -> Void
    @State private var saving = false
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: key.entry.tile.listName).font(.title2.bold())
            Text("승인 전까지 이 키는 실행되지 않습니다. 저장할 때도 명령을 보내지 않습니다.")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                ImportDraftEditor(draft: draft, model: model) { draft = $0; failure = nil }
                    .padding(4)
            }
            if let failure { Text(failure).foregroundStyle(.orange) }
            HStack {
                Button("취소", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("초안 저장") { save(false) }.disabled(draft == key.entry.importDraft)
                Button("이 키 승인 및 저장") { save(true) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.isComplete)
            }
        }
        .padding(20)
        .frame(width: 530, height: 440)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
    }

    private func save(_ approve: Bool) {
        guard !saving else { return }
        saving = true
        Task {
            if await model.saveImportDraft(draft, for: key, approve: approve) {
                report()
                dismiss()
            } else { failure = model.status.text }
            saving = false
        }
    }
}

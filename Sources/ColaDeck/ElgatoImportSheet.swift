import Accessibility
import AppKit
import DeckCore
import SwiftUI
import UniformTypeIdentifiers

/// Imports an Elgato profile as new pages, after a review of every key.
@MainActor
struct ElgatoImportSheet: View {
    @ObservedObject var model: EditorModel
    @StateObject private var session: ElgatoSession
    @Environment(\.dismiss) private var dismiss

    init(model: EditorModel) {
        self.model = model
        _session = StateObject(wrappedValue: ElgatoSession(model: model))
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Elgato 설정 가져오기")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .top], 20)
                .padding(.bottom, 12)
            Divider()
            switch session.phase {
            case .choosing: ElgatoChooser(session: session)
            case .reading(let name): reading(name)
            case .review(let review): ElgatoReview(session: session, review: review, model: model)
                .id(review.id)
            }
            Divider()
            footer
        }
        .frame(width: 600, height: height)
        .onAppear { session.loadProfiles() }
        .onDisappear { session.close() }
        .onChange(of: session.isFinished) { if session.isFinished { dismiss() } }
        .onChange(of: messageText) {
            if let messageText { AccessibilityNotification.Announcement(messageText).post() }
        }
    }

    private static let staleText = "배치가 바뀌었습니다. 승인할 동작을 다시 확인하세요."

    private var messageText: String? {
        session.blocker ?? (session.isStale ? Self.staleText : session.notice?.text)
    }

    /// Keeps the footer on small screens. Everything else scrolls.
    private var height: CGFloat {
        min(640, max(360, (NSScreen.main?.visibleFrame.height ?? 740) - 100))
    }

    private func reading(_ name: String) -> some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(verbatim: "‘\(name)’ 읽는 중…").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            message
            if session.canExcludeIcons {
                Button("원본 아이콘 제외 후 다시 검토") { session.reviewWithoutIcons() }
            }
            if let review = session.review { totals(review.preview.totals(approved: session.approved)) }
            HStack(spacing: 10) {
                if !session.isChoosing {
                    Button("다른 프로필 선택") { session.chooseAnother() }
                }
                Spacer(minLength: 12)
                if session.isChecking {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("원본과 대상 확인 중…").font(.callout).foregroundStyle(.secondary)
                }
                Button("취소", role: .cancel) {
                    // The sheet disappears later, and nothing may be saved until then.
                    session.close()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                if session.review != nil {
                    Button("새 페이지로 가져오기") { session.apply() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                        .help("원본을 다시 확인한 뒤 가져옵니다. (⌘↩)")
                        .disabled(!session.canApply)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .layoutPriority(1)
    }

    private func totals(_ totals: ElgatoPreview.Totals) -> some View {
        Text(verbatim: "전체 결과 · 새 페이지 \(totals.pages)개 · 새 폴더 \(totals.folders)개 · 연결할 키 \(totals.linked)개\n"
            + "비활성 키 \(totals.disabled)개 (미승인 \(totals.unapproved)개 · 실행 불가 \(totals.unsupported)개)")
            .font(.callout.monospacedDigit())
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var message: some View {
        if let blocker = session.blocker {
            label(blocker, "exclamationmark.triangle.fill", .orange)
        } else if session.isStale {
            HStack {
                label(Self.staleText, "exclamationmark.triangle.fill", .orange)
                Button("다시 확인") { session.reviewAgain() }.controlSize(.small)
            }
        } else if let notice = session.notice {
            if notice.kind == .failure {
                label(notice.text, "xmark.octagon.fill", .red)
            } else {
                label(notice.text, "exclamationmark.triangle.fill", .orange)
            }
        }
    }

    private func label(_ text: String, _ symbol: String, _ color: Color) -> some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: symbol) }
            .font(.callout)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Choosing

private struct ElgatoChooser: View {
    @ObservedObject var session: ElgatoSession

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                Text("가져올 프로필을 고르면 먼저 내용을 보여 드립니다. 확인하고 적용하기 전에는 아무것도 저장하거나 실행하지 않습니다.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text("이 Mac의 프로필").font(.headline)
                    if session.isListing { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("새로 고침") { session.loadProfiles() }
                        .controlSize(.small)
                        .disabled(session.isListing)
                }
                profiles
                Divider()
                Text("다른 위치에서 선택").font(.headline)
                HStack {
                    Button("내보낸 파일 선택…") { pick(folder: false) }
                        .help("Elgato 앱에서 내보낸 .streamDeckProfile 파일을 선택합니다.")
                    Button("프로필 폴더 선택…") { pick(folder: true) }
                        .help("manifest.json이 들어 있는 프로필 폴더를 선택합니다.")
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder private var profiles: some View {
        if let failure = session.listFailure {
            Text(verbatim: failure)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        } else if session.profiles.isEmpty {
            Text(session.isListing ? "프로필을 찾는 중…" : "찾은 프로필이 없습니다. 내보낸 파일이나 폴더를 선택하세요.")
                .foregroundStyle(.secondary)
        } else {
            LazyVStack(spacing: 6) {
                ForEach(session.profiles) { profile in
                    Button { session.open(profile.url, name: profile.name) } label: {
                        HStack {
                            Image(systemName: "square.grid.3x3").accessibilityHidden(true)
                            Text(verbatim: profile.name).lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func pick(folder: Bool) {
        guard session.isChoosing else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = !folder
        panel.canChooseDirectories = folder
        panel.allowsMultipleSelection = false
        // With the Elgato app installed, profile folders may look like single files.
        panel.treatsFilePackagesAsDirectories = folder
        panel.prompt = "선택"
        panel.message = folder ? "Elgato 프로필 폴더를 선택하세요." : "내보낸 .streamDeckProfile 파일을 선택하세요."
        if !folder { panel.allowedContentTypes = Self.exportTypes }
        guard panel.runModal() == .OK, let url = panel.url, session.isChoosing else { return }
        let name = ElgatoText.name(url.deletingPathExtension().lastPathComponent) ?? "선택한 프로필"
        session.open(url, name: name)
    }

    /// The type declared by the Elgato app, if any, and the one macOS makes up without it.
    private static var exportTypes: [UTType] {
        let name = "streamDeckProfile"
        let declared = UTType.types(tag: name, tagClass: .filenameExtension, conformingTo: nil)
        return Array(Set(declared + [UTType(filenameExtension: name)].compactMap { $0 }))
    }
}

// MARK: - Reviewing

private struct ElgatoReview: View {
    @ObservedObject var session: ElgatoSession
    let review: ElgatoSession.Review
    let model: EditorModel

    private var preview: ElgatoPreview { review.preview }

    var body: some View {
        let rows = preview.rows(in: session.filter)
        let disabled = session.isChecking || session.isStale
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 8) {
                summary.padding(.bottom, 8)
                if rows.isEmpty {
                    Text(preview.rows.isEmpty ? "가져올 키가 없습니다." : "이 필터에 해당하는 키가 없습니다.")
                        .foregroundStyle(.secondary)
                }
                ForEach(rows) { row in
                    ElgatoRow(row: row, model: model, onChange: { session.edit($0, row: row, in: review.id) }, isApproved: Binding(
                        get: { session.approved.contains(row.id) },
                        set: { value in
                            guard session.review?.id == review.id, session.review?.preview.rows.contains(row) == true else { return }
                            session.setApproved(value, row: row.id)
                        }
                    ))
                    .disabled(disabled)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: .infinity)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: review.name).font(.headline).lineLimit(2)
            if !session.keepingIcons {
                Text("원본 아이콘을 제외하고 가져옵니다.").font(.callout.bold())
            }
            VStack(alignment: .leading, spacing: 6) {
                Label("가져올 동작을 확인하세요", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.bold())
                    .foregroundStyle(.orange)
                Text("‘승인 대상’에서 가져올 동작을 하나씩 승인하세요. 미승인 키와 실행 불가 키는 원래 자리에 표시만 남습니다. 가져오는 동안에는 아무 동작도 실행하지 않습니다.")
                Text("끝에 새 페이지를 추가하고 같은 이름의 폴더도 따로 복사합니다. 새 페이지는 잠금 중 페이지 이동에서 제외됩니다. 잠금 중 사용하려면 키의 잠금 중 표시를 허용한 뒤 페이지 관리에서 해당 페이지를 켜세요.")
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
            HStack {
                Picker("보기", selection: $session.filter) {
                    ForEach(ElgatoPreview.Filter.allCases, id: \.self) { filter in
                        Text(verbatim: "\(filter.title) · \(preview.rows.lazy.filter(filter.includes).count)개").tag(filter)
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
                .accessibilityHint("목록만 바꿉니다. 승인과 가져올 범위는 그대로입니다.")
                Spacer(minLength: 8)
                let eligible = preview.approvable
                if !eligible.isEmpty {
                    Text(verbatim: "승인함 \(session.approved.intersection(eligible).count)/\(eligible.count)").monospacedDigit()
                }
            }
            Text("한 키에 여러 사유가 있을 수 있습니다. 필터를 바꿔도 승인과 가져올 범위는 그대로입니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ElgatoRow: View {
    let row: ElgatoPreview.Row
    let model: EditorModel
    let onChange: (ImportDraft) -> Void
    @Binding var isApproved: Bool

    private var title: String { row.title.isEmpty ? "이름 없는 키" : row.title }
    private var result: String {
        switch row.status {
        case .ready: "연결"
        case .review: isApproved ? "승인함 · 연결" : "미승인 · 비활성"
        case .unsupported: row.draft == nil ? "미지원 · 비활성" : "미완성 · 비활성"
        }
    }

    @ViewBuilder private func line(_ name: String, _ text: String, isWarning: Bool = false) -> some View {
        if !text.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: name)
                    .foregroundStyle(isWarning ? Color.orange : Color.secondary)
                    .frame(width: 64, alignment: .leading)
                Text(verbatim: text).textSelection(.enabled)
            }
            .font(.callout)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "\(name): \(text)"))
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: row.status.symbol)
                .foregroundStyle(row.status.color)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    if let icon = row.icon {
                        Image(nsImage: icon.image).resizable().scaledToFit().frame(width: 32, height: 32)
                            .accessibilityLabel("원본 정지 아이콘")
                    }
                    Text(verbatim: title).fontWeight(.medium)
                }
                Text(verbatim: "\(row.location) · \(result)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                line("원본", row.before)
                line(row.canApprove && !isApproved ? "승인하면" : "가져온 뒤", row.after)
                ForEach(row.reasons.indices, id: \.self) { index in
                    let reason = row.reasons[index]
                    line(reason.title, reason.message, isWarning: reason.kind != .appearance && reason.kind != .connection)
                }
                if let draft = row.draft {
                    ImportDraftEditor(draft: draft, model: model, onChange: onChange)
                }
                if row.canApprove {
                    Toggle(row.appTarget == nil ? "이 동작 승인" : "이 앱과 동작 승인", isOn: $isApproved)
                        .toggleStyle(.checkbox)
                        .accessibilityLabel(Text(verbatim: "\(row.location), \(title) 동작 승인"))
                        .accessibilityHint(Text(verbatim: row.approvalHint))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "\(row.location), \(title)"))
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
    }
}

private extension ElgatoPreview.Filter {
    var title: String {
        switch self {
        case .all: "전체"
        case .review: "승인 대상"
        case .changed: "동작 변경·누락"
        case .targetCheck: "대상 확인"
        case .appearance: "표시 차이"
        case .connection: "연결 안내"
        case .unsupported: "실행 불가"
        }
    }
}

private extension ElgatoPreview.Status {
    var symbol: String {
        switch self {
        case .ready: "checkmark.circle.fill"
        case .review: "questionmark.circle.fill"
        case .unsupported: "nosign"
        }
    }

    var color: Color {
        switch self {
        case .ready: .green
        case .review: .orange
        case .unsupported: .secondary
        }
    }
}
